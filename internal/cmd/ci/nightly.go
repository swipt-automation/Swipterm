package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/swipt-automation/Swipterm/internal/github"
)

const (
	nightlyPath     = "build/nightly"
	nightlyPlanPath = nightlyPath + "/plan"
	nightlyDraftTag = "nightly-draft"
)

var releaseAssets = []string{
	"Swipterm.ipa", "Swipterm.tipa", "Swipterm-iphoneos-arm64.deb", "Swipterm-iphoneos-arm64e.deb", "Swipterm-iOS.dSYMs.zip", "metadata.json",
}

type nightlyPlan struct {
	Source      string `json:"source"`
	AppChanged  bool   `json:"app_changed"`
	PreviousTag string `json:"previous_tag"`
}

func buildNightly(ctx context.Context) error {
	_, err := github.Git(ctx, "fetch", "--tags", "origin", "main", "+refs/tags/nightly*:refs/tags/nightly*")
	if err != nil {
		return err
	}
	source, err := github.Git(ctx, "rev-parse", "origin/main")
	if err != nil {
		return err
	}
	head, err := github.Git(ctx, "rev-parse", "HEAD")
	if err != nil {
		return err
	}
	if head != source {
		return errors.New("build nightly from the current origin/main commit")
	}
	err = requireCleanSource(ctx, source)
	if err != nil {
		return err
	}
	next, err := calculateVersion(ctx)
	if err != nil {
		return err
	}
	err = os.MkdirAll(nightlyPath, 0o755)
	if err != nil {
		return err
	}
	err = os.RemoveAll(nightlyPlanPath)
	if err != nil {
		return err
	}
	if next.appChanged {
		assetsCar, err := assetCatalogPath(ctx, source)
		if err != nil {
			return err
		}
		command := exec.CommandContext(ctx, "make", "archive_nightly",
			"VERSION="+next.version, "BUILD_NUMBER="+strconv.Itoa(next.buildNumber), "ASSETS_CAR="+assetsCar)
		command.Stdout = os.Stdout
		command.Stderr = os.Stderr
		err = command.Run()
		if err != nil {
			return fmt.Errorf("make archive_nightly: %w", err)
		}
		err = requireCleanSource(ctx, source)
		if err != nil {
			return err
		}
	}
	content, err := json.Marshal(nightlyPlan{source, next.appChanged, next.previousTag})
	if err != nil {
		return err
	}
	return os.WriteFile(nightlyPlanPath, content, 0o644)
}

func assetCatalogPath(ctx context.Context, source string) (string, error) {
	tree, err := github.Git(ctx, "ls-tree", "-r", source, "--",
		"Swipterm/Resources/AppIcon.icon", "Swipterm/Assets.xcassets", "Swipterm.xcodeproj/project.pbxproj")
	if err != nil {
		return "", err
	}
	hashObject := exec.CommandContext(ctx, "git", "hash-object", "--stdin")
	hashObject.Stdin = strings.NewReader(tree + "\n")
	assets, err := hashObject.Output()
	if err != nil {
		return "", fmt.Errorf("git hash-object: %w", err)
	}
	xcode, err := exec.CommandContext(ctx, "xcodebuild", "-version").Output()
	if err != nil {
		return "", fmt.Errorf("xcodebuild -version: %w", err)
	}
	fields := strings.Fields(string(xcode))
	return "build/Assets-" + fields[len(fields)-1] + "-" + strings.TrimSpace(string(assets)) + ".car", nil
}

func uploadNightly(ctx context.Context) error {
	content, err := os.ReadFile(nightlyPlanPath)
	if err != nil {
		return err
	}
	var plan nightlyPlan
	err = json.Unmarshal(content, &plan)
	if err != nil {
		return fmt.Errorf("decode %s: %w", nightlyPlanPath, err)
	}
	return publishNightly(ctx, plan)
}

func publishNightly(ctx context.Context, plan nightlyPlan) error {
	current, err := remoteNightly(ctx)
	if err != nil {
		return err
	}
	if current != plan.Source {
		if current != plan.PreviousTag {
			return errors.New("the nightly tag has moved to a different build")
		}
		_, err = github.Git(ctx, "push", "--force-with-lease=refs/tags/nightly:"+plan.PreviousTag, "origin", plan.Source+":refs/tags/nightly")
		if err != nil {
			return err
		}
		_, err = github.Git(ctx, "tag", "-f", "nightly", plan.Source)
		if err != nil {
			return err
		}
	}
	if !plan.AppChanged {
		return nil
	}

	repository, err := github.OpenOrigin(ctx)
	if err != nil {
		return err
	}
	releases, err := repository.Releases(ctx)
	if err != nil {
		return err
	}
	var previous, draft *github.Release
	for _, release := range releases {
		switch {
		case release.TagName == "nightly" && !release.Draft:
			previous = release
		case release.TagName == nightlyDraftTag && release.Draft:
			draft = release
		}
	}
	digest, err := github.FileDigest(filepath.Join(nightlyPath, "metadata.json"))
	if err != nil {
		return err
	}
	if previous != nil && github.FindAsset(previous.Assets, "metadata.json").GetDigest() == digest {
		fmt.Println("Nightly already published")
		return nil
	}
	if draft != nil && draft.TargetCommitish != plan.Source {
		err = repository.DeleteRelease(ctx, draft)
		if err != nil {
			return err
		}
		draft = nil
	}
	if draft == nil {
		notes, err := nightlyNotes(ctx, plan.Source)
		if err != nil {
			return err
		}
		draft, err = repository.CreateRelease(ctx, github.ReleaseRequest{
			TagName:         nightlyDraftTag,
			TargetCommitish: &plan.Source,
			Name:            new("Nightly build"),
			Body:            &notes,
			Draft:           new(true),
			Prerelease:      new(true),
		})
		if err != nil {
			return err
		}
	}
	paths := make([]string, len(releaseAssets))
	for index, name := range releaseAssets {
		paths[index] = filepath.Join(nightlyPath, name)
	}
	err = repository.Upload(ctx, draft, paths...)
	if err != nil {
		return err
	}
	current, err = remoteNightly(ctx)
	if err != nil {
		return err
	}
	if current != plan.Source {
		return errors.New("the nightly tag changed during upload")
	}
	if previous != nil {
		err = repository.DeleteRelease(ctx, previous)
		if err != nil {
			return err
		}
	}
	published, err := repository.PublishRelease(ctx, draft, "nightly")
	if err != nil {
		return err
	}
	fmt.Println(published.HTMLURL)
	return nil
}

func remoteNightly(ctx context.Context) (string, error) {
	output, err := github.Git(ctx, "ls-remote", "--refs", "origin", "refs/tags/nightly")
	if err != nil {
		return "", err
	}
	commit, _, _ := strings.Cut(output, "\t")
	return commit, nil
}

func nightlyNotes(ctx context.Context, source string) (string, error) {
	tags, err := github.Git(ctx, "tag", "-l", "--sort=-version:refname")
	if err != nil {
		return "", err
	}
	var stable string
	for tag := range strings.SplitSeq(tags, "\n") {
		if stableTag.MatchString(tag) {
			stable = tag
			break
		}
	}
	return changelog(ctx, stable, source)
}

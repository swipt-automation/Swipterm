package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/swipt-automation/Swipterm/internal/github"
)

var (
	stableTag        = regexp.MustCompile(`^v[0-9]+\.[0-9]+\.[0-9]+$`)
	marketingVersion = regexp.MustCompile(`MARKETING_VERSION = ([^;]+)`)
)

var appPaths = []string{
	".", ":!.github/workflows", ":!.github/*.sh", ":!*.md", ":!assets/readme", ":!LICENSE", ":!.gitignore", ":!internal/github",
	":!internal/cmd/ci/appstore.go", ":!internal/cmd/ci/draft.go", ":!internal/cmd/ci/nightly.go", ":!internal/cmd/ci/version.go",
}

type nightlyVersion struct {
	appChanged  bool
	version     string
	buildNumber int
	previousTag string
}

func calculateVersion(ctx context.Context) (*nightlyVersion, error) {
	project, err := os.ReadFile("Swipterm.xcodeproj/project.pbxproj")
	if err != nil {
		return nil, err
	}
	next, err := parseVersion(string(marketingVersion.FindSubmatch(project)[1]))
	if err != nil {
		return nil, err
	}
	previousTag, err := github.Git(ctx, "tag", "-l", "--format=%(objectname)", "nightly")
	if err != nil {
		return nil, err
	}
	repository, err := github.OpenOrigin(ctx)
	if err != nil {
		return nil, err
	}
	releases, err := repository.Releases(ctx)
	if err != nil {
		return nil, err
	}
	var nightly *github.Release
	for _, release := range releases {
		if release.Draft {
			continue
		}
		if release.TagName == "nightly" {
			nightly = release
		}
		if release.Prerelease || !stableTag.MatchString(release.TagName) {
			continue
		}
		stable, err := parseVersion(release.TagName[1:])
		if err != nil {
			return nil, err
		}
		stable[2]++
		if slices.Compare(stable, next) > 0 {
			next = stable
		}
	}
	result := &nightlyVersion{
		appChanged:  true,
		version:     fmt.Sprintf("%d.%d.%d", next[0], next[1], next[2]),
		buildNumber: 1,
		previousTag: previousTag,
	}
	if nightly == nil {
		return result, nil
	}
	released, err := nightlyMetadata(ctx, repository, nightly)
	if err != nil {
		return nil, err
	}
	buildNumber, err := strconv.Atoi(released.Build.String())
	if err != nil {
		return nil, fmt.Errorf("parse nightly metadata.json build number: %w", err)
	}
	result.buildNumber = buildNumber + 1
	if released.Version == result.version && released.Commit != "" {
		fetched, err := fetchCommit(ctx, released.Commit)
		if err != nil {
			return nil, err
		}
		result.appChanged = !fetched || !sameApp(released.Commit, "HEAD")
	}
	return result, nil
}

func printVersion(ctx context.Context) error {
	next, err := calculateVersion(ctx)
	if err != nil {
		return err
	}
	fmt.Printf("previous_tag=%s\napp_changed=%t\nversion=%s\nbuild_number=%d\n", next.previousTag, next.appChanged, next.version, next.buildNumber)
	return nil
}

func parseVersion(version string) ([]int, error) {
	var parts []int
	for part := range strings.SplitSeq(version, ".") {
		number, err := strconv.Atoi(part)
		if err != nil {
			return nil, fmt.Errorf("invalid version %q: %w", version, err)
		}
		parts = append(parts, number)
	}
	for len(parts) < 3 {
		parts = append(parts, 0)
	}
	return parts, nil
}

func nightlyMetadata(ctx context.Context, repository *github.Repository, nightly *github.Release) (*metadata, error) {
	directory, err := os.MkdirTemp("", "swipterm-nightly-*")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(directory)
	name := filepath.Base(metadataPath)
	err = repository.Download(ctx, nightly, directory, name)
	if err != nil {
		return nil, err
	}
	content, err := os.ReadFile(filepath.Join(directory, name))
	if err != nil {
		return nil, err
	}
	var released metadata
	err = json.Unmarshal(content, &released)
	if err != nil {
		return nil, fmt.Errorf("decode nightly %s: %w", name, err)
	}
	return &released, nil
}

func fetchCommit(ctx context.Context, commit string) (bool, error) {
	if exec.CommandContext(ctx, "git", "cat-file", "-e", commit+"^{commit}").Run() == nil {
		return true, nil
	}
	_, err := github.Git(ctx, "fetch", "origin", commit)
	if err != nil && strings.Contains(err.Error(), "not our ref") {
		return false, nil
	}
	return err == nil, err
}

func sameApp(from, to string) bool {
	return exec.Command("git", append([]string{"diff", "--quiet", from, to, "--"}, appPaths...)...).Run() == nil
}

func changelog(ctx context.Context, since, commit string) (string, error) {
	revisions := commit
	if since != "" {
		revisions = since + ".." + commit
	}
	output, err := github.Git(ctx, "log", "--format=* %s", revisions)
	if err != nil {
		return "", err
	}
	changes := slices.DeleteFunc(strings.Split(output, "\n"), func(change string) bool { return strings.HasPrefix(change, "* Update ") })
	return strings.Join(changes, "\n"), nil
}

func requireCleanSource(ctx context.Context, source string) error {
	head, err := github.Git(ctx, "rev-parse", "HEAD")
	if err != nil {
		return err
	}
	untracked, err := github.Git(ctx, "ls-files", "--others", "--exclude-standard", "--",
		"Swipterm", "Swipterm.xcodeproj", "USBHelper", "CommandLineTool", "DarwinWorker", "XcodeAccounts", "internal")
	if err != nil {
		return err
	}
	if head != source || untracked != "" || exec.CommandContext(ctx, "git", "diff", "--quiet", "HEAD").Run() != nil {
		return errors.New("commit changes before building a nightly release")
	}
	return nil
}

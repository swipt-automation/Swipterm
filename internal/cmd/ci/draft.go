package main

import (
	"context"
	"errors"
	"os/exec"
	"path/filepath"
	"slices"

	"github.com/swipt-automation/Swipterm/internal/github"
)

func draftRelease(ctx context.Context) error {
	repository, err := github.OpenOrigin(ctx)
	if err != nil {
		return err
	}
	releases, err := repository.Releases(ctx)
	if err != nil {
		return err
	}
	nightly := slices.IndexFunc(releases, func(release *github.Release) bool { return release.TagName == "nightly" && !release.Draft })
	if nightly < 0 {
		return errors.New("no nightly release to draft from")
	}
	err = repository.Download(ctx, releases[nightly], "build", releaseAssets...)
	if err != nil {
		return err
	}
	tag := "v" + verifyNightly().Version
	if exec.CommandContext(ctx, "git", "show-ref", "--verify", "--quiet", "refs/tags/"+tag).Run() == nil ||
		slices.ContainsFunc(releases, func(release *github.Release) bool { return release.TagName == tag }) {
		return errors.New("a tag or release for " + tag + " already exists")
	}
	latest, err := repository.LatestRelease(ctx)
	if err != nil {
		return err
	}
	var previous string
	if latest != nil {
		previous = latest.TagName
	}
	notes, err := changelog(ctx, previous, "nightly")
	if err != nil {
		return err
	}
	commit, err := github.Git(ctx, "rev-parse", "nightly^{commit}")
	if err != nil {
		return err
	}
	restampDebs()
	writeMetadata("")
	draft, err := repository.CreateRelease(ctx, github.ReleaseRequest{
		TagName:         tag,
		TargetCommitish: &commit,
		Body:            &notes,
		Draft:           new(true),
	})
	if err != nil {
		return err
	}
	paths := make([]string, len(releaseAssets))
	for index, name := range releaseAssets {
		paths[index] = filepath.Join("build", name)
	}
	err = repository.Upload(ctx, draft, paths...)
	if err != nil {
		return errors.Join(err, repository.DeleteRelease(context.WithoutCancel(ctx), draft))
	}
	return nil
}

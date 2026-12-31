package github

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"

	"github.com/google/go-github/v91/github"
	"golang.org/x/sync/errgroup"
)

var remotePattern = regexp.MustCompile(`github\.com[:/]([^/:]+)/([^/]+?)(?:\.git)?$`)

type (
	Release        = github.RepositoryRelease
	Asset          = github.ReleaseAsset
	ReleaseRequest = github.CreateReleaseRequest
)

type Repository struct {
	client *github.Client
	owner  string
	name   string
}

func OpenOrigin(ctx context.Context) (*Repository, error) {
	remote, err := Git(ctx, "remote", "get-url", "origin")
	if err != nil {
		return nil, err
	}
	match := remotePattern.FindStringSubmatch(remote)
	if match == nil {
		return nil, errors.New("not a GitHub repository: " + remote)
	}
	token, err := accessToken()
	if err != nil {
		return nil, err
	}
	transport := &http.Transport{Proxy: http.ProxyFromEnvironment, Protocols: new(http.Protocols)}
	transport.Protocols.SetHTTP1(true)
	client, err := github.NewClient(github.WithTransport(transport), github.WithAuthToken(token))
	if err != nil {
		return nil, err
	}
	return &Repository{client, match[1], match[2]}, nil
}

func (r *Repository) Releases(ctx context.Context) ([]*Release, error) {
	return retry(ctx, func() ([]*Release, error) { return r.listReleases(ctx) })
}

func (r *Repository) listReleases(ctx context.Context) ([]*Release, error) {
	var releases []*Release
	for release, err := range r.client.Repositories.ListReleasesIter(ctx, r.owner, r.name, &github.ListOptions{PerPage: 100}) {
		if err != nil {
			return nil, err
		}
		releases = append(releases, release)
	}
	return releases, nil
}

func (r *Repository) LatestRelease(ctx context.Context) (*Release, error) {
	return retry(ctx, func() (*Release, error) {
		release, response, err := r.client.Repositories.GetLatestRelease(ctx, r.owner, r.name)
		if notFound(response) {
			return nil, nil
		}
		return release, err
	})
}

func (r *Repository) CreateRelease(ctx context.Context, request ReleaseRequest) (*Release, error) {
	retrying := false
	return retry(ctx, func() (*Release, error) {
		if retrying {
			releases, err := r.listReleases(ctx)
			if err != nil {
				return nil, err
			}
			created := slices.IndexFunc(releases, func(release *Release) bool {
				return release.TagName == request.TagName && release.TargetCommitish == *request.TargetCommitish
			})
			if created >= 0 {
				return releases[created], nil
			}
		}
		retrying = true
		release, _, err := r.client.Repositories.CreateRelease(ctx, r.owner, r.name, request)
		return release, err
	})
}

func (r *Repository) PublishRelease(ctx context.Context, release *Release, tag string) (*Release, error) {
	return retry(ctx, func() (*Release, error) {
		published, _, err := r.client.Repositories.UpdateRelease(ctx, r.owner, r.name, release.ID, github.UpdateReleaseRequest{TagName: &tag, Draft: new(false)})
		return published, err
	})
}

func (r *Repository) DeleteRelease(ctx context.Context, release *Release) error {
	_, err := retry(ctx, func() (*Release, error) {
		response, err := r.client.Repositories.DeleteRelease(ctx, r.owner, r.name, release.ID)
		if notFound(response) {
			return release, nil
		}
		return release, err
	})
	return err
}

func (r *Repository) Upload(ctx context.Context, release *Release, paths ...string) error {
	group, ctx := errgroup.WithContext(ctx)
	for _, path := range paths {
		group.Go(func() error {
			digest, err := FileDigest(path)
			if err != nil {
				return err
			}
			_, err = retry(ctx, func() (*Asset, error) { return r.uploadAsset(ctx, release.ID, path, digest) })
			if err != nil {
				return fmt.Errorf("upload %s: %w", path, err)
			}
			log.Print("Uploaded ", filepath.Base(path))
			return nil
		})
	}
	return group.Wait()
}

func (r *Repository) uploadAsset(ctx context.Context, releaseID int64, path, digest string) (*Asset, error) {
	name := filepath.Base(path)
	assets, _, err := r.client.Repositories.ListReleaseAssets(ctx, r.owner, r.name, releaseID, &github.ListOptions{PerPage: 100})
	if err != nil {
		return nil, err
	}
	if existing := FindAsset(assets, name); existing != nil {
		if existing.GetState() == "uploaded" && existing.GetDigest() == digest {
			return existing, nil
		}
		response, err := r.client.Repositories.DeleteReleaseAsset(ctx, r.owner, r.name, existing.GetID())
		if err != nil && !notFound(response) {
			return nil, err
		}
	}
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	asset, _, err := r.client.Repositories.UploadReleaseAsset(ctx, r.owner, r.name, releaseID, &github.UploadOptions{Name: name}, file)
	if err != nil {
		return nil, err
	}
	if asset.GetState() != "uploaded" || asset.GetDigest() != digest {
		return nil, fmt.Errorf("GitHub stored %s %s instead of %s", asset.GetState(), asset.GetDigest(), digest)
	}
	return asset, nil
}

func (r *Repository) Download(ctx context.Context, release *Release, directory string, names ...string) error {
	err := os.MkdirAll(directory, 0o755)
	if err != nil {
		return err
	}
	group, ctx := errgroup.WithContext(ctx)
	for _, name := range names {
		group.Go(func() error {
			asset := FindAsset(release.Assets, name)
			if asset == nil {
				return fmt.Errorf("release %s has no %s", release.TagName, name)
			}
			path := filepath.Join(directory, name)
			digest, err := FileDigest(path)
			if err == nil && digest == asset.GetDigest() {
				return nil
			}
			_, err = retry(ctx, func() (*Asset, error) { return asset, r.downloadAsset(ctx, asset, path) })
			if err != nil {
				return fmt.Errorf("download %s of %s: %w", name, release.TagName, err)
			}
			return nil
		})
	}
	return group.Wait()
}

func (r *Repository) downloadAsset(ctx context.Context, asset *Asset, path string) error {
	content, _, err := r.client.Repositories.DownloadReleaseAsset(ctx, r.owner, r.name, asset.GetID(), http.DefaultClient)
	if err != nil {
		return err
	}
	defer content.Close()
	partial := path + ".partial"
	file, err := os.Create(partial)
	if err != nil {
		return err
	}
	defer os.Remove(partial)
	hash := sha256.New()
	_, err = io.Copy(io.MultiWriter(file, hash), content)
	err = errors.Join(err, file.Close())
	if err != nil {
		return err
	}
	if digest := "sha256:" + hex.EncodeToString(hash.Sum(nil)); digest != asset.GetDigest() {
		return fmt.Errorf("checksum mismatch: %s instead of %s", digest, asset.GetDigest())
	}
	return os.Rename(partial, path)
}

func FindAsset(assets []*Asset, name string) *Asset {
	index := slices.IndexFunc(assets, func(asset *Asset) bool { return asset.GetName() == name })
	if index < 0 {
		return nil
	}
	return assets[index]
}

func FileDigest(path string) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer file.Close()
	hash := sha256.New()
	_, err = io.Copy(hash, file)
	if err != nil {
		return "", err
	}
	return "sha256:" + hex.EncodeToString(hash.Sum(nil)), nil
}

func notFound(response *github.Response) bool {
	return response != nil && response.StatusCode == http.StatusNotFound
}

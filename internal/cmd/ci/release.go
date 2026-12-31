package main

import (
	"archive/zip"
	"encoding/json"
	"io"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"slices"

	"howett.net/plist"
)

const (
	ipaPath               = "build/Swipterm.ipa"
	tipaPath              = "build/Swipterm.tipa"
	metadataPath          = "build/metadata.json"
	sideloadEntitlements  = "Swipterm/Sideload.entitlements"
	jailbreakEntitlements = "Swipterm/Jailbreak.entitlements"
	defaultRepository     = "swipt-automation/Swipterm"
	packageDescription    = "A container environment and Ghostty-based terminal for iOS."
)

type metadata struct {
	Commit   string        `json:"commit,omitempty"`
	Version  string        `json:"version"`
	Build    json.Number   `json:"build"`
	Packages []debMetadata `json:"packages,omitempty"`
}

type debMetadata struct {
	Asset   string `json:"asset"`
	Control string `json:"control"`
	Size    int64  `json:"size"`
	MD5     string `json:"md5"`
	SHA1    string `json:"sha1"`
	SHA256  string `json:"sha256"`
	SHA512  string `json:"sha512"`
}

var infoPlistName = regexp.MustCompile(`^Payload/[^/]+\.app/Info\.plist$`)

func githubRepository() string {
	if repository := os.Getenv("GITHUB_REPOSITORY"); repository != "" {
		return repository
	}
	return defaultRepository
}

func verifyNightly() metadata {
	content, err := os.ReadFile(metadataPath)
	if err != nil {
		log.Fatal(err)
	}
	var released metadata
	if err := json.Unmarshal(content, &released); err != nil {
		log.Fatal("decode ", metadataPath, ": ", err)
	}
	if !sameApp(released.Commit, "nightly") || released.Build.String() != readInfoPlist()["CFBundleVersion"].(string) {
		log.Fatal("nightly was updated during the release, run it again")
	}
	return released
}

func writeMetadata(commit string) {
	info := readInfoPlist()
	packages := make([]debMetadata, 0, len(debTargets))
	for _, target := range debTargets {
		packages = append(packages, inspectDeb(filepath.Join("build", target.assetName)))
	}
	content, err := json.Marshal(metadata{
		Commit:   commit,
		Version:  info["CFBundleShortVersionString"].(string),
		Build:    json.Number(info["CFBundleVersion"].(string)),
		Packages: packages,
	})
	if err != nil {
		log.Fatal("encode ", metadataPath, ": ", err)
	}
	err = os.WriteFile(metadataPath, append(content, '\n'), 0o644)
	if err != nil {
		log.Fatal(err)
	}
}

func readInfoPlist() map[string]any {
	archive, err := zip.OpenReader(ipaPath)
	if err != nil {
		log.Fatal("open IPA archive ", ipaPath, ": ", err)
	}
	defer archive.Close()
	return readArchivedPlist(findInfoPlist(&archive.Reader, ipaPath))
}

func findInfoPlist(archive *zip.Reader, packagePath string) *zip.File {
	index := slices.IndexFunc(archive.File, func(file *zip.File) bool {
		return infoPlistName.MatchString(file.Name)
	})
	if index < 0 {
		log.Fatal("missing Info.plist in ", packagePath)
	}
	return archive.File[index]
}

func readArchivedPlist(file *zip.File) map[string]any {
	reader, err := file.Open()
	if err != nil {
		log.Fatal("open ", file.Name, " in IPA: ", err)
	}
	content, err := io.ReadAll(reader)
	reader.Close()
	if err != nil {
		log.Fatal("read ", file.Name, " in IPA: ", err)
	}
	return parsePlist(content)
}

func parsePlist(content []byte) map[string]any {
	var values map[string]any
	if _, err := plist.Unmarshal(content, &values); err != nil {
		log.Fatal("decode archived Info.plist: ", err)
	}
	return values
}

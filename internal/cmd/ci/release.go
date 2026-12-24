package main

import (
	"archive/zip"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"flag"
	"io"
	"log"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"howett.net/plist"
)

const (
	ipaPath               = "build/Swipterm.ipa"
	tipaPath              = "build/Swipterm.tipa"
	metadataPath          = "build/metadata.json"
	altStorePath          = "build/altstore"
	sideloadEntitlements  = "Swipterm/Sideload.entitlements"
	jailbreakEntitlements = "Swipterm/Jailbreak.entitlements"
	defaultRepository     = "swipt-automation/Swipterm"
	packageDescription    = "A container environment and Ghostty-based terminal for iOS."
)

type metadata struct {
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

type source struct {
	Name       string `json:"name"`
	Identifier string `json:"identifier"`
	SourceURL  string `json:"sourceURL"`
	IconURL    string `json:"iconURL"`
	Website    string `json:"website"`
	Apps       []app  `json:"apps"`
	News       []any  `json:"news"`
}

type app struct {
	Name                 string       `json:"name"`
	BundleIdentifier     string       `json:"bundleIdentifier"`
	DeveloperName        string       `json:"developerName"`
	LocalizedDescription string       `json:"localizedDescription"`
	IconURL              string       `json:"iconURL"`
	Category             string       `json:"category"`
	Versions             []appVersion `json:"versions"`
	AppPermissions       permissions  `json:"appPermissions"`
}

type appVersion struct {
	Version         string `json:"version"`
	AbsoluteVersion string `json:"absoluteVersion,omitempty"`
	BuildVersion    string `json:"buildVersion"`
	Date            string `json:"date"`
	DownloadURL     string `json:"downloadURL"`
	Size            int64  `json:"size"`
	SHA256          string `json:"sha256"`
	MinOSVersion    string `json:"minOSVersion"`
}

type permissions struct {
	Entitlements []string          `json:"entitlements"`
	Privacy      map[string]string `json:"privacy"`
}

var (
	infoPlistName          = regexp.MustCompile(`^Payload/[^/]+\.app/Info\.plist$`)
	extensionInfoPlistName = regexp.MustCompile(`^Payload/[^/]+\.app/PlugIns/([^/]+\.appex)/Info\.plist$`)
)

func githubRepository() string {
	if repository := os.Getenv("GITHUB_REPOSITORY"); repository != "" {
		return repository
	}
	return defaultRepository
}

func writeMetadata() {
	info := readInfoPlist()
	packages := make([]debMetadata, 0, len(debTargets))
	for _, target := range debTargets {
		packages = append(packages, inspectDeb(filepath.Join("build", target.assetName)))
	}
	content, err := json.Marshal(metadata{
		Version:  info["CFBundleShortVersionString"].(string),
		Build:    json.Number(info["CFBundleVersion"].(string)),
		Packages: packages,
	})
	if err != nil {
		log.Fatal(err)
	}
	err = os.WriteFile(metadataPath, append(content, '\n'), 0o644)
	if err != nil {
		log.Fatal(err)
	}
}

func buildAltStoreSource(arguments []string) {
	flags := flag.NewFlagSet("altstore", flag.ExitOnError)
	tag := flags.String("tag", "nightly", "release tag")
	flags.Parse(arguments)
	repository := githubRepository()
	websiteURL := "https://github.com/" + repository
	releaseURL := websiteURL + "/releases/download/" + *tag + "/"
	sourceBaseURL := releaseURL
	info := readInfoPlist()
	shortVersion := info["CFBundleShortVersionString"].(string)
	buildVersion := info["CFBundleVersion"].(string)
	bundleIdentifier := info["CFBundleIdentifier"].(string)
	name := "Swipterm Nightly"
	identifierSuffix := ""
	trollAppsAbsoluteVersion := shortVersion + " (" + buildVersion + ")"
	if *tag != "nightly" {
		name = "Swipterm"
		identifierSuffix = ".stable"
		sourceBaseURL = websiteURL + "/releases/latest/download/"
		trollAppsAbsoluteVersion = shortVersion
	}
	publishedAt := time.Now().UTC().Format(time.RFC3339)
	if err := os.MkdirAll(altStorePath, 0o755); err != nil {
		log.Fatal(err)
	}
	specs := []struct {
		fileName         string
		identifier       string
		packagePath      string
		entitlementsPath string
		version          string
		absoluteVersion  string
	}{
		{
			fileName:         "altstore.json",
			identifier:       bundleIdentifier + identifierSuffix,
			packagePath:      ipaPath,
			entitlementsPath: sideloadEntitlements,
			version:          shortVersion,
		},
		{
			fileName:         "trollapps.json",
			identifier:       bundleIdentifier + ".trollapps" + identifierSuffix,
			packagePath:      tipaPath,
			entitlementsPath: jailbreakEntitlements,
			version:          shortVersion + "." + buildVersion,
			absoluteVersion:  trollAppsAbsoluteVersion,
		},
	}
	for _, spec := range specs {
		content, err := os.ReadFile(spec.packagePath)
		if err != nil {
			log.Fatal(err)
		}
		hash := sha256.Sum256(content)
		appSource := source{
			Name:       name,
			Identifier: spec.identifier,
			SourceURL:  sourceBaseURL + spec.fileName,
			IconURL:    releaseURL + "icon.png",
			Website:    websiteURL,
			Apps: []app{{
				Name:                 info["CFBundleDisplayName"].(string),
				BundleIdentifier:     bundleIdentifier,
				DeveloperName:        "nekohasekai",
				LocalizedDescription: packageDescription,
				IconURL:              releaseURL + "icon.png",
				Category:             "developer",
				Versions: []appVersion{{
					Version:         spec.version,
					AbsoluteVersion: spec.absoluteVersion,
					BuildVersion:    buildVersion,
					Date:            publishedAt,
					DownloadURL:     releaseURL + filepath.Base(spec.packagePath),
					Size:            int64(len(content)),
					SHA256:          hex.EncodeToString(hash[:]),
					MinOSVersion:    info["MinimumOSVersion"].(string),
				}},
				AppPermissions: readPermissions(spec.packagePath, spec.entitlementsPath),
			}},
			News: []any{},
		}
		output, err := json.MarshalIndent(appSource, "", "  ")
		if err != nil {
			log.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(altStorePath, spec.fileName), append(output, '\n'), 0o644); err != nil {
			log.Fatal(err)
		}
	}
}

func readPermissions(packagePath, entitlementsPath string) permissions {
	archive, err := zip.OpenReader(packagePath)
	if err != nil {
		log.Fatal(err)
	}
	defer archive.Close()
	entitlements := make(map[string]any)
	privacy := make(map[string]string)
	addBundle := func(infoPlist *zip.File, entitlementsPath string) {
		content, err := os.ReadFile(entitlementsPath)
		if err != nil {
			log.Fatal(err)
		}
		maps.Copy(entitlements, parsePlist(content))
		for key, value := range readArchivedPlist(infoPlist) {
			description, isString := value.(string)
			if isString && strings.Contains(key, "UsageDescription") {
				privacy[key] = description
			}
		}
	}
	for _, file := range archive.File {
		if match := extensionInfoPlistName.FindStringSubmatch(file.Name); match != nil {
			addBundle(file, extensionEntitlements(match[1]))
		}
	}
	addBundle(findInfoPlist(&archive.Reader, packagePath), entitlementsPath)
	return permissions{
		Entitlements: slices.Sorted(maps.Keys(entitlements)),
		Privacy:      privacy,
	}
}

func readInfoPlist() map[string]any {
	archive, err := zip.OpenReader(ipaPath)
	if err != nil {
		log.Fatal(err)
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
		log.Fatal(err)
	}
	content, err := io.ReadAll(reader)
	reader.Close()
	if err != nil {
		log.Fatal(err)
	}
	return parsePlist(content)
}

func parsePlist(content []byte) map[string]any {
	var values map[string]any
	if _, err := plist.Unmarshal(content, &values); err != nil {
		log.Fatal(err)
	}
	return values
}

package main

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"crypto/md5"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"howett.net/plist"
)

const (
	debugPath         = "build/Debug"
	packageMaintainer = "nekohasekai <i@sekai.icu>"
	usbHelper         = "usb-helper"
	commandLineTool   = "swipterm-cli"
	arMagic           = "!<arch>\n"
	arHeaderSize      = 60
)

type debTarget struct {
	architecture  string
	installPrefix string
	assetName     string
}

var debTargets = []debTarget{
	{
		architecture:  "iphoneos-arm64",
		installPrefix: "/var/jb",
		assetName:     "Swipterm-iphoneos-arm64.deb",
	},
	{
		architecture:  "iphoneos-arm64e",
		installPrefix: "",
		assetName:     "Swipterm-iphoneos-arm64e.deb",
	},
}

type buildProducts struct {
	app   string
	tools []string
}

var (
	sideloadProducts  = archivedProducts("build/Swipterm-Sideload.xcarchive", usbHelper)
	jailbreakProducts = archivedProducts("build/Swipterm-Jailbreak.xcarchive", usbHelper, commandLineTool)
)

func archivedProducts(archivePath string, tools ...string) buildProducts {
	products := buildProducts{app: filepath.Join(archivePath, "Products/Applications/Swipterm.app")}
	for _, tool := range tools {
		products.tools = append(products.tools, filepath.Join(archivePath, "Products/usr/libexec", tool))
	}
	return products
}

func packageDebug(format, productsDir string) error {
	products := buildProducts{
		app:   filepath.Join(productsDir, "Swipterm.app"),
		tools: []string{filepath.Join(productsDir, usbHelper), filepath.Join(productsDir, commandLineTool)},
	}
	if err := os.MkdirAll(debugPath, 0o755); err != nil {
		return err
	}
	switch format {
	case "ipa":
		stagingDir, err := os.MkdirTemp("", "swipterm-package-*")
		if err != nil {
			return err
		}
		defer os.RemoveAll(stagingDir)
		return products.writeIPA(stagingDir, filepath.Join(debugPath, "Swipterm.ipa"))
	case "deb":
		if err := os.RemoveAll(filepath.Join(debugPath, "Swipterm.app")); err != nil {
			return err
		}
		return products.writeDebs(debugPath, debugPath, "debug", gzip.BestSpeed)
	default:
		return errors.New("unknown debug package format: " + format)
	}
}

func packageArtifacts(formats []string) {
	packagers := map[string]func(stagingDir string) error{
		"ipa":  packageIPA,
		"tipa": packageTIPA,
		"deb":  packageDebs,
	}
	if len(formats) == 0 {
		formats = []string{"ipa", "tipa", "deb"}
	}
	for _, format := range formats {
		packager, supported := packagers[format]
		if !supported {
			log.Fatal("unknown package format: ", format)
		}
		stagingDir, err := os.MkdirTemp("", "swipterm-package-*")
		if err != nil {
			log.Fatal(err)
		}
		err = packager(stagingDir)
		os.RemoveAll(stagingDir)
		if err != nil {
			log.Fatalf("package %s: %v", format, err)
		}
	}
}

func packageIPA(stagingDir string) error {
	return sideloadProducts.writeIPA(stagingDir, ipaPath)
}

func (p buildProducts) writeIPA(stagingDir, outputPath string) error {
	appDir := filepath.Join(stagingDir, "Swipterm.app")
	if err := copyAppBundle(p.app, appDir); err != nil {
		return err
	}
	if err := codesignAppBundle(appDir, sideloadEntitlements); err != nil {
		return err
	}
	return writeAppZip(appDir, outputPath)
}

func packageTIPA(stagingDir string) error {
	appDir, info, err := sideloadProducts.stageJailbreakApp(stagingDir)
	if err != nil {
		return err
	}
	// TrollApps compares only CFBundleShortVersionString against version and ignores CFBundleVersion
	// (TrollApps RepoManager.swift:349-360, Apps.swift:47-50).
	info["CFBundleShortVersionString"] = info["CFBundleShortVersionString"].(string) + "." + info["CFBundleVersion"].(string)
	plistBytes, err := plist.Marshal(info, plist.BinaryFormat)
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(appDir, "Info.plist"), plistBytes, 0o644); err != nil {
		return err
	}
	if err := codesignAppBundle(appDir, jailbreakEntitlements); err != nil {
		return err
	}
	return writeAppZip(appDir, tipaPath)
}

func packageDebs(stagingDir string) error {
	return jailbreakProducts.writeDebs(stagingDir, "build", "nightly", gzip.BestCompression)
}

func (p buildProducts) writeDebs(stagingDir, outputDir, prerelease string, compressionLevel int) error {
	appDir, info, err := p.stageJailbreakApp(stagingDir)
	if err != nil {
		return err
	}
	if err := codesignAppBundle(appDir, jailbreakEntitlements); err != nil {
		return err
	}

	version := info["CFBundleShortVersionString"].(string) + "~" + prerelease + "." + info["CFBundleVersion"].(string)
	repository := githubRepository()
	for _, target := range debTargets {
		if err := writeDeb(appDir, info, version, repository, target, compressionLevel, filepath.Join(outputDir, target.assetName)); err != nil {
			return err
		}
	}
	return nil
}

func (p buildProducts) stageJailbreakApp(stagingDir string) (appDir string, info map[string]any, err error) {
	appDir = filepath.Join(stagingDir, "Swipterm.app")
	if err := copyAppBundle(p.app, appDir); err != nil {
		return "", nil, err
	}
	extensions, err := appExtensions(appDir)
	if err != nil {
		return "", nil, err
	}
	for _, extension := range extensions {
		if err := os.RemoveAll(extension); err != nil {
			return "", nil, err
		}
	}
	for _, tool := range p.tools {
		content, err := os.ReadFile(tool)
		if err != nil {
			return "", nil, err
		}
		toolPath := filepath.Join(appDir, filepath.Base(tool))
		if err := os.WriteFile(toolPath, content, 0o755); err != nil {
			return "", nil, err
		}
		if err := codesign("--force", "--sign", "-", "--timestamp=none", "--entitlements", jailbreakEntitlements, toolPath); err != nil {
			return "", nil, err
		}
	}
	plistBytes, err := os.ReadFile(filepath.Join(appDir, "Info.plist"))
	if err != nil {
		return "", nil, err
	}
	if _, err := plist.Unmarshal(plistBytes, &info); err != nil {
		return "", nil, fmt.Errorf("decode %s: %w", filepath.Join(appDir, "Info.plist"), err)
	}
	return appDir, info, nil
}

func restampDebs() {
	version := readInfoPlist()["CFBundleShortVersionString"].(string)
	for _, target := range debTargets {
		if err := restampDebVersion(filepath.Join("build", target.assetName), version); err != nil {
			log.Fatalf("restamp %s for version %s: %v", target.assetName, version, err)
		}
	}
}

func copyAppBundle(sourceDir, destinationDir string) error {
	return filepath.WalkDir(sourceDir, func(currentPath string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(sourceDir, currentPath)
		if err != nil {
			return err
		}
		switch entry.Name() {
		case "_CodeSignature":
			return filepath.SkipDir
		case "embedded.mobileprovision":
			return nil
		}
		targetPath := filepath.Join(destinationDir, rel)
		info, err := entry.Info()
		if err != nil {
			return err
		}
		mode := info.Mode()
		switch {
		case mode.IsDir():
			return os.MkdirAll(targetPath, mode.Perm()|0o700)
		case mode&fs.ModeSymlink != 0:
			linkTarget, err := os.Readlink(currentPath)
			if err != nil {
				return err
			}
			return os.Symlink(linkTarget, targetPath)
		default:
			data, err := os.ReadFile(currentPath)
			if err != nil {
				return err
			}
			return os.WriteFile(targetPath, data, mode.Perm())
		}
	})
}

func appExtensions(appDir string) ([]string, error) {
	return filepath.Glob(filepath.Join(appDir, "PlugIns", "*.appex"))
}

func extensionEntitlements(extension string) string {
	name := strings.TrimSuffix(filepath.Base(extension), ".appex")
	return filepath.Join(name, name+".entitlements")
}

func codesignAppBundle(appDir, entitlementsFile string) error {
	extensions, err := appExtensions(appDir)
	if err != nil {
		return err
	}
	for _, extension := range extensions {
		if err := codesignBundle(extension, extensionEntitlements(extension)); err != nil {
			return err
		}
	}
	return codesignBundle(appDir, entitlementsFile)
}

func codesignBundle(bundleDir, entitlementsFile string) error {
	// Embedded Swift compatibility dylibs carry Apple's signature, which jailbroken iOS rejects outside system paths.
	frameworksDir := filepath.Join(bundleDir, "Frameworks")
	if entries, err := os.ReadDir(frameworksDir); err == nil {
		for _, entry := range entries {
			name := entry.Name()
			if !strings.HasSuffix(name, ".dylib") && !strings.HasSuffix(name, ".framework") {
				continue
			}
			if err := codesign("--force", "--sign", "-", "--timestamp=none", filepath.Join(frameworksDir, name)); err != nil {
				return err
			}
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return codesign("--force", "--sign", "-", "--timestamp=none", "--entitlements", entitlementsFile, bundleDir)
}

func codesign(args ...string) error {
	command := exec.Command("/usr/bin/codesign", args...)
	command.Stdout = os.Stdout
	command.Stderr = os.Stderr
	if err := command.Run(); err != nil {
		return fmt.Errorf("codesign %s: %w", strings.Join(args, " "), err)
	}
	return nil
}

func writeAppZip(appDir, outputPath string) error {
	file, err := os.OpenFile(outputPath, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	defer file.Close()

	archive := zip.NewWriter(file)
	dirHeader := &zip.FileHeader{Name: "Payload/", Method: zip.Store}
	dirHeader.SetMode(fs.ModeDir | 0o755)
	if _, err := archive.CreateHeader(dirHeader); err != nil {
		return err
	}

	err = filepath.WalkDir(appDir, func(currentPath string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(appDir, currentPath)
		if err != nil {
			return err
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		archivePath := "Payload/Swipterm.app"
		if rel != "." {
			archivePath += "/" + filepath.ToSlash(rel)
		}
		header, err := zip.FileInfoHeader(info)
		if err != nil {
			return err
		}
		header.Name = archivePath
		header.SetMode(info.Mode())

		mode := info.Mode()
		switch {
		case mode.IsDir():
			header.Name += "/"
			header.Method = zip.Store
			_, err = archive.CreateHeader(header)
			return err
		case mode&fs.ModeSymlink != 0:
			header.Method = zip.Store
			writer, err := archive.CreateHeader(header)
			if err != nil {
				return err
			}
			linkTarget, err := os.Readlink(currentPath)
			if err != nil {
				return err
			}
			_, err = io.WriteString(writer, linkTarget)
			return err
		default:
			header.Method = zip.Deflate
			writer, err := archive.CreateHeader(header)
			if err != nil {
				return err
			}
			source, err := os.Open(currentPath)
			if err != nil {
				return err
			}
			_, copyErr := io.Copy(writer, source)
			closeErr := source.Close()
			return errors.Join(copyErr, closeErr)
		}
	})
	if err != nil {
		return err
	}
	if err := archive.Close(); err != nil {
		return err
	}
	return file.Close()
}

func writeDeb(appDir string, info map[string]any, debVersion, repository string, target debTarget, compressionLevel int, outputPath string) error {
	now := time.Now().UTC().Truncate(time.Second)

	var dataBuf bytes.Buffer
	installedBytes, err := writeDebDataTarGz(&dataBuf, appDir, target.installPrefix, compressionLevel, now)
	if err != nil {
		return err
	}

	appPath := target.installPrefix + "/Applications/Swipterm.app"
	uicachePath := target.installPrefix + "/usr/bin/uicache"
	control := fmt.Sprintf(
		"Package: %s\nName: %s\nVersion: %s\nArchitecture: %s\nMaintainer: %s\nAuthor: %s\nSection: Terminal Support\nPriority: optional\nDepends: firmware (>= %s)\nInstalled-Size: %d\nHomepage: https://github.com/%s\nDescription: %s\n Boots unmodified ARM64 Linux kernels and runs macOS programs natively.\n",
		strings.ToLower(info["CFBundleIdentifier"].(string)),
		info["CFBundleDisplayName"].(string),
		debVersion,
		target.architecture,
		packageMaintainer,
		packageMaintainer,
		info["MinimumOSVersion"].(string),
		(installedBytes+1023)/1024,
		repository,
		packageDescription,
	)
	postinst := fmt.Sprintf("#!/bin/sh\nif [ \"${1:-}\" = configure ]; then\n    if command -v uicache >/dev/null 2>&1; then\n        uicache -p %s\n    elif [ -x %s ]; then\n        %s -p %s\n    fi\nfi\nexit 0\n", appPath, uicachePath, uicachePath, appPath)
	prerm := fmt.Sprintf("#!/bin/sh\nif [ \"${1:-}\" = remove ] || [ \"${1:-}\" = deconfigure ]; then\n    if command -v uicache >/dev/null 2>&1; then\n        uicache -u %s\n    elif [ -x %s ]; then\n        %s -u %s\n    fi\nfi\nexit 0\n", appPath, uicachePath, uicachePath, appPath)

	var controlBuf bytes.Buffer
	if err := writeDebControlTarGz(&controlBuf, control, postinst, prerm, now); err != nil {
		return err
	}

	var debBuf bytes.Buffer
	debBuf.WriteString(arMagic)
	writeArMember(&debBuf, "debian-binary", now, []byte("2.0\n"))
	writeArMember(&debBuf, "control.tar.gz", now, controlBuf.Bytes())
	writeArMember(&debBuf, "data.tar.gz", now, dataBuf.Bytes())
	return os.WriteFile(outputPath, debBuf.Bytes(), 0o644)
}

func writeDebDataTarGz(output io.Writer, appDir, installPrefix string, compressionLevel int, modTime time.Time) (int64, error) {
	gzipWriter, err := gzip.NewWriterLevel(output, compressionLevel)
	if err != nil {
		return 0, err
	}
	tarWriter := tar.NewWriter(gzipWriter)

	ancestors := []string{"./"}
	prefixTrimmed := strings.Trim(installPrefix, "/")
	if prefixTrimmed != "" {
		current := "."
		for _, segment := range strings.Split(prefixTrimmed, "/") {
			current += "/" + segment
			ancestors = append(ancestors, current+"/")
		}
	}
	rootPrefix := "."
	if prefixTrimmed != "" {
		rootPrefix = "./" + prefixTrimmed
	}
	appsPrefix := rootPrefix + "/Applications"
	ancestors = append(ancestors, appsPrefix+"/", rootPrefix+"/usr/", rootPrefix+"/usr/bin/")

	for _, dirPath := range ancestors {
		if err := tarWriter.WriteHeader(&tar.Header{
			Typeflag: tar.TypeDir,
			Name:     dirPath,
			Mode:     0o755,
			Uname:    "root",
			Gname:    "wheel",
			ModTime:  modTime,
			Format:   tar.FormatGNU,
		}); err != nil {
			return 0, err
		}
	}

	if err := tarWriter.WriteHeader(&tar.Header{
		Typeflag: tar.TypeSymlink,
		Name:     rootPrefix + "/usr/bin/swipterm",
		Linkname: "../../Applications/Swipterm.app/" + commandLineTool,
		Mode:     0o755,
		Uname:    "root",
		Gname:    "wheel",
		ModTime:  modTime,
		Format:   tar.FormatGNU,
	}); err != nil {
		return 0, err
	}

	var installedBytes int64
	appTarBase := appsPrefix + "/Swipterm.app"
	err = filepath.WalkDir(appDir, func(currentPath string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(appDir, currentPath)
		if err != nil {
			return err
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		tarPath := appTarBase
		if rel != "." {
			tarPath += "/" + filepath.ToSlash(rel)
		}
		mode := info.Mode()
		perm := mode.Perm()
		switch {
		case mode.IsDir():
			perm |= 0o755
		case mode&fs.ModeSymlink == 0:
			perm |= 0o444
			if perm&0o100 != 0 {
				perm |= 0o111
			}
		}
		header := &tar.Header{
			Name:    tarPath,
			Mode:    int64(perm),
			Uname:   "root",
			Gname:   "wheel",
			ModTime: modTime,
			Format:  tar.FormatGNU,
		}
		switch {
		case mode.IsDir():
			header.Typeflag = tar.TypeDir
			header.Name += "/"
			return tarWriter.WriteHeader(header)
		case mode&fs.ModeSymlink != 0:
			linkTarget, err := os.Readlink(currentPath)
			if err != nil {
				return err
			}
			header.Typeflag = tar.TypeSymlink
			header.Linkname = linkTarget
			return tarWriter.WriteHeader(header)
		default:
			header.Typeflag = tar.TypeReg
			header.Size = info.Size()
			installedBytes += info.Size()
			if err := tarWriter.WriteHeader(header); err != nil {
				return err
			}
			source, err := os.Open(currentPath)
			if err != nil {
				return err
			}
			_, copyErr := io.Copy(tarWriter, source)
			closeErr := source.Close()
			return errors.Join(copyErr, closeErr)
		}
	})
	if err != nil {
		return 0, err
	}
	if err := tarWriter.Close(); err != nil {
		return 0, err
	}
	return installedBytes, gzipWriter.Close()
}

func writeDebControlTarGz(output io.Writer, control, postinst, prerm string, modTime time.Time) error {
	gzipWriter, err := gzip.NewWriterLevel(output, gzip.BestCompression)
	if err != nil {
		return err
	}
	tarWriter := tar.NewWriter(gzipWriter)

	if err := tarWriter.WriteHeader(&tar.Header{
		Typeflag: tar.TypeDir,
		Name:     "./",
		Mode:     0o755,
		Uname:    "root",
		Gname:    "wheel",
		ModTime:  modTime,
		Format:   tar.FormatGNU,
	}); err != nil {
		return err
	}

	for _, entry := range []struct {
		name    string
		mode    int64
		content string
	}{
		{name: "./control", mode: 0o644, content: control},
		{name: "./postinst", mode: 0o755, content: postinst},
		{name: "./prerm", mode: 0o755, content: prerm},
	} {
		if err := tarWriter.WriteHeader(&tar.Header{
			Typeflag: tar.TypeReg,
			Name:     entry.name,
			Mode:     entry.mode,
			Size:     int64(len(entry.content)),
			Uname:    "root",
			Gname:    "wheel",
			ModTime:  modTime,
			Format:   tar.FormatGNU,
		}); err != nil {
			return err
		}
		if _, err := io.WriteString(tarWriter, entry.content); err != nil {
			return err
		}
	}
	if err := tarWriter.Close(); err != nil {
		return err
	}
	return gzipWriter.Close()
}

func writeArMember(output *bytes.Buffer, name string, modTime time.Time, body []byte) {
	fmt.Fprintf(output, "%-16s%-12d%-6d%-6d%-8s%-10d`\n", name, modTime.Unix(), 0, 0, "100644", len(body))
	output.Write(body)
	if len(body)%2 != 0 {
		output.WriteByte('\n')
	}
}

type arMember struct {
	name    string
	modTime time.Time
	body    []byte
}

func parseArMembers(data []byte) ([]arMember, error) {
	if !bytes.HasPrefix(data, []byte(arMagic)) {
		return nil, errors.New("invalid ar archive: missing !<arch> signature")
	}
	offset := len(arMagic)
	var members []arMember
	for offset < len(data) {
		if offset+arHeaderSize > len(data) {
			return nil, fmt.Errorf("ar header at byte %d (%d of %d bytes): %w", offset, len(data)-offset, arHeaderSize, io.ErrUnexpectedEOF)
		}
		raw := data[offset : offset+arHeaderSize]
		if raw[58] != '`' || raw[59] != '\n' {
			return nil, fmt.Errorf("invalid ar header at byte %d: unexpected trailer %q", offset, raw[58:60])
		}
		name := strings.TrimRight(strings.TrimRight(string(raw[0:16]), " "), "/")
		mtimeUnix, err := strconv.ParseInt(strings.TrimSpace(string(raw[16:28])), 10, 64)
		if err != nil {
			return nil, fmt.Errorf("ar member %q modification time: %w", name, err)
		}
		size, err := strconv.ParseInt(strings.TrimSpace(string(raw[48:58])), 10, 64)
		if err != nil {
			return nil, fmt.Errorf("ar member %q size: %w", name, err)
		}
		offset += arHeaderSize
		end := offset + int(size)
		if end > len(data) {
			return nil, fmt.Errorf("ar member %q at byte %d (%d of %d bytes): %w", name, offset, len(data)-offset, size, io.ErrUnexpectedEOF)
		}
		members = append(members, arMember{
			name:    name,
			modTime: time.Unix(mtimeUnix, 0).UTC(),
			body:    data[offset:end],
		})
		offset = end
		if size%2 != 0 {
			offset++
		}
	}
	return members, nil
}

func inspectDeb(debPath string) debMetadata {
	data, err := os.ReadFile(debPath)
	if err != nil {
		log.Fatal(err)
	}
	members, err := parseArMembers(data)
	if err != nil {
		log.Fatalf("read ar archive %s: %v", debPath, err)
	}
	var control string
	for _, member := range members {
		if member.name == "control.tar.gz" {
			gzReader, err := gzip.NewReader(bytes.NewReader(member.body))
			if err != nil {
				log.Fatalf("%s: decompress %s: %v", debPath, member.name, err)
			}
			tarReader := tar.NewReader(gzReader)
			for {
				header, err := tarReader.Next()
				if errors.Is(err, io.EOF) {
					break
				}
				if err != nil {
					log.Fatalf("%s: read tar header in %s: %v", debPath, member.name, err)
				}
				if path.Clean(header.Name) == "control" {
					rawControl, err := io.ReadAll(tarReader)
					if err != nil {
						log.Fatalf("%s: read %s in %s: %v", debPath, header.Name, member.name, err)
					}
					control = strings.TrimSpace(string(rawControl))
					break
				}
			}
			gzReader.Close()
			break
		}
	}
	if control == "" {
		log.Fatal("missing control in ", debPath)
	}
	md5Sum := md5.Sum(data)
	sha1Sum := sha1.Sum(data)
	sha256Sum := sha256.Sum256(data)
	sha512Sum := sha512.Sum512(data)
	return debMetadata{
		Asset:   filepath.Base(debPath),
		Control: control,
		Size:    int64(len(data)),
		MD5:     hex.EncodeToString(md5Sum[:]),
		SHA1:    hex.EncodeToString(sha1Sum[:]),
		SHA256:  hex.EncodeToString(sha256Sum[:]),
		SHA512:  hex.EncodeToString(sha512Sum[:]),
	}
}

func restampDebVersion(debPath, newVersion string) error {
	data, err := os.ReadFile(debPath)
	if err != nil {
		return err
	}
	members, err := parseArMembers(data)
	if err != nil {
		return err
	}
	var out bytes.Buffer
	out.WriteString(arMagic)
	now := time.Now().UTC().Truncate(time.Second)
	for _, member := range members {
		if member.name != "control.tar.gz" {
			writeArMember(&out, member.name, member.modTime, member.body)
			continue
		}
		updated, err := rewriteControlTarGzVersion(member.body, newVersion)
		if err != nil {
			return err
		}
		writeArMember(&out, member.name, now, updated)
	}
	return os.WriteFile(debPath, out.Bytes(), 0o644)
}

func rewriteControlTarGzVersion(controlTarGz []byte, newVersion string) ([]byte, error) {
	gzReader, err := gzip.NewReader(bytes.NewReader(controlTarGz))
	if err != nil {
		return nil, err
	}
	defer gzReader.Close()

	var output bytes.Buffer
	gzWriter, err := gzip.NewWriterLevel(&output, gzip.BestCompression)
	if err != nil {
		return nil, err
	}
	tarWriter := tar.NewWriter(gzWriter)
	tarReader := tar.NewReader(gzReader)

	for {
		header, err := tarReader.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, err
		}
		newHeader := *header
		newHeader.Format = tar.FormatGNU
		if path.Clean(header.Name) == "control" {
			rawControl, err := io.ReadAll(tarReader)
			if err != nil {
				return nil, err
			}
			updated := setControlField(string(rawControl), "Version", newVersion)
			newHeader.Size = int64(len(updated))
			if err := tarWriter.WriteHeader(&newHeader); err != nil {
				return nil, err
			}
			if _, err := io.WriteString(tarWriter, updated); err != nil {
				return nil, err
			}
		} else {
			if err := tarWriter.WriteHeader(&newHeader); err != nil {
				return nil, err
			}
			if header.Typeflag == tar.TypeReg {
				if _, err := io.Copy(tarWriter, tarReader); err != nil {
					return nil, err
				}
			}
		}
	}
	if err := tarWriter.Close(); err != nil {
		return nil, err
	}
	if err := gzWriter.Close(); err != nil {
		return nil, err
	}
	return output.Bytes(), nil
}

func setControlField(control, key, value string) string {
	prefix := key + ":"
	lines := strings.Split(strings.TrimRight(control, "\n"), "\n")
	for i, line := range lines {
		if strings.HasPrefix(line, prefix) {
			lines[i] = key + ": " + value
			return strings.Join(lines, "\n") + "\n"
		}
	}
	lines = append(lines, key+": "+value)
	return strings.Join(lines, "\n") + "\n"
}

func controlField(control, key string) string {
	prefix := key + ":"
	for _, line := range strings.Split(control, "\n") {
		if strings.HasPrefix(line, prefix) {
			return strings.TrimSpace(line[len(prefix):])
		}
	}
	return ""
}

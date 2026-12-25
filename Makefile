SHELL := /bin/bash -o pipefail
.SILENT:
.DEFAULT_GOAL := build_ios_ipa

# Xcode 27.3 maps only PROJECT_DIR, PROJECT_TEMP_DIR and BUILT_PRODUCTS_DIR for *_ENABLE_PROJECT_PREFIX_MAPPING
# (SWBUniversalPlatform.framework, Swift.xcspec and Clang.xcspec).
PREFIX_MAPPINGS := $$(DERIVED_DATA_DIR)=/^deriveddata $$(WORKSPACE_DIR)=/^workspace
DEBUG_SETTINGS := ARCHS=arm64 \
	COMPILATION_CACHE_ENABLE_CACHING=YES \
	COMPILATION_CACHE_CAS_PATH=$(abspath $(shell git rev-parse --path-format=absolute --git-common-dir)/../build/CompilationCache) \
	SWIFT_ENABLE_PREFIX_MAPPING=YES SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES \
	CLANG_ENABLE_PREFIX_MAPPING=YES CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES \
	SWIFT_OTHER_PREFIX_MAPPINGS='$(PREFIX_MAPPINGS)' CLANG_OTHER_PREFIX_MAPPINGS='$(PREFIX_MAPPINGS)'

# Xcode writes a new timestamp and new random names into every Assets.car it compiles, so CI passes ASSETS_CAR
# to keep shipping the same file until the assets change.
define reuse_assets
$(if $(ASSETS_CAR),if [ -f $(ASSETS_CAR) ]; then cp $(ASSETS_CAR) $(1)/Assets.car; else cp $(1)/Assets.car $(ASSETS_CAR); fi)
endef

XCODE_TARGETS := build_ios build_ios_ipa build_ios_jailbreak build_ios_simulator release_ios archive_ios upload_ios export_ios archive_sideload archive_jailbreak ipa tipa deb dist archive_ios_ipa

ifeq (,$(XCODE_BUILD_LOCKED)$(findstring n,$(firstword -$(MAKEFLAGS))))
XCODE_GOALS := $(filter $(XCODE_TARGETS),$(or $(MAKECMDGOALS),$(.DEFAULT_GOAL)))
$(XCODE_TARGETS): xcode_build
.PHONY: xcode_build
xcode_build:
	mkdir -p build
	lockf -k build/.xcodebuild.lock $(MAKE) XCODE_BUILD_LOCKED=1 $(XCODE_GOALS)
else
.NOTPARALLEL:

build_ios:
	xcodebuild build -allowProvisioningUpdates -skipMacroValidation -derivedDataPath build/DerivedData $(DEBUG_SETTINGS) $(XCODEBUILD_FLAGS) -scheme Swipterm -configuration Debug -destination 'generic/platform=iOS' | xcbeautify | grep -A 10 -e "Build Succeeded" -e "BUILD FAILED" -e "❌"

build_ios_ipa:
	xcodebuild build -skipMacroValidation -derivedDataPath build/DerivedData $(DEBUG_SETTINGS) $(XCODEBUILD_FLAGS) -scheme Swipterm-Sideload -configuration Debug -destination 'generic/platform=iOS' \
		CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO | xcbeautify
	go run ./internal/cmd/ci package_debug ipa build/DerivedData/Build/Products/Debug-iphoneos

build_ios_jailbreak:
	xcodebuild build -skipMacroValidation -derivedDataPath build/DerivedData $(DEBUG_SETTINGS) $(XCODEBUILD_FLAGS) -scheme Swipterm-Sideload -configuration Debug -destination 'generic/platform=iOS' \
		CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO SWIPTERM_JAILBREAK_CONDITION=JAILBREAK | xcbeautify
	go run ./internal/cmd/ci package_debug app build/DerivedData/Build/Products/Debug-iphoneos

build_ios_simulator:
	xcodebuild build -skipMacroValidation -derivedDataPath build/DerivedData $(DEBUG_SETTINGS) $(XCODEBUILD_FLAGS) -scheme Swipterm -configuration Debug -destination 'generic/platform=iOS Simulator' | xcbeautify | grep -A 10 -e "Build Succeeded" -e "BUILD FAILED" -e "❌"

release_ios: archive_ios upload_ios

archive_ios:
	rm -rf build/Swipterm-iOS.xcarchive
	xcodebuild archive -skipMacroValidation -derivedDataPath build/DerivedData $(XCODEBUILD_FLAGS) -scheme Swipterm -configuration Release -destination 'generic/platform=iOS' -archivePath build/Swipterm-iOS.xcarchive | xcbeautify

upload_ios:
	xcodebuild -exportArchive -archivePath build/Swipterm-iOS.xcarchive -exportOptionsPlist Swipterm/Upload.plist

export_ios:
	rm -rf build/Swipterm-iOS
	xcodebuild -exportArchive -archivePath build/Swipterm-iOS.xcarchive -exportOptionsPlist Swipterm/Export.plist -exportPath build/Swipterm-iOS

archive_sideload:
	rm -rf build/Swipterm-Sideload.xcarchive
	xcodebuild archive -skipMacroValidation -derivedDataPath build/DerivedData $(XCODEBUILD_FLAGS) -scheme Swipterm-Sideload -configuration Release -destination 'generic/platform=iOS' -archivePath build/Swipterm-Sideload.xcarchive \
		CODE_SIGNING_ALLOWED=NO COPY_PHASE_STRIP=NO SWIPTERM_BUILD_CONDITION=SIDELOAD | xcbeautify
	$(call reuse_assets,build/Swipterm-Sideload.xcarchive/Products/Applications/Swipterm.app)

archive_jailbreak:
	rm -rf build/Swipterm-Jailbreak.xcarchive
	xcodebuild archive -skipMacroValidation -derivedDataPath build/DerivedData $(XCODEBUILD_FLAGS) -scheme Swipterm-Sideload -configuration Release -destination 'generic/platform=iOS' -archivePath build/Swipterm-Jailbreak.xcarchive \
		CODE_SIGNING_ALLOWED=NO SWIPTERM_BUILD_CONDITION=SIDELOAD SWIPTERM_JAILBREAK_CONDITION=JAILBREAK | xcbeautify
	$(call reuse_assets,build/Swipterm-Jailbreak.xcarchive/Products/Applications/Swipterm.app)

ipa tipa: archive_sideload
deb: archive_jailbreak
ipa tipa deb:
	go run ./internal/cmd/ci package $@

dist archive_ios_ipa: ipa tipa deb

endif

screenshots_ios:
	go run ./internal/cmd/screenshots $(SCREENSHOT_FLAGS)

icon:
	mkdir -p build
	"$$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool" Swipterm/Resources/AppIcon.icon \
		--export-image --output-file build/icon.png --platform iOS --rendition Default --width 568 --height 568 --scale 1 > /dev/null
	# AltStore draws icons on a white background, clipped to a circle or a height/5 corner radius
	# (AltStore fafd76e, AltStore/Components/AppIconImageView.swift:46-65), so the transparent
	# corners and edge highlight of the exported squircle show up as a white border.
	sips --cropToHeightWidth 512 512 build/icon.png > /dev/null

fmt:
	swiftformat Swipterm USBHelper CommandLineTool
	go fmt ./...

.PHONY: $(XCODE_TARGETS) screenshots_ios icon fmt

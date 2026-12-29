SHELL := /bin/bash -o pipefail
.SILENT:
.DEFAULT_GOAL := build_ios_ipa

DEBUG_SETTINGS := ARCHS=arm64

ifneq ($(shell command -v xcbeautify),)
XCODEBUILD_LOG = | xcbeautify
XCODEBUILD_SUMMARY = $(XCODEBUILD_LOG) | grep -A 10 -e "Build Succeeded" -e "BUILD FAILED" -e "❌"
endif

# Xcode writes a new timestamp and new random names into every Assets.car it compiles, so nightly builds pass ASSETS_CAR
# to keep shipping the same file until the assets change.
define reuse_assets
$(if $(ASSETS_CAR),if [ -f $(ASSETS_CAR) ]; then cp $(ASSETS_CAR) $(1)/Assets.car; else cp $(1)/Assets.car $(ASSETS_CAR); fi)
endef

XCODE_TARGETS := build_ios build_ios_ipa build_ios_jailbreak build_ios_simulator release_ios archive_ios upload_ios export_ios archive_sideload archive_jailbreak ipa tipa deb dist archive_ios_ipa archive_nightly

ifeq (,$(XCODE_BUILD_LOCKED)$(findstring n,$(firstword -$(MAKEFLAGS))))
XCODE_GOALS := $(filter $(XCODE_TARGETS),$(or $(MAKECMDGOALS),$(.DEFAULT_GOAL)))
$(XCODE_TARGETS): xcode_build
.PHONY: xcode_build
xcode_build:
	mkdir -p build
	lockf -k build/.xcodebuild.lock $(MAKE) XCODE_BUILD_LOCKED=1 $(XCODE_GOALS)
else
.NOTPARALLEL:

# Libraries that Git does not carry. Device builds link the first and put the second into DarwinWorker.
IDEVICE_LIB := ThirdParty/idevice/libidevice_ffi.a
RUNNER_LIB := ThirdParty/SwiptermKit/libdarwin_runner.dylib

$(IDEVICE_LIB): ThirdParty/idevice/build.sh
	sh $<

$(RUNNER_LIB): ThirdParty/SwiptermKit/build.sh ThirdParty/SwiptermKit/runner.patch
	sh $<

build_ios build_ios_ipa build_ios_jailbreak archive_ios archive_sideload archive_jailbreak archive_ios_ipa: $(IDEVICE_LIB) $(RUNNER_LIB)

build_ios:
	xcodebuild build -allowProvisioningUpdates -skipMacroValidation -derivedDataPath build/DerivedData $(DEBUG_SETTINGS) $(XCODEBUILD_FLAGS) -scheme Swipterm -configuration Debug -destination 'generic/platform=iOS' $(XCODEBUILD_SUMMARY)

build_ios_ipa:
	xcodebuild build -skipMacroValidation -derivedDataPath build/DerivedData $(DEBUG_SETTINGS) $(XCODEBUILD_FLAGS) -scheme Swipterm-Sideload -configuration Debug -destination 'generic/platform=iOS' \
		CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO $(XCODEBUILD_LOG)
	go run ./internal/cmd/ci package_debug ipa build/DerivedData/Build/Products/Debug-iphoneos

build_ios_jailbreak:
	xcodebuild build -skipMacroValidation -derivedDataPath build/DerivedData $(DEBUG_SETTINGS) $(XCODEBUILD_FLAGS) -scheme Swipterm-Sideload -configuration Debug -destination 'generic/platform=iOS' \
		CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO SWIPTERM_JAILBREAK_CONDITION=JAILBREAK $(XCODEBUILD_LOG)
	go run ./internal/cmd/ci package_debug app build/DerivedData/Build/Products/Debug-iphoneos

build_ios_simulator:
	xcodebuild build -skipMacroValidation -derivedDataPath build/DerivedData $(DEBUG_SETTINGS) $(XCODEBUILD_FLAGS) -scheme Swipterm -configuration Debug -destination 'generic/platform=iOS Simulator' $(XCODEBUILD_SUMMARY)

release_ios: archive_ios upload_ios

archive_ios:
	rm -rf build/Swipterm-iOS.xcarchive
	xcodebuild archive -skipMacroValidation -derivedDataPath build/DerivedData $(XCODEBUILD_FLAGS) -scheme Swipterm -configuration Release -destination 'generic/platform=iOS' -archivePath build/Swipterm-iOS.xcarchive $(XCODEBUILD_LOG)

upload_ios:
	xcodebuild -exportArchive -archivePath build/Swipterm-iOS.xcarchive -exportOptionsPlist Swipterm/Upload.plist

export_ios:
	rm -rf build/Swipterm-iOS
	xcodebuild -exportArchive -archivePath build/Swipterm-iOS.xcarchive -exportOptionsPlist Swipterm/Export.plist -exportPath build/Swipterm-iOS

archive_sideload:
	rm -rf build/Swipterm-Sideload.xcarchive
	xcodebuild archive -skipMacroValidation -derivedDataPath build/DerivedData $(XCODEBUILD_FLAGS) -scheme Swipterm-Sideload -configuration Release -destination 'generic/platform=iOS' -archivePath build/Swipterm-Sideload.xcarchive \
		CODE_SIGNING_ALLOWED=NO COPY_PHASE_STRIP=NO SWIPTERM_BUILD_CONDITION=SIDELOAD $(XCODEBUILD_LOG)
	$(call reuse_assets,build/Swipterm-Sideload.xcarchive/Products/Applications/Swipterm.app)

archive_jailbreak:
	rm -rf build/Swipterm-Jailbreak.xcarchive
	xcodebuild archive -skipMacroValidation -derivedDataPath build/DerivedData $(XCODEBUILD_FLAGS) -scheme Swipterm-Sideload -configuration Release -destination 'generic/platform=iOS' -archivePath build/Swipterm-Jailbreak.xcarchive \
		CODE_SIGNING_ALLOWED=NO SWIPTERM_BUILD_CONDITION=SIDELOAD SWIPTERM_JAILBREAK_CONDITION=JAILBREAK $(XCODEBUILD_LOG)
	$(call reuse_assets,build/Swipterm-Jailbreak.xcarchive/Products/Applications/Swipterm.app)

ipa tipa: archive_sideload
deb: archive_jailbreak
ipa tipa deb:
	go run ./internal/cmd/ci package $@

dist archive_ios_ipa: ipa tipa deb

archive_nightly: XCODEBUILD_FLAGS += MARKETING_VERSION=$(VERSION) CURRENT_PROJECT_VERSION=$(BUILD_NUMBER) COMPILATION_CACHE_ENABLE_CACHING=YES
archive_nightly: archive_ios_ipa
	rm -rf build/dSYMs
	ditto build/Swipterm-Sideload.xcarchive/dSYMs build/dSYMs/Sideload
	ditto build/Swipterm-Jailbreak.xcarchive/dSYMs build/dSYMs/Jailbreak
	ditto -c -k --keepParent build/dSYMs build/Swipterm-iOS.dSYMs.zip
	BUILD_COMMIT=$$(git rev-parse HEAD) go run ./internal/cmd/ci metadata
	mkdir -p build/nightly
	mv build/Swipterm.ipa build/Swipterm.tipa build/Swipterm-iphoneos-arm64.deb build/Swipterm-iphoneos-arm64e.deb \
		build/Swipterm-iOS.dSYMs.zip build/metadata.json build/nightly/

endif

build_nightly:
	bash .github/nightly.sh build

nightly: build_nightly
nightly upload:
	bash .github/nightly.sh upload

screenshots_ios:
	go run ./internal/cmd/screenshots $(SCREENSHOT_FLAGS)

fmt:
	swiftformat Swipterm USBHelper CommandLineTool
	go fmt ./...

.PHONY: $(XCODE_TARGETS) nightly build_nightly upload screenshots_ios fmt

SHELL := /bin/bash -o pipefail
.SILENT:
.DEFAULT_GOAL := build_ios_ipa

LOCAL_WORKSPACE := build/Swipterm-Local.xcworkspace
DEBUG_SETTINGS := ARCHS=arm64 $(if $(SWIPTERMKIT),-workspace $(LOCAL_WORKSPACE))

PREFIX_MAPPINGS = $$(WORKSPACE_DIR:dir:standardizepath)=/^wt $$(INDEX_DATA_STORE_DIR:dir:standardizepath:dir:standardizepath)=/^dd
XCODEBUILD_CACHE_FLAGS = COMPILATION_CACHE_ENABLE_CACHING=YES \
	SWIFT_ENABLE_PREFIX_MAPPING=YES CLANG_ENABLE_PREFIX_MAPPING=YES \
	'SWIFT_OTHER_PREFIX_MAPPINGS=$(PREFIX_MAPPINGS)' 'CLANG_OTHER_PREFIX_MAPPINGS=$(PREFIX_MAPPINGS)'
debug_products = "$$(xcodebuild -showBuildSettings -scheme $(1) -configuration Debug -destination 'generic/platform=$(2)' $(DEBUG_SETTINGS) $(XCODEBUILD_FLAGS) 2>/dev/null | awk -F ' = ' '/ BUILT_PRODUCTS_DIR = / { print $$2; exit }')"
DEBUG_PRODUCTS = $(call debug_products,Swipterm-Sideload,iOS)
MACOS_PRODUCTS = $(call debug_products,Swipterm-macOS,macOS)

ifneq ($(shell command -v xcbeautify),)
XCODEBUILD_LOG = | xcbeautify
XCODEBUILD_SUMMARY = $(XCODEBUILD_LOG) | grep -A 10 -e "Build Succeeded" -e "BUILD FAILED" -e "❌"
endif

# Xcode writes a new timestamp and new random names into every Assets.car it compiles, so nightly builds pass ASSETS_CAR
# to keep shipping the same file until the assets change.
define reuse_assets
$(if $(ASSETS_CAR),if [ -f $(ASSETS_CAR) ]; then cp $(ASSETS_CAR) $(1)/Assets.car; else cp $(1)/Assets.car $(ASSETS_CAR); fi)
endef

XCODE_TARGETS := build_ios build_ios_ipa build_ios_jailbreak build_macos run_ios release_ios archive_ios upload_ios export_ios archive_sideload archive_jailbreak ipa tipa deb dist archive_ios_ipa archive_nightly

ifeq (,$(XCODE_BUILD_LOCKED)$(findstring n,$(firstword -$(MAKEFLAGS))))
XCODE_GOALS := $(filter $(XCODE_TARGETS),$(or $(MAKECMDGOALS),$(.DEFAULT_GOAL)))
$(XCODE_TARGETS): xcode_build
.PHONY: xcode_build
xcode_build:
	mkdir -p build
	lockf -k build/.xcodebuild.lock $(MAKE) XCODE_BUILD_LOCKED=1 $(XCODE_GOALS)
else
.NOTPARALLEL:

# Xcode leaves frameworks that packages no longer embed in the app without signing them again, and iOS rejects the app.
build_ios build_ios_ipa build_ios_jailbreak: remove_embedded_frameworks

.PHONY: remove_embedded_frameworks
remove_embedded_frameworks:
	rm -rf $(DEBUG_PRODUCTS)/Swipterm.app/Frameworks

ifdef SWIPTERMKIT
remove_embedded_frameworks: local_kit_iphoneos local_workspace
build_macos: local_kit_macosx local_workspace

.PHONY: local_kit_iphoneos local_kit_macosx
local_kit_iphoneos local_kit_macosx: local_kit_%:
	$(MAKE) -C $(SWIPTERMKIT) SDK=$*

.PHONY: local_workspace
local_workspace:
	mkdir -p $(LOCAL_WORKSPACE)/xcshareddata/swiftpm
	ln -sfn $(abspath $(SWIPTERMKIT)) build/SwiptermKit
	printf '%s\n' '<Workspace version="1.0"><FileRef location="group:../Swipterm.xcodeproj"/><FileRef location="group:SwiptermKit"/></Workspace>' > $(LOCAL_WORKSPACE)/contents.xcworkspacedata
	cp Swipterm.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved $(LOCAL_WORKSPACE)/xcshareddata/swiftpm/
endif

build_ios:
	xcodebuild build -allowProvisioningUpdates -skipMacroValidation $(XCODEBUILD_CACHE_FLAGS) $(DEBUG_SETTINGS) $(XCODEBUILD_FLAGS) -scheme Swipterm -configuration Debug -destination 'generic/platform=iOS' $(XCODEBUILD_SUMMARY)

build_ios_ipa:
	xcodebuild build -skipMacroValidation $(XCODEBUILD_CACHE_FLAGS) $(DEBUG_SETTINGS) $(XCODEBUILD_FLAGS) -scheme Swipterm-Sideload -configuration Debug -destination 'generic/platform=iOS' \
		CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO $(XCODEBUILD_LOG)
	go run ./internal/cmd/ci package_debug ipa $(DEBUG_PRODUCTS)

build_ios_jailbreak:
	xcodebuild build -skipMacroValidation $(XCODEBUILD_CACHE_FLAGS) $(DEBUG_SETTINGS) $(XCODEBUILD_FLAGS) -scheme Swipterm-Sideload -configuration Debug -destination 'generic/platform=iOS' \
		CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO SWIPTERM_JAILBREAK_CONDITION=JAILBREAK $(XCODEBUILD_LOG)
	go run ./internal/cmd/ci package_debug deb $(DEBUG_PRODUCTS)

build_macos:
	xcodebuild build -skipMacroValidation $(XCODEBUILD_CACHE_FLAGS) $(DEBUG_SETTINGS) $(XCODEBUILD_FLAGS) -scheme Swipterm-macOS -configuration Debug -destination 'generic/platform=macOS' $(XCODEBUILD_LOG)
	rm -rf build/macos/SwiptermHost.app build/macos/swipterm-cli
	mkdir -p build/macos
	products=$(MACOS_PRODUCTS) && \
		ditto "$$products/SwiptermHost.app" build/macos/SwiptermHost.app && \
		ditto "$$products/swipterm-cli" build/macos/swipterm-cli

run_ios: swipterm
	go run ./internal/cmd/device check "$(or $(DEVICE),$(error DEVICE is required: name or UDID of a paired device, or user@host of a jailbroken device. SWIPTERMKIT=<path> builds with a local SwiptermKit))"
	$(MAKE) $(if $(findstring @,$(DEVICE)),build_ios_jailbreak,build_ios)
	go run ./internal/cmd/device run "$(DEVICE)" $(if $(findstring @,$(DEVICE)),build/Debug,$(DEBUG_PRODUCTS))

release_ios: archive_ios upload_ios

archive_ios:
	rm -rf build/Swipterm-iOS.xcarchive
	xcodebuild archive -skipMacroValidation $(XCODEBUILD_CACHE_FLAGS) $(XCODEBUILD_FLAGS) -scheme Swipterm -configuration Release -destination 'generic/platform=iOS' -archivePath build/Swipterm-iOS.xcarchive $(XCODEBUILD_LOG)

upload_ios:
	xcodebuild -exportArchive -archivePath build/Swipterm-iOS.xcarchive -exportOptionsPlist Swipterm/Upload.plist

export_ios:
	rm -rf build/Swipterm-iOS
	xcodebuild -exportArchive -archivePath build/Swipterm-iOS.xcarchive -exportOptionsPlist Swipterm/Export.plist -exportPath build/Swipterm-iOS

archive_sideload:
	rm -rf build/Swipterm-Sideload.xcarchive
	xcodebuild archive -skipMacroValidation $(XCODEBUILD_CACHE_FLAGS) $(XCODEBUILD_FLAGS) -scheme Swipterm-Sideload -configuration Release -destination 'generic/platform=iOS' -archivePath build/Swipterm-Sideload.xcarchive \
		CODE_SIGNING_ALLOWED=NO COPY_PHASE_STRIP=NO SWIPTERM_BUILD_CONDITION=SIDELOAD $(XCODEBUILD_LOG)
	$(call reuse_assets,build/Swipterm-Sideload.xcarchive/Products/Applications/Swipterm.app)

archive_jailbreak:
	rm -rf build/Swipterm-Jailbreak.xcarchive
	xcodebuild archive -skipMacroValidation $(XCODEBUILD_CACHE_FLAGS) $(XCODEBUILD_FLAGS) -scheme Swipterm-Sideload -configuration Release -destination 'generic/platform=iOS' -archivePath build/Swipterm-Jailbreak.xcarchive \
		CODE_SIGNING_ALLOWED=NO SWIPTERM_BUILD_CONDITION=SIDELOAD SWIPTERM_JAILBREAK_CONDITION=JAILBREAK $(XCODEBUILD_LOG)
	$(call reuse_assets,build/Swipterm-Jailbreak.xcarchive/Products/Applications/Swipterm.app)

ipa tipa: archive_sideload
deb: archive_jailbreak
ipa tipa deb:
	go run ./internal/cmd/ci package $@

dist archive_ios_ipa: ipa tipa deb

archive_nightly: XCODEBUILD_FLAGS += MARKETING_VERSION=$(VERSION) CURRENT_PROJECT_VERSION=$(BUILD_NUMBER)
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
	go run ./internal/cmd/ci build_nightly

nightly: build_nightly
nightly upload:
	go run ./internal/cmd/ci upload_nightly

swipterm:
	mkdir -p build
	go build -o build/swipterm ./cmd/swipterm

build/swipterm: swipterm

fmt:
	swiftformat Swipterm SwiptermHost USBHelper CommandLineTool
	go fmt ./...

.PHONY: $(XCODE_TARGETS) swipterm nightly build_nightly upload fmt

#!/bin/sh
# Builds libdarwin_runner.dylib from SwiptermKit with runner.patch applied, next to this script.
set -eu

# The release of SwiptermKit that the project resolves. Change it together with the package version.
version=0.2.2026122801

here=$(cd "$(dirname "$0")" && pwd)
source="$here/../../build/SwiptermKit-$version"

resolved="$here/../../Swipterm.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
grep -qF "\"$version\"" "$resolved" || { echo "error: the project no longer resolves SwiptermKit $version. Update build.sh." >&2; exit 1; }

rm -rf "$source"
git clone --quiet --depth 1 --branch "$version" https://github.com/swipt-automation/SwiptermKit "$source"
git -C "$source" apply "$here/runner.patch"
make -s -C "$source/Darwin" SDK=iphoneos -j8 workers
cp "$source/build/iphoneos/libdarwin_runner.dylib" "$here/libdarwin_runner.dylib"
echo "Built $here/libdarwin_runner.dylib"

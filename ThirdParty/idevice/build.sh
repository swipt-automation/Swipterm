#!/bin/sh
# Builds libidevice_ffi.a and idevice.h next to this script from jkcoxson/idevice. Needs Rust (https://rustup.rs).
set -eu

version=v0.1.68
minimum_ios=15.0

here=$(cd "$(dirname "$0")" && pwd)
source="$here/../../build/idevice-$version"

command -v cargo >/dev/null || { echo "error: cargo not found. Install Rust from https://rustup.rs" >&2; exit 1; }
rustup target add aarch64-apple-ios
[ -d "$source" ] || git clone --quiet --depth 1 --branch "$version" https://github.com/jkcoxson/idevice "$source"

export IPHONEOS_DEPLOYMENT_TARGET="$minimum_ios"
export BINDGEN_EXTRA_CLANG_ARGS="--sysroot=$(xcrun --sdk iphoneos --show-sdk-path)"
cargo build --quiet --release --manifest-path "$source/ffi/Cargo.toml" --target aarch64-apple-ios --features obfuscate

cp "$source/ffi/idevice.h" "$here/idevice.h"
cp "$source/target/aarch64-apple-ios/release/libidevice_ffi.a" "$here/libidevice_ffi.a"
echo "Built $here/libidevice_ffi.a"

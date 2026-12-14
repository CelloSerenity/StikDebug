#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
output="$root/build/Loopback"
source_dir="$root/LoopbackFramework"
target=aarch64-apple-ios
export CARGO_TARGET_DIR="$output/target"
export IPHONEOS_DEPLOYMENT_TARGET=17.4

cargo build --manifest-path "$source_dir/Cargo.toml" --locked --release --target "$target"
cp "$CARGO_TARGET_DIR/$target/release/libstik_loopback.a" "$output/"
cp "$source_dir/Headers/StikLoopbackCore.h" "$output/"
sed '/header "StikLoopbackCore.h"/a\
    link "stik_loopback"
' "$source_dir/Headers/module.modulemap" > "$output/module.modulemap"

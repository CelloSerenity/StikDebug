#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
root="$PWD"
export CARGO_TARGET_DIR="$root/target"

cargo_targets=(
    aarch64-apple-ios
    aarch64-apple-ios-sim
    x86_64-apple-ios
    aarch64-apple-darwin
    x86_64-apple-darwin
)

for target in "${cargo_targets[@]}"; do
    cargo build --locked --release --target "$target"
done

mkdir -p Artifacts target/universal
lipo -create target/{aarch64-apple-ios-sim,x86_64-apple-ios}/release/libstik_loopback.a \
    -output target/universal/libstik_loopback-simulator.a
lipo -create target/{aarch64-apple-darwin,x86_64-apple-darwin}/release/libstik_loopback.a \
    -output target/universal/libstik_loopback-macos.a

output="$root/Artifacts/StikLoopbackCore.xcframework"
if [[ -e "$output" ]]; then
    echo "Move or remove $output before rebuilding."
    exit 1
fi

xcodebuild -create-xcframework \
    -library target/aarch64-apple-ios/release/libstik_loopback.a -headers Headers \
    -library target/universal/libstik_loopback-simulator.a -headers Headers \
    -library target/universal/libstik_loopback-macos.a -headers Headers \
    -output "$output"

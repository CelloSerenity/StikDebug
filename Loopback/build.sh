#!/bin/bash
set -euo pipefail

root="$PWD"
output="$root/build/Loopback"
source_dir="$output/veepin"
mkdir -p "$output"
git init -q "$source_dir"
git -C "$source_dir" fetch --depth=1 https://github.com/xen0bit/veepin.git 9a7c1624b3e0e753f0247827c7f60f9bac311be9
git -C "$source_dir" checkout -q --detach FETCH_HEAD
git -C "$source_dir" apply --unidiff-zero "$root/Loopback/server.patch"

export GOOS=ios GOARCH=arm64 CGO_ENABLED=1
export CC="$(xcrun --sdk iphoneos --find clang) -isysroot $(xcrun --sdk iphoneos --show-sdk-path) -arch arm64 -miphoneos-version-min=17.4"
go -C "$source_dir" build -trimpath -buildmode=c-archive -o "$output/libLoopback.a" "$root/Loopback/main.go"
cat > "$output/module.modulemap" <<'MODULE'
module StikLoopback [system] {
    header "libLoopback.h"
    link "Loopback"
    link framework "Security"
    link framework "CoreFoundation"
    link framework "SystemConfiguration"
    export *
}
MODULE
cp "$source_dir/LICENSE" "$root/StikDebug/Veepin-LICENSE.txt"

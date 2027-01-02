#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Artur Strazewicz

# Four native helper slices, the x86-64 guest runner and its licenses.
set -euo pipefail

app=$1
bin="$app/Contents/MacOS"
resources="$app/Contents/Resources"
frameworks="$app/Contents/Frameworks"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$bin" "$resources" "$frameworks" "$work/AppIcon.iconset"

version=$(tr -d '[:space:]' < VERSION)
sed "s/@VERSION@/$version/g" packaging/macos/Info.plist > "$app/Contents/Info.plist"
cp -R packaging/macos/*.lproj "$resources/"
cp LICENSE "$resources/"
cp -R "$7" "$resources/licenses"
cp "$8" "$frameworks/libMoltenVK.dylib"
cp "$9" "$resources/licenses/MoltenVK.txt"
lipo "$frameworks/libMoltenVK.dylib" -verify_arch x86_64 arm64
plutil -lint -s "$app/Contents/Info.plist" "$resources"/*.lproj/Localizable.strings

for size in 16 32 128 256 512; do
    for scale in 1 2; do
        suffix=""
        if [[ $scale == 2 ]]; then suffix="@2x"; fi
        size_px=$((size * scale))
        sips -z "$size_px" "$size_px" assets/branding/ps5pcem-icon-source.png \
            --out "$work/AppIcon.iconset/icon_${size}x${size}${suffix}.png" >/dev/null
    done
done
iconutil -c icns "$work/AppIcon.iconset" -o "$resources/PS5PCEM.icns"

lipo -create "$2" "$4" -output "$bin/pkgextractor"
lipo -create "$3" "$5" -output "$bin/zar-info"
cp "$6" "$bin/game-run"
chmod 755 "$bin/game-run"
lipo "$bin/game-run" -verify_arch x86_64
sdk=$(xcrun --sdk macosx --show-sdk-path)
for arch in x86_64 arm64; do
    xcrun swiftc -sdk "$sdk" -target "$arch-apple-macosx13.0" -O -whole-module-optimization \
        -module-name PS5PCEM src/macos/{App,Library,Launcher,Video,TouchBar,Views}.swift -o "$work/$arch"
done
lipo -create "$work/x86_64" "$work/arm64" -output "$bin/PS5PCEM"
for name in pkgextractor zar-info PS5PCEM; do
    lipo "$bin/$name" -verify_arch x86_64 arm64
done
# The pinned distribution already carries ad hoc signatures for both slices.
codesign --verify --strict --all-architectures "$frameworks/libMoltenVK.dylib"
codesign --force --sign - "$bin/pkgextractor"
codesign --force --sign - "$bin/zar-info"
codesign --force --sign - "$bin/game-run"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"

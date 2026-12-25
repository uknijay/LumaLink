#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
app="$stage/LumaLink.app"
mkdir -p dist
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build/LumaLink.iconset
for arch in arm64 x86_64; do
    swift build -c release --triple "$arch-apple-macosx13.0" -j 4
    bin=$(swift build --show-bin-path -c release --triple "$arch-apple-macosx13.0")
    cp "$bin/LumaLink" ".build/LumaLink-$arch"
done
lipo -create .build/LumaLink-arm64 .build/LumaLink-x86_64 -output "$app/Contents/MacOS/LumaLink"
cp Resources/Info.plist "$app/Contents/"
swift scripts/icon.swift .build/LumaLink.iconset
iconutil -c icns .build/LumaLink.iconset -o "$app/Contents/Resources/LumaLink.icns"

codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$app"
codesign --verify --strict --verbose "$app"
lipo "$app/Contents/MacOS/LumaLink" -verify_arch arm64 x86_64
ditto -c -k --norsrc --keepParent "$app" "$stage/LumaLink-universal.zip"
ditto "$app" dist/LumaLink.app
cp "$stage/LumaLink-universal.zip" dist/
unzip -tq dist/LumaLink-universal.zip

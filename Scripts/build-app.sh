#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
mkdir -p dist
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
app="$stage/BoltTransfer.app"
icons=.build/BoltTransfer.iconset
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$icons"
cp .build/release/BoltTransfer "$app/Contents/MacOS/BoltTransfer"
cp Resources/Info.plist "$app/Contents/"
if [[ -n "${RELEASE_VERSION:-}" ]]; then
    plutil -replace CFBundleShortVersionString -string "$RELEASE_VERSION" "$app/Contents/Info.plist"
    plutil -replace CFBundleVersion -string "$RELEASE_VERSION" "$app/Contents/Info.plist"
fi
swift Scripts/Icon.swift "$icons"
iconutil -c icns "$icons" -o "$app/Contents/Resources/BoltTransfer.icns"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" dist/BoltTransfer.zip
ditto --norsrc "$app" dist/BoltTransfer.app
codesign --verify dist/BoltTransfer.app
echo "Built $PWD/dist/BoltTransfer.app"

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
app="$stage/BoltTransfer.app"
icons="$stage/BoltTransfer.iconset"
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

# ditto merges existing directories. Prepare both outputs on the destination
# volume so the verified copy can replace the old bundle in a single rename.
[[ ! -L dist ]] || { echo "Refusing to build into a symlinked dist" >&2; exit 1; }
mkdir -p dist
(
    cd ./dist
    pending=$(mktemp -d .BoltTransfer.XXXXXXXX)
    trap 'rm -rf -- "$pending"' EXIT
    ditto -c -k --keepParent "$app" "$pending/BoltTransfer.zip"
    ditto --norsrc "$app" "$pending/BoltTransfer.app"
    codesign --verify --strict "$pending/BoltTransfer.app"
    swift ../Scripts/InstallBuild.swift "$pending" || {
        # The staging directory may hold the previous app if rollback failed.
        if [[ $? == 2 ]]; then trap - EXIT; fi
        exit 1
    }
)
echo "Built $PWD/dist/BoltTransfer.app"

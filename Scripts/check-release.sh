#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
RELEASE_VERSION=$(Scripts/release-version.sh "$@")
export RELEASE_VERSION
test -n "$RELEASE_VERSION"
swift test
Scripts/build-app.sh
checkdir=$(mktemp -d)
trap 'rm -rf -- "$checkdir"' EXIT
ditto -x -k dist/BoltTransfer.zip "$checkdir"
app="$checkdir/BoltTransfer.app"
codesign --verify --strict "$app"
test "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$RELEASE_VERSION"
lipo -verify_arch arm64 "$app/Contents/MacOS/BoltTransfer"
(
    cd dist
    shasum -a 256 BoltTransfer.zip > BoltTransfer.zip.sha256
    shasum -a 256 -c BoltTransfer.zip.sha256
)
echo "Verified BoltTransfer v$RELEASE_VERSION"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "tag=v$RELEASE_VERSION" >> "$GITHUB_OUTPUT"
fi

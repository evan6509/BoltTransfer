#!/bin/bash
# Exercise detached merge retries with real Git tags and no remote.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/Scripts" "$work/Resources"
cp Scripts/{check-release,release-version}.sh "$work/Scripts/"
ruby -ryaml -e '
  steps = YAML.safe_load(File.read(ARGV[0])).dig("jobs", "build", "steps")
  puts steps.find { |s| s["id"] == "package" }.fetch("run")
' .github/workflows/release.yml > "$work/package.sh"
cd "$work"
plutil -create xml1 Resources/Info.plist
plutil -insert CFBundleShortVersionString -string 0.1.0 Resources/Info.plist
# Keep even a caller's explicit Git directory or index out of this fixture.
unset $(git rev-parse --local-env-vars)
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_DATE=2020-01-01T00:00:00Z GIT_COMMITTER_DATE=2020-01-01T00:00:00Z
git init -q --template= -b line
git config user.name Fixture
git config user.email fixture@example.invalid

expect_version() {
    local expected=$1 actual
    shift
    actual=$(Scripts/release-version.sh "$@")
    if [[ "$actual" != "$expected" ]]; then
        echo "Expected $expected, got $actual at $(git log -1 --oneline)" >&2
        exit 1
    fi
}

expect_superseded() {
    local tag=$1
    shift
    if "$@" > output 2> error || [[ -s output ]] || ! grep -Fq "descendant tagged $tag" error; then
        echo "Expected $* to refuse a new version because of $tag" >&2
        cat output error >&2
        exit 1
    fi
}

git commit -q --allow-empty -m initial
git tag v0.1.0
git commit -q --allow-empty -m A
expect_version 0.1.1 --release  # A failed before tagging.
git commit -q --allow-empty -m B
expect_version 0.1.1 --release
git tag -a v0.1.1 -m B
git checkout -q --detach line~1
expect_superseded v0.1.1 Scripts/release-version.sh --release
expect_superseded v0.1.1 bash package.sh
expect_version 0.1.2  # PR CI and local checks may still package A.

git checkout -q line
git commit -q --allow-empty -m C
git commit -q --allow-empty -m D
git tag v0.1.2-rc.1
git tag v0.1.02
git branch v9.0.0
git checkout -q --detach line~1
expect_version 0.1.2 --release
git tag v0.1.2 line
expect_superseded v0.1.2 Scripts/release-version.sh --release

# A higher version on a divergent branch counts for numbering only.
git checkout -q --detach v0.1.0
git commit -q --allow-empty -m divergent
expect_version 0.1.3 --release
git tag v2.0.0
git checkout -q --detach line~1
expect_superseded v0.1.2 Scripts/release-version.sh --release
git checkout -q --detach v0.1.1
expect_version 0.1.1 --release
git checkout -q --detach line
expect_version 0.1.2 --release
git commit -q --allow-empty -m E
expect_version 2.0.1 --release
echo "Passed release ordering and tagged retries"

#!/bin/bash
# Exercise the actual publish step, including its exit status, without GitHub.
set -euo pipefail
cd "$(dirname "$0")/.."
repo=$PWD
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/release-files"
ruby -ryaml -e '
  steps = YAML.safe_load(File.read(ARGV[0])).dig("jobs", "publish", "steps")
  publish = steps.find { |s| s.dig("env", "TAG") }
  setup = steps.take_while { |s| s != publish }
  checkout = setup.find { |s| s["uses"].to_s.match?(%r{\Aactions/checkout@[0-9a-f]{40}\z}) }
  download = setup.find { |s| s["uses"].to_s.start_with?("actions/download-artifact@") }
  abort "Expected pinned, full publish history without persisted credentials" unless
    checkout && checkout.fetch("with").values_at("ref", "path", "fetch-depth", "persist-credentials") ==
      ["refs/heads/main", "release-history", 0, false]
  abort "Expected isolated release artifacts" unless
    download && download.dig("with", "path") == "release-files" && publish["working-directory"] == "release-files"
  puts publish.fetch("run")
' .github/workflows/release.yml > "$work/release-files/publish.sh"
cd "$work/release-files"
unset $(git rev-parse --local-env-vars)
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_DATE=2020-01-01T00:00:00Z GIT_COMMITTER_DATE=2020-01-01T00:00:00Z
history="$work/release-history"
git init -q --template= -b main "$history"
git -C "$history" config user.name Fixture
git -C "$history" config user.email fixture@example.invalid
git -C "$history" commit -q --allow-empty -m initial
export GH_REPO=fixture/BoltTransfer TAG=v1.2.3
MERGED_SHA=$(git -C "$history" rev-parse HEAD)
export MERGED_SHA
other=2222222222222222222222222222222222222222
export ANNOTATION_SHA=3333333333333333333333333333333333333333

cat > gh <<'MOCK'
#!/bin/bash
set -eu
case "$*" in
    "api repos/$GH_REPO/git/matching-refs/tags/$TAG") cat refs.json ;;
    "api repos/$GH_REPO/git/tags/$ANNOTATION_SHA") cat tag.json ;;
    "api --paginate repos/$GH_REPO/releases?per_page=100") cat releases.json ;;
    "release download $TAG --dir "*" -p BoltTransfer.zip -p BoltTransfer.zip.sha256")
        cp published/* "$5/" ;;
    "release create $TAG --draft --target $MERGED_SHA "*|\
    "release upload $TAG BoltTransfer.zip BoltTransfer.zip.sha256 --clobber"|\
    "release edit $TAG --draft=false")
        echo "$2" >> writes ;;
    *) echo "Unexpected gh $*" >> writes; exit 1 ;;
esac
MOCK
chmod +x gh
export PATH="$PWD:$PATH"
[[ "$(command -v gh)" == "$PWD/gh" ]]
if ! command -v sha256sum >/dev/null; then
    printf '#!/bin/bash\nexec shasum -a 256 "$@"\n' > sha256sum
    chmod +x sha256sum
fi

check() {
    local name=$1 expected=$2 status=0
    : > writes
    bash publish.sh > output 2>&1 || status=$?
    if [[ $(<writes) != "${3:-}" ]]; then
        echo "Unexpected writes for $name" >&2
    elif [[ "$expected" == ok ]]; then
        if (( status == 0 )); then echo "Passed $name"; return; fi
    elif (( status != 0 )) && grep -Fq "$expected" output; then
        echo "Passed $name"
        return
    fi
    echo "Failed $name (exit $status)" >&2
    cat output writes >&2
    exit 1
}

tag_ref() {
    printf '[{"ref":"refs/tags/%s","object":{"type":"%s","sha":"%s"}}]\n' \
        "${3:-$TAG}" "$1" "$2" > refs.json
}

# A locally rebuilt ZIP need not match the bytes already published.
printf 'new build' > BoltTransfer.zip
shasum -a 256 BoltTransfer.zip > BoltTransfer.zip.sha256
mkdir published
printf 'previous build' > published/BoltTransfer.zip
(cd published && shasum -a 256 BoltTransfer.zip > BoltTransfer.zip.sha256)
cat > releases.json <<EOF
[{"tag_name":"${TAG}0","draft":false}]
[{"tag_name":"$TAG","draft":false,"target_commitish":"main"}]
EOF
tag_ref commit "$MERGED_SHA"
check 'published lightweight tag' ok
tag_ref tag "$ANNOTATION_SHA"
printf '{"object":{"type":"commit","sha":"%s"}}\n' "$MERGED_SHA" > tag.json
check 'published annotated tag' ok
printf '{"object":{"type":"commit","sha":"%s"}}\n' "$other" > tag.json
check 'annotated tag on another commit' "points to commit $other"
printf '[{"tag_name":"%s","draft":false,"target_commitish":"%s"}]\n' "$TAG" "$MERGED_SHA" > releases.json
tag_ref commit "$other"
check 'version occupied by another merge' "points to commit $other"
echo '[]' > refs.json
check 'published release without tag' 'Git tag is missing'

tag_ref commit "$MERGED_SHA"
mv published/BoltTransfer.zip.sha256 checksum
check 'missing checksum' 'BoltTransfer.zip.sha256 is missing'
mv checksum published/BoltTransfer.zip.sha256
rm published/BoltTransfer.zip
check 'missing ZIP' 'BoltTransfer.zip is missing'
: > published/BoltTransfer.zip
check 'empty ZIP' 'BoltTransfer.zip is missing or empty'
printf 'changed' > published/BoltTransfer.zip
check 'corrupt published pair' 'invalid published checksum'

printf '[{"tag_name":"%s","draft":true,"target_commitish":"%s"}]\n' "$TAG" "$MERGED_SHA" > releases.json
tag_ref commit "$other"
check 'draft with conflicting tag' "points to commit $other"
tag_ref commit "$other" "${TAG}0"
check 'matching draft without a tag' ok $'upload\nedit'
printf '[{"tag_name":"%s","draft":true,"target_commitish":"%s"}]\n' "$TAG" "$other" > releases.json
tag_ref commit "$MERGED_SHA"
check 'unrelated draft' 'draft targeting'
echo '[]' > releases.json
tag_ref commit "$other" "${TAG}0"
check 'new release despite a matching prefix' ok $'create\nupload\nedit'
tag_ref commit "$other"
check 'occupied tag without a release' "points to commit $other"
rm refs.json
check 'failed tag lookup' 'refs.json'
tag_ref commit "$MERGED_SHA"
rm releases.json
check 'failed release lookup' 'releases.json'

source "$repo/Tests/release-publish-retry-cases.sh"

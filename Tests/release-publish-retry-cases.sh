# Sourced by test-release-publish.sh in its disposable publish workspace.
: "${history:?Run Tests/test-release-publish.sh}"
git -C "$history" tag v0.1.0
mkdir "$history/Resources"
plist="$history/Resources/Info.plist"
plutil -create xml1 "$plist"
plutil -insert CFBundleShortVersionString -string 1.0.0 "$plist"
git -C "$history" add Resources/Info.plist
git -C "$history" commit -qm 'A raises the floor'
MERGED_SHA=$(git -C "$history" rev-parse HEAD)
TAG=v$(cd "$history" && "$repo/Scripts/release-version.sh" --release)
[[ "$TAG" == v1.0.0 ]]
echo '[]' > refs.json
rm -f releases.json
check 'A fails before tagging' 'releases.json'

# Only the publish job reruns. Keep A's original TAG, MERGED_SHA and ZIP
# while main advances and B can release a lower version.
plutil -replace CFBundleShortVersionString -string 0.1.0 "$plist"
git -C "$history" commit -qam 'B restores the floor'
next=v$(cd "$history" && "$repo/Scripts/release-version.sh" --release)
[[ "$next" == v0.1.1 ]]
git -C "$history" tag v0.1.1-rc.1
git -C "$history" tag v0.1.01
git -C "$history" branch v9.0.0
git -C "$history" checkout -q --detach v0.1.0
git -C "$history" commit -q --allow-empty -m divergent
git -C "$history" tag v2.0.0
git -C "$history" checkout -q main
echo '[]' > releases.json
check 'unrelated tags, branches and prereleases' ok $'create\nupload\nedit'

git -C "$history" tag -a "$next" -m B
git -C "$history" commit -q --allow-empty -m 'main advances past B'
echo '[{"tag_name":"v0.1.1","draft":false}]' > releases.json
check 'publish-only retry of A' "descendant tagged $next"
printf '[{"tag_name":"%s","draft":true,"target_commitish":"%s"}]\n' "$TAG" "$MERGED_SHA" > releases.json
check 'untagged draft for superseded A' "descendant tagged $next"

git -C "$history" tag -d "$next" >/dev/null
git -C "$history" tag "$next" HEAD^
check 'lightweight descendant tag' "descendant tagged $next"
git -C "$history" tag -a "$TAG" -m A "$MERGED_SHA"
tag_ref tag "$ANNOTATION_SHA"
printf '{"object":{"type":"commit","sha":"%s"}}\n' "$MERGED_SHA" > tag.json
check 'exact tagged draft despite descendant' ok $'upload\nedit'

echo '[]' > refs.json
echo '[]' > releases.json
git -C "$history" rev-parse HEAD > "$history/.git/shallow"
check 'shallow history' 'complete history'
rm "$history/.git/shallow"
MERGED_SHA=$other
check 'missing merge commit' 'could not inspect'
mv "$history" "$work/unavailable"
check 'missing history' 'complete history'

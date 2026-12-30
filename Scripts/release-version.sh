#!/bin/bash
# Only stable vX.Y.Z tags count. Use the plist as the minimum for a new series.
set -euo pipefail
floor=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
pattern='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
[[ "v$floor" =~ $pattern ]] || { echo "Invalid version in Info.plist" >&2; exit 1; }

while read -r tag; do
    if [[ "$tag" =~ $pattern ]]; then
        echo "${tag#v}"
        exit 0
    fi
done < <(git tag --points-at HEAD --sort=-version:refname)

# --contains includes HEAD itself. Exact tagged retries already returned above.
if [[ "${1:-}" == --release ]]; then
    containing_tags=$(git tag --contains HEAD)
    while read -r tag; do
        if [[ "$tag" =~ $pattern ]]; then
            echo "A descendant tagged $tag supersedes this merge. Refusing to assign a new version." >&2
            exit 1
        fi
    done <<< "$containing_tags"
fi

while read -r tag; do
    if [[ "$tag" =~ $pattern ]]; then
        IFS=. read -r major minor patch <<< "${tag#v}"
        IFS=. read -r minmajor minminor minpatch <<< "$floor"
        if (( major > minmajor || (major == minmajor && minor > minminor) ||
            (major == minmajor && minor == minminor && patch >= minpatch) )); then
            echo "$major.$minor.$((patch + 1))"
            exit 0
        fi
        break
    fi
done < <(git tag --sort=-version:refname)
echo "$floor"

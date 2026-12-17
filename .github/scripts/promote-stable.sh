#!/usr/bin/env bash
# Writes the production release file for one build: its sha- tag and the multi-platform index digest
# of each of the seven images, resolved from the registry the way images.yml's promote job does.
# Used by .github/workflows/promote-stable.yml (docs/versions.md, "Release channels").
# Usage: promote-stable.sh <sha-<12 hex>> <registry> <release.yaml>
# Prints a Markdown table (image, previous digest, new digest) for the pull request.
set -euo pipefail
build=$1 registry=${2%/} out=$3
images="ochocast-frontend ochocast-backend sfu-controlplane sfu live-recorder ffmpeg-worker transcript"

[[ $build =~ ^sha-[0-9a-f]{12}$ ]] || { echo "build must be a sha-<12 hex> tag of images.yml, not '$build'" >&2; exit 1; }

previous() { # digest of an image in the current release file, or "-"
  [ -f "$out" ] && sed -n "s/^    $1: \(sha256:[0-9a-f]*\)$/\1/p" "$out" | grep . || echo -
}

tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
{
  echo "# The build production runs. Written by .github/workflows/promote-stable.yml: do not edit by hand."
  echo "# Release a build: dispatch that workflow, then review and merge its pull request (docs/versions.md,"
  echo "# \"Release channels\"). Roll back: revert that pull request."
  echo "image:"
  echo "  tag: $build"
  echo "  digests:"
} > "$tmp"
table="| Image | Previous | New |"$'\n'"|---|---|---|"
for i in $images; do
  digest=$(docker buildx imagetools inspect "$registry/$i:$build" --format '{{json .Manifest}}' | jq -er .digest) \
    || { echo "$registry/$i:$build: not found (was the build published by images.yml on main?)" >&2; exit 1; }
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "$i: unexpected digest '$digest'" >&2; exit 1; }
  echo "    $i: $digest" >> "$tmp"
  table+=$'\n'"| $i | \`$(previous "$i")\` | \`$digest\` |"
done
mv "$tmp" "$out"; trap - EXIT
echo "$table"

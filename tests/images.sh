#!/usr/bin/env bash
# Checks that anyone can pull the chart's seven default images, without credentials, for amd64 and
# arm64: the packages must be public and published under the chart's default tag (appVersion, contract-<N>).
# Usage: tests/images.sh [registry] [tag]   (needs curl, jq)
#        Defaults: image.registry in values.yaml, and appVersion. IMAGES="a b" checks other names.
set -uo pipefail
cd "$(dirname "$0")/../charts/ochocast"
registry=${1:-$(sed -n 's/^  registry: \(.*\)$/\1/p' values.yaml | head -1)}
tag=${2:-$(sed -n 's/^appVersion: "\(.*\)"$/\1/p' Chart.yaml)}
images=${IMAGES:-ochocast-frontend ochocast-backend sfu-controlplane sfu live-recorder ffmpeg-worker transcript}
host=${registry%%/*} repo=${registry#*/}
fails=0
ok()  { echo "  ok    $1"; }
bad() { echo "  FAIL  $1"; fails=$((fails + 1)); }

echo "[anonymous pulls of $registry/<image>:$tag]"
for name in $images; do
  token=$(curl -s "https://$host/token?scope=repository:$repo/$name:pull" | jq -r '.token // empty')
  if [ -z "$token" ]; then
    bad "$name: anonymous pull refused (private package, or none by that name)"
    continue
  fi
  manifest=$(curl -s -w '\n%{http_code}' -H "Authorization: Bearer $token" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://$host/v2/$repo/$name/manifests/$tag")
  code=$(tail -1 <<<"$manifest")
  if [ "$code" != 200 ]; then
    bad "$name: no image for $tag (HTTP $code)"
    continue
  fi
  platforms=$(sed '$d' <<<"$manifest" | jq -r '[.manifests[]?.platform | select(. != null) | "\(.os)/\(.architecture)"] | join(" ")')
  if grep -qw 'linux/amd64' <<<"$platforms" && grep -qw 'linux/arm64' <<<"$platforms"; then
    ok "$name: public, amd64 and arm64"
  else
    bad "$name: published without amd64 and arm64 (${platforms:-single-platform manifest})"
  fi
done

echo
[ "$fails" -eq 0 ] && echo "all images pullable" || { echo "$fails image(s) not pullable: see docs/operations.md, \"Images\""; exit 1; }

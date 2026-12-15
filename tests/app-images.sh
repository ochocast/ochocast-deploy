#!/usr/bin/env bash
# Makes ochocast-<name>:local, the images tests/k3d.sh and tests/media.sh use with LOCAL_IMAGES=1, for
# one commit of the application: the image .github/workflows/images.yml published for that commit
# (tag sha-<12 characters>, scanned and signed) when there is one, else built from the checkout. A pull
# takes seconds where a build takes minutes; the builds run at once.
# Usage: APP_SRC=<application checkout> tests/app-images.sh <name>...
#   names, as published: ochocast-frontend ochocast-backend live-recorder sfu-controlplane sfu
#   ffmpeg-worker transcript
#   REGISTRY   where images.yml publishes (default ghcr.io/ochocast/ochocast-deploy). The packages
#              are private for now: log in first (docker login ghcr.io), or every image is built.
#   TAG        the tag to take (default sha-<12 characters of APP_SRC's HEAD>)
#   PUBLISHED  only: fail instead of building (images.yml tests exactly what it publishes);
#              never: always build. Default: published when there, else built.
# A published tag is a multi-platform index with attestations. Pulled by that tag, Docker's
# containerd image store keeps the index with one platform present and "k3d image import" leaves
# nothing on the node: this pulls the platform's own manifest by digest (tests/lib.sh's
# import_images checks the node got it).
set -uo pipefail

registry=${REGISTRY:-ghcr.io/ochocast/ochocast-deploy} mode=${PUBLISHED:-auto} src=${APP_SRC:-}
case $mode in auto|only|never) ;; *) echo "PUBLISHED must be only or never" >&2; exit 2 ;; esac
[ $# -gt 0 ] || { echo "usage: APP_SRC=<checkout> $0 <name>..." >&2; exit 2; }
if [ "$mode" != only ] && [ ! -d "$src" ]; then echo "APP_SRC must be the application's checkout" >&2; exit 2; fi
tag=${TAG:-}
if [ -z "$tag" ]; then head=$(git -C "$src" rev-parse HEAD) || exit 2; tag=sha-${head:0:12}; fi
arch=$(docker version -f '{{.Server.Arch}}') || exit 1

# pull <name>: the published image, tagged ochocast-<name>:local. One pull at a time, as images.yml
# did: after parallel pulls, k3d once reported an import as done and the node lacked the images.
pull() {
  local n=$1 digest
  digest=$(docker buildx imagetools inspect "$registry/$n:$tag" --raw 2>/dev/null \
    | jq -er --arg a "$arch" '[.manifests[]? | select(.platform.os == "linux" and .platform.architecture == $a)]
        | if length == 1 then .[0].digest else error("not one linux manifest") end' 2>/dev/null) || return 1
  if docker pull -q "$registry/$n@$digest" >/dev/null && docker tag "$registry/$n@$digest" "ochocast-${n#ochocast-}:local"; then
    echo "  ochocast-${n#ochocast-}:local  published $n:$tag ($digest)"; return 0
  fi
  echo "  $n:$tag: pull failed"; return 1
}

# build <name>: builds it from the checkout, tagged ochocast-<name>:local.
build() {
  local n=$1 local_=ochocast-${1#ochocast-} ctx file='' target=''
  [ "$mode" = only ] && { echo "::error::$registry/$n:$tag: no published linux/$arch image"; return 1; }
  case $n in
    ochocast-frontend) ctx=frontend ;;
    ochocast-backend) ctx=backend ;;
    live-recorder) ctx=liveRecoder ;;
    sfu-controlplane) ctx=sfuServer file=Dockerfile.controlplane ;;
    sfu) ctx=sfuServer file=Dockerfile.sfu ;;
    ffmpeg-worker) ctx=ffmpegServer ;;
    # CPU build; the "gpu" target needs CUDA nodes (docs/known-issues.md).
    transcript) ctx=ffmpegServer file=Dockerfile.transcript target=cpu ;;
    *) echo "::error::unknown image $n"; return 1 ;;
  esac
  docker build -q -t "$local_:local" ${file:+-f "$src/$ctx/$file"} ${target:+--target "$target"} "$src/$ctx" >/dev/null \
    && echo "  $local_:local  built from $src ($n:$tag not published)" \
    || { echo "::error::docker build $n"; return 1; }
}

todo=()
for n in "$@"; do
  { [ "$mode" != never ] && pull "$n"; } || todo+=("$n")
done
pids=()
for n in ${todo[@]+"${todo[@]}"}; do build "$n" & pids+=($!); done
failed=0
for p in ${pids[@]+"${pids[@]}"}; do wait "$p" || failed=1; done
exit $failed

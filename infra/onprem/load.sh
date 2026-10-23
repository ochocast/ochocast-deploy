#!/usr/bin/env bash
# Loads the SFU until the autoscaler adds workers, and prints what happens.
#   infra/onprem/load.sh [lives] [viewers per live] [seconds]     default: 4 lives, 60 viewers, 300 s
# Each live is a room with an ffmpeg WHIP publisher; its viewers are the application's own load tool
# (sfuServer/benchmark, Pion WebRTC viewers). Publishers and viewers run on this machine, so their CPU
# competes with the workers': run the viewers from another machine for clean numbers.
# New lives go to the least loaded worker, and viewers spill to another worker when theirs is busy:
# watch "k get pods" for new sfu-worker pods. Workers are removed sfu.kubernetes.autoscaling
# .scaleDownStabilizationSeconds after the load stops (600 s by default).
set -uo pipefail
cd "$(dirname "$0")/../.."
repo=$PWD
. infra/onprem/env.sh
docker_or_sg "$repo/infra/onprem/load.sh" "$@"
. tests/lib.sh
lives=${1:-4} viewers=${2:-60} secs=${3:-300}
tmp=$(mktemp -d)
pids=()
cleanup() {
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done
  docker ps -q --filter name=ochocast-load- | xargs -r docker rm -f >/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT
cp_=http://127.0.0.1:18091
# Rooms are created through the control plane's internal API, with its token (as the backend does).
token_hdr="X-SFU-Control-Token: $(k get secret $rel-sfu-control -o jsonpath='{.data.token}' | base64 -d)"

echo "[load tool]"
bench=$STATE_DIR/sfu-bench-$app
if [ ! -x "$bench" ]; then
  go_image=$(sed -n 's/^FROM \(golang:[^ ]*\) AS builder$/\1/p' "$STATE_DIR/src-$app/sfuServer/Dockerfile.sfu")
  docker run --rm -e CGO_ENABLED=0 -v "$STATE_DIR/src-$app/sfuServer:/src" -v "$STATE_DIR:/out" -w /src "$go_image" \
    go build -o "/out/sfu-bench-$app" ./benchmark || { echo "cannot build the load tool"; exit 1; }
fi
ok "sfuServer/benchmark built"

k port-forward svc/$rel-sfu-controlplane 18091:8090 >/dev/null 2>&1 & pids+=($!)
sleep 3
echo "[$lives lives x $viewers viewers for ${secs}s]"
k get hpa $rel-sfu-worker --no-headers
for i in $(seq "$lives"); do
  room=load-$(date +%s)-$i
  key=$(curl -s $cp_/room/create -H "$token_hdr" -H 'Content-Type: application/json' -d "{\"room_id\":\"$room\"}" | jq -r '.key // empty')
  [ -n "$key" ] || { bad "room $room not created"; continue; }
  docker run -d --rm --name ochocast-load-$i --network host "$ffmpeg_image" -loglevel error -re \
    -f lavfi -i testsrc=size=1280x720:rate=30 -f lavfi -i sine=frequency=440 -t "$secs" \
    -c:v libx264 -preset veryfast -profile:v baseline -tune zerolatency -pix_fmt yuv420p -g 30 -b:v 2500k \
    -c:a libopus -ar 48000 -ac 2 -f whip "$cp_/whip?room_id=$room&key=$key" >/dev/null
  sleep 5
  "$bench" -viewers "$viewers" -hold "${secs}s" -room "$room" -cp-url "$cp_" >"$tmp/bench-$i.log" 2>&1 & pids+=($!)
  echo "  live $i: room $room on $(curl -s "$cp_/viewer?room_id=$room" | jq -r '.sfu_url // "?"')"
done

end=$((SECONDS + secs))
while [ $SECONDS -lt $end ]; do
  sleep 15
  printf '  %3ss  hpa: %s  workers: %s  viewers connected: %s\n' "$((secs - end + SECONDS))" \
    "$(k get hpa $rel-sfu-worker --no-headers | awk '{print $3, "replicas", $6}')" \
    "$(k get pods -l app.kubernetes.io/component=sfu-worker --no-headers | awk '{printf "%s(%s) ", $1, $3}')" \
    "$(cat "$tmp"/bench-*.log 2>/dev/null | grep -c 'Connected successfully')"
done
max=$(k get hpa $rel-sfu-worker -o jsonpath='{.status.currentReplicas}')
echo
[ "${max:-1}" -gt "$(k get hpa $rel-sfu-worker -o jsonpath='{.spec.minReplicas}')" ] \
  && ok "autoscaler added workers: $max running" || bad "no worker added (raise lives or viewers, or lower targetCPUUtilization)"

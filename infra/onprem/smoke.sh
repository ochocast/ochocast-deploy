#!/usr/bin/env bash
# Checks an on-premises install end to end, as a browser and OBS would, through the public URLs and
# the private CA: site and Keycloak, sign-up, API, a video uploaded in parts to S3 and played back,
# a live published over WHIP to an SFU worker, and the autoscalers reading CPU.
#   infra/onprem/smoke.sh   (after deploy.sh; needs docker, curl, jq, openssl)
# Leaves a user named smoke-<time>, an event, a track and a video behind.
set -uo pipefail
cd "$(dirname "$0")/../.."
repo=$PWD
. infra/onprem/env.sh
docker_or_sg "$repo/infra/onprem/smoke.sh" "$@"
. tests/lib.sh
host=$DOMAIN
export SMOKE_USER=smoke-$(date +%s)
tmp=$(mktemp -d)
pf=
trap '[ -n "$pf" ] && kill $pf 2>/dev/null; docker rm -f ochocast-smoke-publisher >/dev/null 2>&1; rm -rf "$tmp"' EXIT
curl_() { curl -s --cacert "$STATE_DIR/ca.crt" "$@"; }
api() { curl_ -H "Authorization: Bearer $token" "$base/api/$@"; }
sql() { k exec statefulset/$rel-postgresql -- psql -U ochocast -d ochocast -Atc "$1" 2>/dev/null | tr -d '[:space:]'; }

echo "[site]  $base"
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/)" = 200 ] && ok "site over HTTPS, certificate signed by the private CA" || bad "site unreachable: $(curl -sS --cacert "$STATE_DIR/ca.crt" -o /dev/null $base/ 2>&1)"
curl_ $base/auth/realms/ochocast/.well-known/openid-configuration | grep -q "\"issuer\":\"$base/auth/realms/ochocast\"" \
  && ok "Keycloak issuer is the public URL, port included" || bad "Keycloak issuer"
curl_ $base/ | grep -q . && k exec deploy/$rel-frontend -- cat /usr/share/nginx/html/env-config.js 2>/dev/null | grep -q "REACT_APP_API_PORT.*$HTTPS_PORT" \
  && ok "frontend configured with port $HTTPS_PORT" || echo "  info  could not read the frontend's runtime settings"

echo "[sign-up and API]"
register_token
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/api/users/login)" = 401 ] && ok "API refuses anonymous calls" || bad "anonymous call not refused"
[ "$(api users/login -o /dev/null -w '%{http_code}')" = 200 ] && ok "API accepts the Keycloak token" || bad "token rejected by the backend"

echo "[video upload]"
# Browsers upload the parts from the site's origin: S3 must answer the preflight and expose ETag.
s3=https://s3.$DOMAIN:$HTTPS_PORT
pre=$(curl_ -i -X OPTIONS "$s3/ochocast-media/x?partNumber=1&uploadId=x" -H "Origin: $base" \
  -H 'Access-Control-Request-Method: PUT' -H 'Access-Control-Request-Headers: content-type' | tr -d '\r')
got=$(curl_ -i "$s3/ochocast-media/x" -H "Origin: $base" | tr -d '\r')
grep -qix "access-control-allow-origin: $base" <<<"$pre" && grep -qi '^access-control-allow-methods:.*PUT' <<<"$pre" \
  && grep -qix "access-control-allow-origin: $base" <<<"$got" && grep -qix 'access-control-expose-headers: ETag' <<<"$got" \
  && ok "S3 lets the site's pages upload (CORS preflight, ETag exposed)" || bad "S3 CORS refuses browser uploads: $(head -1 <<<"$pre")"
make_test_video
if upload_video "$tmp/t.mp4" smoke; then
  st=$(sql "select transcoding_status from video_entity where id='$vid'")
  [ "$st" = ready ] && video_plays && ok "video uploaded in parts to S3 and played back unchanged" || bad "video $vid: status ${st:-none}, playback failed"
else
  bad "video upload"
fi

echo "[live]"
docker run --rm -v "$tmp:/out" "$ffmpeg_image" -loglevel error -f lavfi -i testsrc=size=320x180 -frames:v 1 /out/cover.jpg >/dev/null 2>&1
now=$(date -u +%Y-%m-%dT%H:%M:%SZ) later=$(date -u -d '+2 hours' +%Y-%m-%dT%H:%M:%SZ)
event=$(api events -F name=Smoke -F description=smoke -F "startDate=$now" -F "endDate=$later" -F 'tags=[]' \
  -F "miniature=@$tmp/cover.jpg;type=image/jpeg" | jq -r '.id // empty')
body=$(printf '{"name":"Live smoke","description":"smoke","keywords":[],"speakers":[],"eventId":"%s","startDate":"%s","endDate":"%s"}' "$event" "$now" "$later")
track=$(api tracks -H 'Content-Type: application/json' -d "$body" | jq -r '.id // empty')
[ -n "$track" ] && ok "event and track created" || bad "event or track creation"
key=$(curl_ $sfu_base/room/create -H 'Content-Type: application/json' -d "$(printf '{"room_id":"%s"}' "$track")" | jq -r '.key // empty')
[ -n "$key" ] && ok "room created on the control plane (public URL)" || bad "room creation: is a worker registered? $(k logs deploy/$rel-sfu-controlplane --tail 3 2>&1)"
# The publisher runs on this machine: signalling through a port-forward, media to $PUBLIC_IP as OBS does.
k port-forward svc/$rel-sfu-controlplane 18090:8090 >/dev/null 2>&1 & pf=$!
sleep 3
docker run -d --rm --name ochocast-smoke-publisher --network host "$ffmpeg_image" -loglevel error -re \
  -f lavfi -i testsrc=size=640x360:rate=30 -f lavfi -i sine=frequency=440 -t 60 \
  -c:v libx264 -profile:v baseline -tune zerolatency -pix_fmt yuv420p -g 30 -c:a libopus -ar 48000 -ac 2 \
  -f whip "http://127.0.0.1:18090/whip?room_id=$track&key=$key" >/dev/null
for _ in $(seq 30); do curl_ "$sfu_base/stream-status?room_id=$track" | grep -qiE '"(active|live|streaming)":true' && break; sleep 2; done
curl_ "$sfu_base/stream-status?room_id=$track" | grep -qiE '"(active|live|streaming)":true' \
  && ok "live published over WHIP, media to $PUBLIC_IP" || bad "no live in the room: $(curl_ "$sfu_base/stream-status?room_id=$track")"

echo "[autoscaling]"
for _ in $(seq 24); do
  t=$(k get hpa $rel-sfu-worker -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2>/dev/null)
  [ -n "$t" ] && break; sleep 5
done
[ -n "$t" ] && ok "SFU worker autoscaler reads CPU ($t% of the request)" || bad "SFU worker autoscaler has no CPU metric"
[ -n "$(k get hpa $rel-frontend -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2>/dev/null)" ] \
  && ok "frontend autoscaler reads CPU" || bad "frontend autoscaler has no CPU metric"

echo
echo "track for OBS: room_id=$track key=$key (valid while the room lives)"
[ "$fails" -eq 0 ] && echo "all on-premises checks passed" || { echo "$fails check(s) failed"; exit 1; }

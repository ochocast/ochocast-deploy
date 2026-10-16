#!/usr/bin/env bash
# Live end-to-end test: Compose with the live add-on (sfu.yml). Creates an event and a track, publishes a
# live into the SFU over WHIP (ffmpeg, inside the Compose network), records it with the live recorder,
# and checks the recording comes back as a video ready to play.
# Usage: tests/live.sh   (needs docker, curl, openssl, jq; ports 80, 443 and 8081 free; ../../ochocast checked out,
#        or OCHOCAST_SRC=/path/to/ochocast tests/live.sh)
# Uses a throwaway project and volumes, removed on exit.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
cd "$(dirname "$0")/../compose"

tmp=$(mktemp -d)
cp env.example "$tmp/env"
sed -i.bak "s|^OCHOCAST_SRC=.*|OCHOCAST_SRC=${OCHOCAST_SRC:-../../ochocast}|" "$tmp/env"
for k in POSTGRES_PASSWORD KEYCLOAK_DB_PASSWORD KEYCLOAK_ADMIN_PASSWORD KC_BACKEND_CLIENT_SECRET KC_RECORDER_PASSWORD S3_SECRET_KEY; do
  sed -i.bak "s|^$k=\$|$k=$(openssl rand -hex 24)|" "$tmp/env"
done
# Empty SFU_PUBLIC_IP: the worker offers its address on the Compose network, where the publisher and the
# recorder both run.
dc() { docker compose -p ochocast-live --env-file "$tmp/env" -f docker-compose.yml -f sfu.yml "$@"; }
trap 'dc down -v >/dev/null 2>&1; rm -rf "$tmp"' EXIT
host=ochocast.localhost base=http://$host
sql() { dc exec -T postgres psql -U ochocast -d ochocast -Atc "$1" 2>/dev/null | tr -d '[:space:]'; }

echo "[start]"
dc up -d --build >"$tmp/up.log" 2>&1 && ok "docker compose up with the live add-on" || { bad "compose up"; tail -15 "$tmp/up.log"; exit 1; }
for _ in $(seq "${BACKEND_WAIT_TRIES:-60}"); do dc logs backend 2>&1 | grep -q "successfully started" && break; sleep 5; done
for _ in $(seq 60); do [ "$(curl_ -o /dev/null -w '%{http_code}' $base/auth/realms/ochocast/.well-known/openid-configuration)" = 200 ] && break; sleep 5; done
for _ in $(seq 30); do dc logs sfu-controlplane 2>&1 | grep -qi 'register' && break; sleep 2; done
register_token >/dev/null
[ -n "$token" ] && ok "signed in" || { bad "sign-in"; exit 1; }
api() { curl_ -H "Authorization: Bearer $token" "$base/api/$@"; }
api users/login >/dev/null   # the frontend's first call: creates the application user

echo "[event and track]"
docker run --rm -v "$tmp:/out" "$ffmpeg_image" -loglevel error -f lavfi -i testsrc=size=320x180 -frames:v 1 /out/cover.jpg >/dev/null 2>&1
now=$(date -u +%Y-%m-%dT%H:%M:%SZ) later=$(date -u -v+2H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+2 hours' +%Y-%m-%dT%H:%M:%SZ)
event=$(api events -F name=Smoke -F description=smoke -F "startDate=$now" -F "endDate=$later" -F 'tags=[]' \
  -F "miniature=@$tmp/cover.jpg;type=image/jpeg" | jq -r '.id // empty')
[ -n "$event" ] && ok "event created" || bad "event creation"
# JSON bodies built with printf: inside "$( )" escaped quotes are lost and bash brace-expands {a,b}.
body=$(printf '{"name":"Live smoke","description":"smoke","keywords":[],"speakers":[],"eventId":"%s","startDate":"%s","endDate":"%s"}' "$event" "$now" "$later")
track=$(api tracks -H 'Content-Type: application/json' -d "$body" | jq -r '.id // empty')
[ -n "$track" ] && ok "track created" || bad "track creation"

echo "[live]"
# The track is the room: the backend stops a recording by track id.
key=$(curl_ http://sfu.$host/room/create -H 'Content-Type: application/json' -d "$(printf '{"room_id":"%s"}' "$track")" | jq -r '.key // empty')
[ -n "$key" ] && ok "room created on the control plane" || bad "room creation"
docker run -d --rm --name ochocast-live-publisher --network ochocast-live_default "$ffmpeg_image" -loglevel error -re \
  -f lavfi -i testsrc=size=640x360:rate=30 -f lavfi -i sine=frequency=440 -t 90 \
  -c:v libx264 -profile:v baseline -tune zerolatency -pix_fmt yuv420p -g 30 -c:a libopus -ar 48000 -ac 2 \
  -f whip "http://sfu-controlplane:8090/whip?room_id=$track&key=$key" >/dev/null 2>&1
for _ in $(seq 30); do curl_ "http://sfu.$host/stream-status?room_id=$track" | grep -qiE '"(active|live|streaming)":true' && break; sleep 2; done
curl_ "http://sfu.$host/stream-status?room_id=$track" | grep -qiE '"(active|live|streaming)":true' \
  && ok "live published over WHIP" || bad "no live in the room: $(curl_ "http://sfu.$host/stream-status?room_id=$track")"

echo "[recording]"
# sfuUrl is required by the API but unused: the backend asks the control plane where the live is.
body=$(printf '{"trackId":"%s","roomId":"%s","roomKey":"%s","sfuUrl":"from-control-plane"}' "$track" "$track" "$key")
code=$(api recordings/start -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d "$body")
[ "$code" = 201 ] && ok "recording started" || bad "recording start refused ($code)"
sleep 20
[ "$(api "recordings/stop/$track" -o /dev/null -w '%{http_code}' -X POST)" = 201 ] && ok "recording stopped" || bad "recording stop refused"
for _ in $(seq 60); do
  st=$(sql "select transcoding_status from video_entity where title='Live smoke - Enregistrement Live'")
  [ -n "$st" ] && [ "$st" != pending ] && break; sleep 3
done
[ -n "$st" ] && ok "recording published as a video" || bad "no video from the recording (recorder log: $(dc logs --tail 5 recorder 2>&1 | tr '\n' ' '))"
[ "$st" = ready ] && ok "recorded video ready to play" || bad "recorded video not ready (status: ${st:-none})"
docker rm -f ochocast-live-publisher >/dev/null 2>&1

echo
[ "$fails" -eq 0 ] && echo "all live tests passed" || { echo "$fails live test(s) failed"; exit 1; }

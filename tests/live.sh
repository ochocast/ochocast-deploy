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
for k in POSTGRES_PASSWORD KEYCLOAK_DB_PASSWORD KEYCLOAK_ADMIN_PASSWORD KC_BACKEND_CLIENT_SECRET KC_RECORDER_PASSWORD S3_SECRET_KEY SFU_CONTROL_TOKEN; do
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
for _ in $(seq "${BACKEND_WAIT_TRIES:-60}"); do dc logs backend 2>&1 | contains "successfully started" && break; sleep 5; done
for _ in $(seq 60); do [ "$(curl_ -o /dev/null -w '%{http_code}' $base/auth/realms/ochocast/.well-known/openid-configuration)" = 200 ] && break; sleep 5; done
for _ in $(seq 30); do dc logs sfu-controlplane 2>&1 | contains -i 'register' && break; sleep 2; done
register_token >/dev/null
[ -n "$token" ] && ok "signed in" || { bad "sign-in"; exit 1; }

echo "[SFU: internal API closed]"
for path in /control/topology /control/register_sfu /room/create /room/exists /recorder; do
  [ "$(curl_ -o /dev/null -w '%{http_code}' "http://sfu.$host$path")" = 404 ] || bad "$path public on the SFU host"
done
ok "internal SFU API not routed from the Internet"
dc logs sfu-controlplane 2>&1 | contains 'Registered SFU: sfu-1' && ok "worker registered with the control token" || bad "worker not registered"
[ "$(dc exec -T backend wget -q -O /dev/null --post-data '{}' http://sfu-controlplane:8090/control/register_sfu 2>&1 | grep -c 401)" = 1 ] \
  && ok "control plane refuses a worker without the token" || bad "worker registration open on the Compose network"

echo "[event and track]"
create_event_track

echo "[live]"
# The track is the room: the backend stops a recording by track id.
open_live_room
! curl_ "http://sfu.$host/room/status?room_id=$track" | grep -q "$key" && ok "room key hidden from anonymous room status" || bad "room key leaked"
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

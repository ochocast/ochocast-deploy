#!/usr/bin/env bash
# Media add-on end-to-end test: Compose with media.yml from empty, over HTTPS (Caddy's internal CA on
# *.localhost). Uploads a short French speech video in parts straight to S3, waits for its HLS
# renditions and plays them through the API, then lets the subtitle batch run (TRANSCRIPTION_CRON set
# to every minute) and checks the video gets a WebVTT subtitle with cues.
# Usage: tests/media-compose.sh   (needs docker, curl, openssl, jq; ports 80, 443 and 8081 free;
#        ../../ochocast checked out, or OCHOCAST_SRC=/path/to/ochocast tests/media-compose.sh)
# Uses a throwaway project and volumes, removed on exit. Downloads the Whisper "tiny" model (75 MB).
set -uo pipefail
. "$(dirname "$0")/lib.sh"
cd "$(dirname "$0")/../compose"

tmp=$(mktemp -d)
cp env.example "$tmp/env"
set_env() { sed -i.bak "s|^$1=.*|$1=$2|" "$tmp/env"; }
set_env OCHOCAST_SRC "${OCHOCAST_SRC:-../../ochocast}"
set_env OCHOCAST_SCHEME https
set_env OCHOCAST_PUBLIC_PORT 443
set_env KEYCLOAK_SSL_REQUIRED external
set_env WHISPER_MODEL tiny
set_env TRANSCRIPTION_CRON '* * * * *'
for k in POSTGRES_PASSWORD KEYCLOAK_DB_PASSWORD KEYCLOAK_ADMIN_PASSWORD KC_BACKEND_CLIENT_SECRET S3_SECRET_KEY SFU_CONTROL_TOKEN \
  RECORDING_SHARED_SECRET SFU_WEBHOOK_SECRET TRANSCODING_DISPATCH_SECRET TRANSCODING_CALLBACK_SECRET TRANSCODING_QUEUE_SECRET_KEY \
  TRANSCRIPT_API_KEY WORKER_CONTROL_TOKEN; do
  set_env "$k" "$(openssl rand -hex 24)"
done
dc() { docker compose -p ochocast-media --env-file "$tmp/env" -f docker-compose.yml -f media.yml "$@"; }
trap 'dc down -v >/dev/null 2>&1; rm -rf "$tmp"' EXIT
host=ochocast.localhost base=https://$host
sql() { dc exec -T postgres psql -U ochocast -d ochocast -Atc "$1" 2>/dev/null | tr -d '[:space:]'; }
# The site over HTTPS, its certificate checked against Caddy's root (fetched below).
curl_() {
  curl -s --cacert "$tmp/ca.crt" --resolve "$host:443:127.0.0.1" --resolve "s3.$host:443:127.0.0.1" \
    --resolve "$host:80:127.0.0.1" "$@"
}
# Runs JavaScript in the backend container: its trust store (NODE_EXTRA_CA_CERTS) and network.
in_backend() { dc exec -T backend node -e "$1" 2>&1; }
media_services="queue ffmpeg-transcode transcode-relay ffmpeg-merge merge-relay ffmpeg-render render-relay transcript"

echo "[start]"
dc up -d --build >"$tmp/up.log" 2>&1 && ok "docker compose up with the media add-on" || { bad "compose up"; tail -25 "$tmp/up.log"; exit 1; }
for _ in $(seq "${BACKEND_WAIT_TRIES:-60}"); do dc logs backend 2>&1 | contains "successfully started" && break; sleep 5; done
dc logs backend 2>&1 | contains "successfully started" && ok "backend started with the queue and transcription settings" \
  || { bad "backend never started"; dc logs --tail 40 backend; exit 1; }
[ "$(dc ps -a --status exited --format '{{.Service}}:{{.ExitCode}}' | grep -c ':[1-9]')" = 0 ] \
  && ok "init jobs (media-init, db-bootstrap, s3-init) exited 0" || { bad "an init job failed"; dc logs media-init; }
running=$(dc ps --status running --services)
missing=
for s in $media_services; do grep -qx "$s" <<<"$running" || missing="$missing $s"; done
[ -z "$missing" ] && ok "queue, FFmpeg workers, relays and Whisper running" || bad "not running:$missing"

echo "[HTTPS and trust]"
dc exec -T caddy cat /data/caddy/pki/authorities/local/root.crt >"$tmp/ca.crt"
for _ in $(seq 60); do
  [ "$(curl_ -o /dev/null -w '%{http_code}' $base/auth/realms/ochocast/.well-known/openid-configuration)" = 200 ] && break; sleep 5
done
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/)" = 200 ] && ok "site over HTTPS, signed by Caddy's internal CA" || bad "site over HTTPS"
[ "$(curl_ -o /dev/null -w '%{http_code}' http://$host/)" = 308 ] && ok "plain http redirects to https" || bad "no redirect to https"
[ "$(dc exec -T backend cat /etc/ochocast-ca/root.crt 2>/dev/null)" = "$(cat "$tmp/ca.crt")" ] \
  && ok "the root certificate is exported to the trusted volume" || bad "exported root differs from Caddy's"
! dc exec -T backend sh -c 'ls /etc/ochocast-ca' 2>/dev/null | grep -q key && ok "no private key in the trusted volume" || bad "a key is in the trusted volume"
in_backend "fetch('https://caddy:8443/', {method: 'POST', body: new URLSearchParams({Action: 'ListQueues', Version: '2012-11-05'})})
  .then(r => r.text()).then(t => console.log(t))" | grep -o '/000000000000/\(transcode\|merge\|render\)<' | sort -u | wc -l | grep -qx ' *3' \
  && ok "backend reaches the queue over HTTPS (transcode, merge and render queues listed)" || bad "queue over HTTPS from the backend: $(in_backend "fetch('https://caddy:8443/').catch(e => console.log(e.cause || e))")"
[ "$(in_backend "fetch('https://caddy:8445/start', {method: 'POST'}).then(r => console.log(r.status))")" = 401 ] \
  && [ "$(in_backend "fetch('https://caddy:8445/start', {method: 'POST', headers: {Authorization: 'Bearer ' + process.env.WORKER_CONTROL_TOKEN}}).then(r => console.log(r.status))")" = 200 ] \
  && ok "worker start/stop answers with the control token only" || bad "worker control endpoint"
# The internal services are not on the published ports.
! curl -sk --max-time 5 -o /dev/null https://127.0.0.1:8443/ && ok "internal HTTPS ports not published" || bad "port 8443 published"
! curl -sk --resolve caddy:443:127.0.0.1 https://caddy/ -d Action=ListQueues -d Version=2012-11-05 | grep -q QueueUrl \
  && ok "queue not routed on the public port" || bad "queue reachable on the public port"

echo "[hardening]"
for s in $media_services; do
  read -r user ro caps nnp < <(docker inspect -f '{{.Config.User}} {{.HostConfig.ReadonlyRootfs}} {{join .HostConfig.CapDrop ","}} {{join .HostConfig.SecurityOpt ","}}' "$(dc ps -q "$s")")
  case "$user" in ""|0|0:*|root*) bad "$s runs as root" ;; esac
  [ "$ro" = true ] && [ "$caps" = ALL ] && [ "$nnp" = no-new-privileges:true ] || bad "$s: read-only=$ro drop=$caps opts=$nnp"
done
ok "media containers checked: non-root, read-only, no capability, no privilege escalation"

echo "[register + token]"
register_token >/dev/null
[ -n "$token" ] && ok "signed in" || { bad "sign-in"; exit 1; }
api users/login >/dev/null

echo "[upload a speech video in parts]"
relay_image=$(sed -n 's/^    image: \(python:.*\)$/\1/p' media.yml | head -1)
docker run --rm -v "$tmp:/out" "$relay_image" sh -c 'apk add --no-cache espeak-ng >/dev/null 2>&1 &&
  espeak-ng -v fr -s 130 -w /out/speech.wav "Bonjour et bienvenue. Cette vidéo vérifie les sous-titres automatiques. Le serveur découpe la vidéo, la transcode, puis écrit le texte de chaque phrase."' \
  && ok "French speech synthesized" || bad "speech synthesis (espeak-ng)"
# Noise at a high bitrate: the file needs more than one 16 MiB part.
docker run --rm -v "$tmp:/out" "$ffmpeg_image" -loglevel error -y -f lavfi -i testsrc2=size=1280x720:rate=30 -i /out/speech.wav \
  -vf noise=alls=60:allf=t -c:v libx264 -preset ultrafast -b:v 30M -maxrate 30M -bufsize 30M -pix_fmt yuv420p \
  -c:a aac -b:a 128k -shortest /out/speech.mp4 >/dev/null 2>&1
size=$(wc -c <"$tmp/speech.mp4" 2>/dev/null | tr -d ' ')
[ "${size:-0}" -gt $((16 * 1024 * 1024)) ] && ok "test video: $size bytes" || bad "test video too small for parts: ${size:-none}"
upload_video "$tmp/speech.mp4" speech && ok "video uploaded in $(( (size + 16 * 1024 * 1024 - 1) / (16 * 1024 * 1024) )) parts straight to S3" \
  || { bad "video upload failed"; exit 1; }

echo "[transcoding]"
for _ in $(seq 90); do
  status=$(sql "select transcoding_status from video_entity where id='$vid'")
  case "$status" in ready|failed) break ;; esac
  sleep 10
done
[ "$status" = ready ] && ok "transcoded by the worker (status ready)" \
  || { bad "transcoding status: $status"; dc logs --tail 20 transcode-relay ffmpeg-transcode; }
dc logs transcode-relay 2>&1 | contains 'done' && ok "the relay acknowledged the job" || bad "no job acknowledged by the relay"
renew_token
url=$(api "videos/media/$vid")
[ "$url" = "$base/api/videos/media-content/$vid/master.m3u8" ] && ok "API gives the HLS playlist on the public https URL" || bad "media URL: $url"
master=$(curl_ "$url")
variant=$(grep -v '^#' <<<"$master" | grep -m1 . | tr -d '\r')
grep -q '^#EXTM3U' <<<"$master" && [ -n "$variant" ] && ok "master playlist served ($(grep -c '^#EXT-X-STREAM-INF' <<<"$master") renditions)" || bad "master playlist: $master"
playlist=$(curl_ "${url%/*}/$variant")
segment=$(grep -v '^#' <<<"$playlist" | grep -m1 . | tr -d '\r')
[ -n "$segment" ] && curl_ -o "$tmp/seg.ts" "${url%/*}/$segment" && [ "$(head -c1 "$tmp/seg.ts" | od -An -tx1 | tr -d ' ')" = 47 ] \
  && ok "HLS segment served (MPEG-TS)" || bad "HLS segment: ${segment:-none}"
[ -n "$(sql "select audio_key from video_entity where id='$vid'")" ] && ok "audio extracted for subtitles" || bad "no audio_key"

echo "[subtitles]"
# Every batch reads it first: without it no batch can run.
if [ "$(sql "select to_regclass('public.transcription_runtime') is not null")" = t ]; then
  ok "transcription_runtime table exists"
else
  bad "transcription_runtime missing: the fresh-database bootstrap did not create it"
  echo; echo "$fails media test(s) failed"; exit 1
fi
for _ in $(seq 90); do
  tstatus=$(sql "select transcription_status from video_entity where id='$vid'")
  case "$tstatus" in ready|no_speech|failed) break ;; esac
  sleep 10
done
[ "$tstatus" = ready ] && ok "subtitle batch transcribed the video (status ready)" \
  || { bad "transcription status: $tstatus ($(sql "select transcription_error from video_entity where id='$vid'"))"
       dc logs backend 2>&1 | grep -i transcri | tail -10; dc logs --tail 10 transcript; }
renew_token
vtt_url=$(api "videos/subtitle/$vid")
[ -n "$vtt_url" ] && curl_ -o "$tmp/sub.vtt" "$vtt_url" && head -1 "$tmp/sub.vtt" | grep -q '^WEBVTT' && grep -q -- '-->' "$tmp/sub.vtt" \
  && ok "WebVTT subtitle served from S3, first cue: $(grep -A1 -m1 -- '-->' "$tmp/sub.vtt" | tail -1)" || bad "no WebVTT with a cue ($vtt_url)"

echo
[ "$fails" -eq 0 ] && echo "all media tests passed" || { echo "$fails media test(s) failed"; exit 1; }

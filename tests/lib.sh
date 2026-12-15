# Shared by the end-to-end tests. Callers set $host, $base and $tmp before calling ($ns too for helm_wait).
fails=0
# ffmpeg 8.1 (WHIP output, x264, Opus) to make test videos and publish test lives. Not 8.0: its WHIP
# output sometimes draws a negative SSRC and refuses to start.
ffmpeg_image=jrottenberg/ffmpeg:8.1-alpine@sha256:3ab1c371ad3e734e7a31a3219e6a75120f1106c776b291db1bfc2d20158cd73e
ok()  { echo "  ok    $1"; }
bad() { echo "  FAIL  $1"; fails=$((fails + 1)); }
# For long output: "writer | grep -q" stops at the first match, the writer dies of SIGPIPE, and
# pipefail then reports the match as a failure (renders above 64 KB, docker compose logs). This reads
# everything first. Takes grep's options and pattern.
contains() { local input; input=$(cat); grep -q "$@" <<<"$input"; }

# import_images <cluster> <image>...: loads local images into the k3d nodes, then checks that the
# server node has each one. "k3d image import" can report success and leave nothing: with Docker's
# containerd image store, an image pulled from a multi-platform index is saved as that index with
# only one platform present, and the node's containerd drops it. The pods would then try to pull
# from the registry and the install would time out 15 minutes later. Stops the test at once instead.
import_images() {
  local cluster=$1 missing=() i; shift
  if ! k3d image import -c "$cluster" "$@" >"$tmp/import.log" 2>&1; then
    bad "image import"; tail -5 "$tmp/import.log"; exit 1
  fi
  for i in "$@"; do
    docker exec "k3d-$cluster-server-0" crictl inspecti "$i" >/dev/null 2>&1 || missing+=("$i")
  done
  [ ${#missing[@]} -eq 0 ] && { ok "local images imported as the chart defaults"; return; }
  bad "image import: k3d reported success but the node lacks ${missing[*]}"
  echo "    import a single-platform image (pull the platform's manifest by digest, not the index tag)"
  exit 1
}

# helm_wait <log> <helm arguments>...: runs helm (an install with --wait) and stops it as soon as a pod
# in $ns cannot start, instead of holding the test until --timeout (15 minutes):
# - a container that cannot be created (bad secret or config map reference, invalid image name);
# - a container restarted 5 times: CrashLoopBackOff (Keycloak restarts once in a normal install);
# - an image that has failed to pull for 3 minutes (a registry error may clear before that).
# Writes why to the log, after helm's output. Bash 3.2: no "wait -n".
helm_wait() {
  local log=$1 pid pods stuck='' pulling pull_polls=0 _; shift
  helm "$@" >"$log" 2>&1 & pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
    kill -0 "$pid" 2>/dev/null || break
    pods=$(kubectl -n "$ns" get pods -o json 2>/dev/null) || continue
    stuck=$(jq -r '.items[] | .metadata.name as $p | (.status.initContainerStatuses // []) + (.status.containerStatuses // []) | .[]
      | select(.restartCount >= 5 or ((.state.waiting.reason // "") | test("^(CreateContainerConfigError|CreateContainerError|InvalidImageName|ErrImageNeverPull)$")))
      | "\($p) \(.name): \(.state.waiting.reason // "running") after \(.restartCount) restarts"' <<<"$pods" | head -5)
    pulling=$(jq -r '.items[] | .metadata.name as $p | (.status.initContainerStatuses // []) + (.status.containerStatuses // []) | .[]
      | select((.state.waiting.reason // "") | test("^(ErrImagePull|ImagePullBackOff)$"))
      | "\($p) \(.name): \(.state.waiting.reason) \(.image)"' <<<"$pods" | head -5)
    if [ -n "$pulling" ]; then pull_polls=$((pull_polls + 1)); else pull_polls=0; fi
    [ "$pull_polls" -ge 18 ] && stuck=$pulling
    [ -n "$stuck" ] && break
  done
  if [ -n "$stuck" ]; then
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    printf 'stopped helm before its timeout, a pod cannot start:\n%s\n' "$stuck" >>"$log"
    return 1
  fi
  wait "$pid"
}

# The site and its storage (s3.<host>: the browser uploads video parts there with signed URLs).
curl_() { curl -s --resolve "$host:80:127.0.0.1" --resolve "s3.$host:80:127.0.0.1" --resolve "sfu.$host:80:127.0.0.1" "$@"; }
# curl drops the Secure cookies Keycloak sets over plain http; keep them by hand. Body on stdout, headers in $tmp/h.
kc() {
  curl_ -D "$tmp/h" -H "Cookie: $(paste -sd';' "$tmp/cookies" 2>/dev/null)" "$@"
  tr -d '\r' <"$tmp/h" | sed -n 's/^[Ss]et-[Cc]ookie: \([^=]*=[^;]*\).*/\1/p' >>"$tmp/cookies"
}

# Registers a new user on the ochocast realm's login page (authorization code + PKCE, no browser)
# and sets $token to its access token. SMOKE_USER names it (default smoketest), for clusters that outlive a test.
register_token() {
  local verifier challenge auth page reg form action pw loc code
  verifier=$(openssl rand -hex 32)
  challenge=$(printf %s "$verifier" | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d =)
  auth="$base/auth/realms/ochocast/protocol/openid-connect"
  page=$(kc "$auth/auth?client_id=ochocast&redirect_uri=$base&response_type=code&scope=openid&code_challenge=$challenge&code_challenge_method=S256")
  reg=$(grep -o 'href="[^"]*registration[^"]*"' <<<"$page" | head -1 | sed 's/^href="//; s/"$//; s/&amp;/\&/g')
  [ -n "$reg" ] && ok "login page offers Register" || bad "no Register link"
  form=$(kc "$base$reg")
  action=$(grep -o 'action="[^"]*"' <<<"$form" | head -1 | sed 's/^action="//; s/"$//; s/&amp;/\&/g')
  pw=$(openssl rand -hex 16)
  kc -o /dev/null "$action" \
    --data-urlencode "username=${SMOKE_USER:-smoketest}" --data-urlencode "password=$pw" \
    --data-urlencode "password-confirm=$pw" --data-urlencode "email=${SMOKE_USER:-smoke}@example.org" \
    --data-urlencode firstName=Smoke --data-urlencode lastName=Test
  loc=$(tr -d '\r' <"$tmp/h" | sed -n 's/^[Ll]ocation: //p')
  code=$(grep -o 'code=[^&]*' <<<"$loc" | head -1 | cut -d= -f2)
  [ -n "$code" ] && ok "registration redirected back with a code" || bad "no code in redirect: $loc"
  curl_ "$auth/token" -d grant_type=authorization_code -d client_id=ochocast -d "code=$code" \
    -d "redirect_uri=$base" -d "code_verifier=$verifier" >"$tmp/tokens"
  token=$(sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p' "$tmp/tokens")
  [ -n "$token" ] && ok "token issued" || bad "no access token"
}

# Renews $token with the refresh token from register_token (access tokens last a few minutes).
renew_token() {
  local refresh
  refresh=$(sed -n 's/.*"refresh_token":"\([^"]*\)".*/\1/p' "$tmp/tokens")
  curl_ "$base/auth/realms/ochocast/protocol/openid-connect/token" -d grant_type=refresh_token -d client_id=ochocast \
    -d "refresh_token=$refresh" >"$tmp/tokens"
  token=$(sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p' "$tmp/tokens")
}

# Uploads a video the way the frontend does: open a multipart upload, sign each part with its
# SHA-256, PUT the parts straight to S3, then complete. Sets $vid; says on stderr what failed.
upload_video() { # upload_video <file> <title>
  local f=$1 size resp id part_size n i sign url
  local -a hdr
  size=$(wc -c <"$f" | tr -d ' ')
  resp=$(curl_ -H "Authorization: Bearer $token" -H 'Content-Type: application/json' "$base/api/video-uploads" \
    -d "$(printf '{"filename":"%s","size":%s}' "$(basename "$f")" "$size")")
  id=$(jq -r '.id // empty' <<<"$resp"); part_size=$(jq -r '.partSize // empty' <<<"$resp")
  vid=
  [ -n "$id" ] || { echo "  upload create: $resp" >&2; return 1; }
  n=$(( (size + part_size - 1) / part_size ))
  for i in $(seq 1 "$n"); do
    dd if="$f" of="$tmp/part" bs="$part_size" skip=$((i - 1)) count=1 2>/dev/null
    sign=$(curl_ -H "Authorization: Bearer $token" -H 'Content-Type: application/json' "$base/api/video-uploads/$id/parts/$i" \
      -d "$(printf '{"checksum":"%s"}' "$(openssl dgst -sha256 -binary "$tmp/part" | openssl base64 -A)")")
    url=$(jq -r '.url // empty' <<<"$sign")
    [ -n "$url" ] || { echo "  upload sign: $sign" >&2; return 1; }
    hdr=()
    while IFS= read -r h; do [ -n "$h" ] && hdr+=(-H "$h"); done < <(jq -r '.headers // {} | to_entries[] | "\(.key): \(.value)"' <<<"$sign")
    curl_ -o "$tmp/put" -w '%{http_code}' -X PUT --data-binary "@$tmp/part" ${hdr[@]+"${hdr[@]}"} "$url" | grep -q '^200$' \
      || { echo "  upload PUT part $i: $(cat "$tmp/put")" >&2; return 1; }
  done
  resp=$(curl_ -H "Authorization: Bearer $token" "$base/api/video-uploads/$id/complete" -F "title=$2" -F description=smoke)
  [ "$(jq -r '.id // empty' <<<"$resp")" = "$id" ] || { echo "  upload complete: $resp" >&2; return 1; }
  vid=$id
}

# A 2-second test video in $tmp/t.mp4.
make_test_video() {
  docker run --rm -v "$tmp:/out" "$ffmpeg_image" -loglevel error -y \
    -f lavfi -i testsrc=duration=2:size=320x240:rate=25 -pix_fmt yuv420p /out/t.mp4 >/dev/null 2>&1
}

# Asks the API for $vid's media URL and downloads it: true when it is the uploaded file, unchanged.
video_plays() {
  local url
  url=$(curl_ -H "Authorization: Bearer $token" "$base/api/videos/media/$vid")
  curl_ -o "$tmp/got.mp4" "$url" && cmp -s "$tmp/got.mp4" "$tmp/t.mp4"
}

api() { curl_ -H "Authorization: Bearer $token" "$base/api/$@"; }

# Creates an event and a track owned by the signed-in user (the frontend's first call creates the
# application user). Sets $event and $track.
create_event_track() {
  local now later body
  api users/login >/dev/null
  docker run --rm -v "$tmp:/out" "$ffmpeg_image" -loglevel error -y -f lavfi -i testsrc=size=320x180 -frames:v 1 /out/cover.jpg >/dev/null 2>&1
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ) later=$(date -u -v+2H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+2 hours' +%Y-%m-%dT%H:%M:%SZ)
  event=$(api events -F name=Smoke -F description=smoke -F "startDate=$now" -F "endDate=$later" -F 'tags=[]' \
    -F "miniature=@$tmp/cover.jpg;type=image/jpeg" | jq -r '.id // empty')
  [ -n "$event" ] && ok "event created" || bad "event creation"
  # JSON bodies built with printf: inside "$( )" escaped quotes are lost and bash brace-expands {a,b}.
  body=$(printf '{"name":"Live smoke","description":"smoke","keywords":[],"speakers":[],"eventId":"%s","startDate":"%s","endDate":"%s"}' "$event" "$now" "$later")
  track=$(api tracks -H 'Content-Type: application/json' -d "$body" | jq -r '.id // empty')
  [ -n "$track" ] && ok "track created" || bad "track creation"
}

# Opens the track's live room through the backend, as a speaker's browser does. Sets $key.
open_live_room() {
  local resp
  resp=$(api "tracks/$track/live-room" -X POST)
  key=$(jq -r '.key // empty' <<<"$resp")
  [ -n "$key" ] && ok "speaker gets the room key from the backend" || bad "live room refused: $resp"
  [ "$(curl_ -o /dev/null -w '%{http_code}' -X POST "$base/api/tracks/$track/live-room")" = 401 ] \
    && ok "anonymous users cannot open a live room" || bad "live room opened anonymously"
}

# Arms (true) or disarms (false) the track, as its organizer does: its lives are then recorded by themselves.
arm_track() { # arm_track true|false
  local armed
  armed=$(api "recordings/track/$track/armed" -X PUT -H 'Content-Type: application/json' -d "$(printf '{"armed":%s}' "$1")" | jq -r '.recordingArmed')
  [ "$armed" = "$1" ]
}

# What the organizer sees: disabled, armed_waiting, recording or error.
recording_state() { api "recordings/track/$track/status"; }

# True once the SFU's "live started" notification made the backend start the recorder.
wait_recording() {
  local _
  for _ in $(seq 40); do
    [ "$(recording_state | jq -r '.state // empty')" = recording ] && return 0
    sleep 3
  done
  return 1
}

# Waits for the track to have <n> recording segments, renewing the token meanwhile. Sets $segment to the newest.
wait_segments() { # wait_segments <n>
  local _ list
  segment=
  for _ in $(seq 60); do
    renew_token
    list=$(api "recordings/track/$track")
    if [ "$(jq -r 'if type == "array" then length else 0 end' <<<"$list")" -ge "$1" ]; then
      segment=$(jq -r 'sort_by(.createdAt) | last | .id' <<<"$list")
      return 0
    fi
    sleep 5
  done
  return 1
}

# Downloads $segment through its media URL: true when it is a playable MP4 of at least <seconds> with video and audio.
segment_plays() { # segment_plays <seconds>
  local url probe duration
  url=$(api "recordings/$segment/media" | jq -r '.url // empty')
  [ -n "$url" ] && curl_ -o "$tmp/segment.mp4" "$url" || return 1
  probe=$(docker run --rm --entrypoint ffprobe -v "$tmp:/out" "$ffmpeg_image" -v error -show_entries stream=codec_type:format=duration -of json /out/segment.mp4 2>/dev/null) || return 1
  duration=$(jq -r '.format.duration // 0 | tonumber | floor' <<<"$probe")
  [ "$duration" -ge "$1" ] && jq -e '[.streams[].codec_type] | contains(["video","audio"])' <<<"$probe" >/dev/null
}

# The recording routes are public (the workers of sfu.mode=scaleway use them) but need their secrets.
recording_routes_closed() {
  [ "$(curl_ -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d "$(printf '{"roomId":"%s","event":"started"}' "$track")" "$base/api/recordings/live-events")" = 401 ] \
    && [ "$(curl_ -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -H 'X-Sfu-Webhook-Secret: wrong' -d "$(printf '{"roomId":"%s","event":"started"}' "$track")" "$base/api/recordings/live-events")" = 401 ] \
    && ok "live events refused without the webhook secret" || bad "live events accepted without the webhook secret"
  [ "$(curl_ -o /dev/null -w '%{http_code}' -F "trackId=$track" -F 'file=@/dev/null;filename=x.mp4' "$base/api/recordings/segments")" = 401 ] \
    && ok "segment upload refused without the recording secret" || bad "segment upload accepted without the recording secret"
}

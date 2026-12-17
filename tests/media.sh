#!/usr/bin/env bash
# Media end-to-end test on a throwaway k3d cluster: transcoding, merging recorded lives, montages, nightly
# subtitles and the search in their text, from an empty cluster and database. The application only
# sends jobs over HTTPS, so the site is served over HTTPS here: a test CA (openssl) signs one
# certificate for the site, the SFU and the S3 storage (SeaweedFS behind the same ingress), given to
# the chart through ingress.tls.secretName and trustedCA.configMap.
#   1. a video with French speech (espeak-ng) uploaded in parts is transcoded by the bundled queue's
#      worker: HLS master playlist, renditions and segments served by the API, thumbnail and
#      extracted audio stored;
#   2. the subtitle batch (Whisper "tiny", schedule every minute) starts the worker through the
#      controller, stores a WebVTT subtitle with cues, stops the worker, and the search finds a
#      word of the transcript;
#   3. two lives on an armed track (WHIP, recorder) give two segments; the organizer merges them,
#      publishes the merge as a video, and it is transcoded;
#   4. the render worker analyses the video's silences, then renders a montage of it (two passages,
#      a text): viewers get the rendered HLS;
#   5. the same with network policies on (k3s enforces them).
# TLS_AT=edge: TLS is ended before the ingress, as by a cloud load balancer: a Caddy in front of
# Traefik holds the certificate and sends plain HTTP on, and the chart gets
# ingress.tls.terminatedUpstream instead of a certificate. The same checks run behind it.
# Usage: tests/media.sh   (needs k3d, kubectl, helm, docker, curl, openssl, jq, espeak-ng; host port 443 free)
#        LOCAL_IMAGES=1 tests/media.sh uses ochocast-{frontend,backend,sfu-controlplane,sfu,live-recorder,
#        ffmpeg-worker,transcript}:local (built from the application, as the CI does) instead of the
#        published images.
# Never touches your kubeconfig; the cluster is deleted on exit.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
cd "$(dirname "$0")/.."

tls_at=${TLS_AT:-ingress}
case $tls_at in ingress|edge) ;; *) echo "TLS_AT must be ingress or edge" >&2; exit 2 ;; esac
cluster=ochocast-media ns=ochocast rel=ochocast host=ochocast.test base=https://ochocast.test
# Whisper reads French (the backend asks for it): this sentence, and a word of it to search for,
# one the "tiny" model hears in espeak-ng's voice ("chocolat" comes out as "chocorat").
speech="Bonjour à tous. Aujourd'hui, nous parlons de chocolat. Le chocolat noir est délicieux. Merci et à bientôt."
word=bonjour
tmp=$(mktemp -d)
export KUBECONFIG=$tmp/kubeconfig
k() { kubectl -n $ns "$@"; }
# What a failing run needs to be read: pods, volumes and the logs of the media components.
diagnose() {
  echo "--- diagnostics"
  k get pods,pvc -o wide 2>&1 | sed 's/^/  /'
  k get events --sort-by=.lastTimestamp 2>&1 | tail -15 | sed 's/^/  /'
  for c in deploy/$rel-backend:backend deploy/$rel-ffmpeg-transcode:worker deploy/$rel-ffmpeg-transcode:relay \
    deploy/$rel-ffmpeg-merge:worker deploy/$rel-ffmpeg-merge:relay deploy/$rel-ffmpeg-render:worker \
    deploy/$rel-ffmpeg-render:relay statefulset/$rel-transcript:transcript \
    deploy/$rel-transcript-control:control deploy/$rel-queue:elasticmq $([ $tls_at = edge ] && echo deploy/edge:caddy); do
    echo "  [${c%%:*} ${c##*:}]"
    k logs "${c%%:*}" -c "${c##*:}" --tail 25 2>&1 | sed 's/^/    /'
  done
}
trap '[ "$fails" -gt 0 ] && diagnose; k3d cluster delete $cluster >/dev/null 2>&1; rm -rf "$tmp"' EXIT

# The site, Keycloak, the SFU and S3 over HTTPS, trusting the test CA only.
curl_() { curl -s --cacert "$tmp/ca.crt" --resolve "$host:443:127.0.0.1" --resolve "s3.$host:443:127.0.0.1" --resolve "sfu.$host:443:127.0.0.1" "$@"; }
sql() { k exec statefulset/$rel-postgresql -- psql -U ochocast -d ochocast -Atc "$1" 2>/dev/null | tr -d '[:space:]'; }
first_bytes() { od -An -tx1 -N"$2" "$1" 2>/dev/null | tr -d ' \n'; } # first_bytes <file> <n>: hex

# A video of about 10 seconds with the French sentence as its audio, in $tmp/speech.mp4.
make_speech_video() {
  espeak-ng -v fr -s 140 -w "$tmp/speech.wav" "$speech" || return 1
  docker run --rm -v "$tmp:/out" "$ffmpeg_image" -loglevel error -y \
    -f lavfi -i testsrc=size=320x240:rate=25 -i /out/speech.wav -shortest \
    -c:v libx264 -pix_fmt yuv420p -c:a aac -b:a 96k /out/speech.mp4 >/dev/null 2>&1
}

# Waits for $vid's transcoding to end. Prints its status (ready, failed: <error>, or what it was at the timeout).
wait_transcoded() {
  local st _
  for _ in $(seq 90); do
    st=$(sql "select transcoding_status from video_entity where id='$vid'")
    case $st in
      ready) echo ready; return ;;
      failed) echo "failed: $(k exec statefulset/$rel-postgresql -- psql -U ochocast -d ochocast -Atc "select transcoding_error from video_entity where id='$vid'" 2>/dev/null)"; return ;;
    esac
    sleep 5
  done
  echo "${st:-none} after 7.5 minutes"
}

# $vid plays as HLS through the API: master playlist, every rendition playlist, and a segment of
# each, the first one with video and audio. Says what failed on stdout.
# hls_served [<URL pattern>]: the media URL expected (default: the upload's own master playlist).
hls_served() {
  local url dir master renditions r playlist seg n=0 probe want=${1:-"$base/api/videos/media-content/$vid/master.m3u8"}
  url=$(api "videos/media/$vid")
  [[ $url == $want ]] || { echo "media URL is not the HLS playlist $want: $url"; return 1; }
  dir=${url%/*}
  master=$(curl_ "$url" | tr -d '\r')
  grep -q '^#EXTM3U' <<<"$master" && grep -q '^#EXT-X-STREAM-INF' <<<"$master" || { echo "master playlist: $(head -c 200 <<<"$master")"; return 1; }
  renditions=$(grep -v '^#' <<<"$master" | grep .)
  for r in $renditions; do
    playlist=$(curl_ "$dir/$r" | tr -d '\r')
    grep -q '^#EXTINF' <<<"$playlist" || { echo "rendition $r: $(head -c 200 <<<"$playlist")"; return 1; }
    seg=$(grep -v '^#' <<<"$playlist" | grep . | head -1)
    curl_ -o "$tmp/seg-$n.ts" "$dir/$seg" && [ "$(first_bytes "$tmp/seg-$n.ts" 1)" = 47 ] || { echo "segment $r/$seg is not MPEG-TS"; return 1; }
    n=$((n + 1))
  done
  probe=$(docker run --rm --entrypoint ffprobe -v "$tmp:/out" "$ffmpeg_image" -v error -show_entries stream=codec_type -of json /out/seg-0.ts 2>/dev/null)
  jq -e '[.streams[].codec_type] | contains(["video","audio"])' <<<"$probe" >/dev/null || { echo "first segment has no video and audio: $probe"; return 1; }
  echo "$n renditions"
}

# Thumbnail (pre-signed S3 URL) and the extracted audio (FLAC, in the media bucket) of $vid.
check_assets() {
  local url audio
  url=$(api "videos/miniature/$vid")
  curl_ -o "$tmp/thumb.jpg" "$url" && [ "$(first_bytes "$tmp/thumb.jpg" 2)" = ffd8 ] \
    && ok "thumbnail stored, served by a pre-signed S3 URL over HTTPS" || bad "thumbnail: $url"
  audio=$(sql "select audio_key from video_entity where id='$vid'")
  [ "$(sql "select has_audio from video_entity where id='$vid'")" = t ] && [ "$audio" = "$vid/audio.flac" ] \
    && k exec deploy/s3 -- wget -qO- "http://127.0.0.1:8888/buckets/ochocast-media/$audio" >"$tmp/audio.flac" 2>/dev/null \
    && [ "$(first_bytes "$tmp/audio.flac" 4)" = 664c6143 ] \
    && ok "audio extracted for the subtitles ($audio, FLAC)" || bad "no extracted audio (audio_key ${audio:-none})"
}

# Uploads the speech video and checks its transcoding. Sets $vid.
upload_transcoded() { # upload_transcoded <title>
  local st r
  renew_token
  upload_video "$tmp/speech.mp4" "$1" && ok "video with speech uploaded in parts to S3 over HTTPS" || { bad "upload"; return 1; }
  st=$(wait_transcoded)
  [ "$st" = ready ] && ok "transcoded by the bundled queue's worker: status ready" || { bad "transcoding: $st"; return 1; }
  renew_token
  r=$(hls_served) && ok "HLS served through the API: master playlist, $r, MPEG-TS segments with video and audio" || bad "HLS: $r"
  check_assets
}

# The subtitle batch runs every minute here: waits for $vid's subtitles, checks the WebVTT, the
# worker going back to 0 pods and the search in the transcript.
check_subtitles() {
  local st up=0 url vtt _ n hits
  for _ in $(seq 120); do
    st=$(sql "select transcription_status from video_entity where id='$vid'")
    [ "$(k get statefulset $rel-transcript -o jsonpath='{.spec.replicas}' 2>/dev/null)" = 1 ] && up=1
    case $st in ready|no_speech|failed|no_audio) break ;; esac
    sleep 10
  done
  [ "$up" = 1 ] && ok "the batch started the Whisper worker through the controller (0 -> 1 pod)"
  [ "$st" = ready ] && ok "subtitle batch: transcription ready" \
    || { bad "transcription ${st:-none}: $(k exec statefulset/$rel-postgresql -- psql -U ochocast -d ochocast -Atc "select transcription_error from video_entity where id='$vid'" 2>/dev/null); backend: $(k logs deploy/$rel-backend -c backend --tail 200 2>&1 | grep -i transcri | tail -3 | tr '\n' ' ')"; return 1; }
  renew_token
  url=$(api "videos/subtitle/$vid")
  vtt=$(curl_ "$url")
  n=$(grep -c -- '-->' <<<"$vtt")
  [[ $vtt == WEBVTT* ]] && [ "$n" -ge 1 ] && [ "$(sql "select subtitle_id from video_entity where id='$vid'")" = "subtitle-auto-$vid.vtt" ] \
    && ok "WebVTT subtitle stored in S3 with $n cue(s): $(grep -v -- '-->' <<<"$vtt" | grep -v '^WEBVTT' | tr '\n' ' ' | head -c 120)" \
    || bad "subtitle not stored or empty: $(head -c 200 <<<"$vtt")"
  grep -qi "$word" <<<"$vtt" && ok "Whisper recognised the spoken word \"$word\"" || bad "\"$word\" not in the subtitle"
  for _ in $(seq 36); do
    [ "$(k get statefulset $rel-transcript -o jsonpath='{.spec.replicas}')" = 0 ] && break; sleep 5
  done
  [ "$(k get statefulset $rel-transcript -o jsonpath='{.spec.replicas}')" = 0 ] && [ "$(sql 'select worker_requested from transcription_runtime where id = 1')" = f ] \
    && ok "the worker is back to 0 pods after the batch" || bad "worker still running: $(k get statefulset $rel-transcript -o jsonpath='{.spec.replicas}') replica(s)"
  # The transcript is indexed just after the batch stores it.
  for _ in $(seq 12); do
    hits=$(api "search?q=$word")
    jq -e --arg id "$vid" '.videos[]? | select(.video.id == $id) | .matchedIn | index("transcript")' <<<"$hits" >/dev/null && break
    sleep 5
  done
  jq -e --arg id "$vid" '.videos[]? | select(.video.id == $id) | .matchedIn | index("transcript")' <<<"$hits" >/dev/null \
    && ok "search \"$word\" finds the video by its transcript ($(jq -r --arg id "$vid" '.videos[] | select(.video.id == $id) | .passageCount' <<<"$hits") passage(s))" \
    || bad "search \"$word\" does not find the video by its transcript: $(head -c 300 <<<"$hits")"
  [ "$(api "videos/$vid/transcript" | jq -r '.status + " " + (.segments | length | tostring)')" = "ready $n" ] \
    && ok "transcript API returns the $n segment(s)" || bad "transcript API: $(api "videos/$vid/transcript" | head -c 200)"
}

# Ids of the track's recorded segments (not merges), oldest first.
segment_ids() { api "recordings/track/$track" | jq -r '[.[]? | select(.kind == "segment")] | sort_by(.createdAt) | map(.id) | join(" ")'; }

# One live on the armed track, recorded: true once its segment reached the organizer.
record_live() { # record_live <segments expected after it>
  local _ ids
  renew_token
  open_live_room
  k delete pod publisher --ignore-not-found --wait=true >/dev/null
  k run publisher --image="$ffmpeg_image" --restart=Never --command -- ffmpeg -loglevel error -re \
    -f lavfi -i testsrc=size=640x360:rate=30 -f lavfi -i sine=frequency=440 -t 600 \
    -c:v libx264 -profile:v baseline -tune zerolatency -pix_fmt yuv420p -g 30 -c:a libopus -ar 48000 -ac 2 \
    -f whip "http://$rel-sfu-controlplane:8090/whip?room_id=$track&key=$key" >/dev/null
  wait_recording || { echo "  not recording: $(recording_state)"; return 1; }
  sleep 15
  k delete pod publisher --wait=true >/dev/null
  for _ in $(seq 60); do
    renew_token
    read -ra ids <<<"$(segment_ids)"
    [ "${#ids[@]}" -ge "$1" ] && return 0
    sleep 5
  done
  return 1
}

# Silence analysis, then a montage of $vid by its creator: two passages, a text on the first. The
# render worker analyses, cuts, writes the text, joins and encodes; viewers then get the montage.
edit_render() {
  local job resp st version body _
  renew_token
  job=$(api "videos/$vid/edit/silence-analysis" -X POST | jq -r '.id // empty')
  st=
  for _ in $(seq 60); do
    [ -n "$job" ] || break
    resp=$(api "videos/$vid/edit/silence-analysis/$job")
    st=$(jq -r '.status // empty' <<<"$resp" 2>/dev/null)
    case $st in ready|failed) break ;; esac
    sleep 5; renew_token
  done
  [ "$st" = ready ] && jq -e '.result.outcome != "no_audio"' <<<"$resp" >/dev/null \
    && ok "render worker analysed the silences of the speech ($(jq -r '.result.outcome // "cuts"' <<<"$resp"))" \
    || bad "silence analysis ${job:-refused}: $(head -c 300 <<<"${resp:-}")"
  version=$(api "videos/$vid/edit" -X POST | jq -r '.version // empty')
  [ -n "$version" ] && ok "montage started by the video's creator" || { bad "montage refused"; return 1; }
  body=$(jq -nc --argjson v "$version" '{version: $v, segments: [
    {sourceStart: 0, sourceEnd: 3, textLayers: [{content: "Démonstration", position: "bottom", color: "white", startOffset: 0, duration: 2}]},
    {sourceStart: 4, sourceEnd: 6}]}')
  resp=$(api "videos/$vid/edit" -X PUT -H 'Content-Type: application/json' -d "$body")
  [ "$(jq -r '.renderStatus // empty' <<<"$resp" 2>/dev/null)" = pending ] \
    && ok "montage saved, its render sent to the render queue" || { bad "montage save: $(head -c 300 <<<"$resp")"; return 1; }
  for _ in $(seq 90); do
    resp=$(api "videos/$vid/edit")
    st=$(jq -r '.renderStatus // empty' <<<"$resp" 2>/dev/null)
    case $st in ready|failed) break ;; esac
    sleep 5; renew_token
  done
  [ "$st" = ready ] && jq -e '.renderedDuration >= 4 and .renderedDuration <= 6' <<<"$resp" >/dev/null \
    && ok "render worker cut, titled and joined the passages ($(jq -r .renderedDuration <<<"$resp") s)" \
    || { bad "montage render ${st:-missing}: $(jq -c '{renderStatus, renderError, renderedDuration}' <<<"$resp" 2>/dev/null)"; return 1; }
  renew_token
  resp=$(hls_served "$base/api/videos/media-content/$vid/e-*/master.m3u8") \
    && ok "viewers get the montage as HLS ($resp)" || bad "montage HLS: $resp"
}

# Merges the track's first two segments as its organizer, waits for the merge worker, publishes
# the merge as a video and checks it is transcoded. Sets $vid.
merge_publish() { # merge_publish <title>
  local ids merged st _ up resp
  renew_token
  read -ra ids <<<"$(segment_ids)"
  merged=$(api "recordings/track/$track/merge" -H 'Content-Type: application/json' \
    -d "$(jq -nc --arg a "${ids[0]}" --arg b "${ids[1]}" '{segmentIds: [$a, $b]}')" | jq -r '.id // empty')
  [ -n "$merged" ] && ok "merge of the two segments requested by the organizer" || { bad "merge refused"; return 1; }
  for _ in $(seq 60); do
    st=$(api "recordings/track/$track" | jq -r --arg id "$merged" '.[]? | select(.id == $id) | .status')
    [ "$st" = ready ] || [ "$st" = failed ] && break
    sleep 5; renew_token
  done
  [ "$st" = ready ] && ok "merge worker joined the segments (merged recording ready)" \
    || { bad "merge ${st:-missing}: $(k exec statefulset/$rel-postgresql -- psql -U ochocast -d ochocast -Atc "select attempts, result->>'error' from recording_merge_job where \"recordingId\"='$merged'" 2>/dev/null | tail -c 1500)"; return 1; }
  up=$(api "recordings/$merged/upload" -X POST | jq -r '.id // empty')
  # The recording is copied into the upload server side, in the background: like the frontend
  # (completeCopiedUpload), wait until every part is stored with its ETag before completing.
  # Completing earlier is refused with 400 "Invalid part number, size or manifest".
  [ -n "$up" ] || { bad "publication of the merge: no upload opened"; return 1; }
  for _ in $(seq 60); do
    st=$(api "video-uploads/$up" | jq -r 'if .state != "uploading" then .state
      elif ([.parts[] | select(.checksum)] | length) == ((.size + .partSize - 1) / .partSize | floor)
      then "copied" else "copying" end' 2>/dev/null)
    [ "$st" = copying ] || [ -z "$st" ] || break
    sleep 2
  done
  [ "$st" = copied ] || [ "$st" = uploaded ] || [ "$st" = queued ] \
    || { bad "copy of the merged recording into the upload: ${st:-no answer}"; return 1; }
  renew_token
  resp=$(api "video-uploads/$up/complete" -F "title=$1" -F description=merge)
  vid=$(jq -r '.id // empty' <<<"$resp")
  [ -n "$up" ] && [ "$vid" = "$up" ] && ok "merged recording published as a video" || { bad "publication of the merge: $resp"; return 1; }
  st=$(wait_transcoded)
  [ "$st" = ready ] && ok "the merged video is transcoded: status ready" || { bad "merged video transcoding: $st"; return 1; }
  renew_token
  resp=$(hls_served) && ok "merged video served as HLS ($resp)" || bad "merged video HLS: $resp"
}

command -v espeak-ng >/dev/null || { echo "espeak-ng is needed to make the spoken test video (apt-get install espeak-ng)" >&2; exit 1; }

echo "[cluster]"
# With TLS_AT=edge, host port 443 goes to the edge proxy's LoadBalancer port (8443), not to Traefik.
lb_port=443; [ $tls_at = edge ] && lb_port=8443
k3d cluster create $cluster -p "443:$lb_port@loadbalancer" --wait \
  --kubeconfig-update-default=false --kubeconfig-switch-context=false >"$tmp/k3d.log" 2>&1 \
  && k3d kubeconfig get $cluster >"$KUBECONFIG" && ok "k3d cluster" || { bad "k3d cluster"; tail -5 "$tmp/k3d.log"; exit 1; }
app=$(sed -n 's/^appVersion: "\(.*\)"$/\1/p' charts/ochocast/Chart.yaml)
if [ -n "${LOCAL_IMAGES:-}" ]; then
  imgs=()
  for pair in ochocast-frontend:ochocast-frontend ochocast-backend:ochocast-backend ochocast-live-recorder:live-recorder \
    ochocast-sfu-controlplane:sfu-controlplane ochocast-sfu:sfu ochocast-ffmpeg-worker:ffmpeg-worker ochocast-transcript:transcript; do
    docker tag "${pair%%:*}:local" "ghcr.io/ochocast/ochocast-deploy/${pair##*:}:$app" || bad "no image ${pair%%:*}:local"
    imgs+=("ghcr.io/ochocast/ochocast-deploy/${pair##*:}:$app")
  done
  import_images $cluster "${imgs[@]}"
fi
# Pods reach the public names as browsers do: through Traefik, or through the edge proxy.
front=traefik.kube-system.svc.cluster.local; [ $tls_at = edge ] && front=edge.$ns.svc.cluster.local
kubectl -n kube-system create configmap coredns-custom --from-literal=ochocast.override="
rewrite name exact $host $front
rewrite name exact s3.$host $front
rewrite name exact sfu.$host $front" >/dev/null
kubectl -n kube-system rollout restart deploy/coredns >/dev/null

echo "[test CA and certificate]"
# One certificate for the site, the SFU and S3, signed by a CA made for this run. The key
# identifiers keep strict verifiers (Python 3.13, OpenSSL's X509_STRICT) happy.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=Ochocast test CA" \
  -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
  -keyout "$tmp/ca.key" -out "$tmp/ca.crt" 2>/dev/null \
  && openssl req -newkey rsa:2048 -nodes -subj "/CN=$host" -keyout "$tmp/tls.key" -out "$tmp/tls.csr" 2>/dev/null \
  && printf '%s\n' "subjectAltName=DNS:$host,DNS:s3.$host,DNS:sfu.$host" basicConstraints=CA:FALSE \
    keyUsage=critical,digitalSignature,keyEncipherment extendedKeyUsage=serverAuth \
    subjectKeyIdentifier=hash authorityKeyIdentifier=keyid,issuer >"$tmp/ext" \
  && openssl x509 -req -in "$tmp/tls.csr" -CA "$tmp/ca.crt" -CAkey "$tmp/ca.key" -CAcreateserial -days 2 \
    -extfile "$tmp/ext" -out "$tmp/tls.crt" 2>/dev/null \
  && ok "test CA and site certificate ($host, s3.$host, sfu.$host)" || { bad "certificates"; exit 1; }
kubectl create namespace $ns >/dev/null
k create secret tls $rel-tls --cert="$tmp/tls.crt" --key="$tmp/tls.key" >/dev/null
k create configmap ochocast-ca --from-file=ca.crt="$tmp/ca.crt" >/dev/null
if [ $tls_at = edge ]; then
  echo "[edge proxy ending TLS]"
  # Stands for a cloud load balancer: ends TLS with the site certificate and sends plain HTTP to
  # Traefik, Host kept. Traefik does not trust its X-Forwarded-Proto (the default of most ingress
  # controllers), so the chart cannot rely on it. It listens on 443 so that the chart's egress
  # policy (port 443 to anywhere) lets the pods reach it as they would reach a load balancer.
  caddy_image=$(sed -n 's/^ *image: \(caddy:.*\)$/\1/p' compose/docker-compose.yml | head -1)
  k apply -f - >/dev/null <<EDGE
apiVersion: v1
kind: ConfigMap
metadata: { name: edge }
data:
  Caddyfile: |
    {
      auto_https off
    }
    https://:443 {
      tls /certs/tls.crt /certs/tls.key
      reverse_proxy traefik.kube-system.svc.cluster.local:80
    }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: edge }
spec:
  selector: { matchLabels: { app: edge } }
  template:
    metadata: { labels: { app: edge } }
    spec:
      containers:
        - name: caddy
          image: $caddy_image
          readinessProbe: { tcpSocket: { port: 443 }, periodSeconds: 2 }
          volumeMounts:
            - { name: config, mountPath: /etc/caddy }
            - { name: certs, mountPath: /certs }
      volumes:
        - { name: config, configMap: { name: edge } }
        - { name: certs, secret: { secretName: $rel-tls } }
---
apiVersion: v1
kind: Service
metadata: { name: edge }
spec: { selector: { app: edge }, ports: [{ port: 443 }] }
---
apiVersion: v1
kind: Service
metadata: { name: edge-lb }
spec: { type: LoadBalancer, selector: { app: edge }, ports: [{ port: 8443, targetPort: 443 }] }
EDGE
  # Ready and still running a little later: a bad Caddyfile only fails once Caddy reads it.
  k rollout status deploy/edge --timeout=3m >/dev/null && sleep 10 \
    && [ "$(k get pods -l app=edge -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}')" = 0 ] \
    && ok "edge proxy ends TLS in front of Traefik" || { bad "edge proxy: $(k logs deploy/edge --tail 5 2>&1 | tr '\n' ' ')"; exit 1; }
fi

echo "[test S3 over HTTPS]"
k create secret generic ochocast-s3 --from-literal=accessKey=ochocast --from-literal=secretKey="$(openssl rand -hex 24)" >/dev/null
s3_image=$(sed -n 's/^ *image: \(chrislusf\/seaweedfs.*\)$/\1/p' compose/docker-compose.yml | head -1)
k apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: { name: s3 }
spec:
  selector: { matchLabels: { app: s3 } }
  template:
    metadata: { labels: { app: s3 } }
    spec:
      containers:
        - name: s3
          image: $s3_image
          command: [sh, -c]
          args:
            - |
              echo "{\"identities\":[{\"name\":\"ochocast\",\"credentials\":[{\"accessKey\":\"ochocast\",\"secretKey\":\"\$S3_SECRET_KEY\"}],\"actions\":[\"Admin\",\"Read\",\"Write\",\"List\",\"Tagging\"]}]}" >/tmp/s3.json
              exec weed server -dir=/data -s3 -s3.port=9000 -s3.config=/tmp/s3.json -master.volumeSizeLimitMB=1024 -volume.max=1000
          env:
            - name: S3_SECRET_KEY
              valueFrom: { secretKeyRef: { name: ochocast-s3, key: secretKey } }
---
apiVersion: v1
kind: Service
metadata: { name: s3 }
spec: { selector: { app: s3 }, ports: [{ port: 9000 }] }
---
# As infra/onprem: SeaweedFS signs with X-Forwarded-Host plus X-Forwarded-Port; drop the port.
apiVersion: traefik.io/v1alpha1
kind: Middleware
metadata: { name: s3-headers }
spec:
  headers:
    customRequestHeaders: { X-Forwarded-Port: "" }
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: s3
  annotations:
    traefik.ingress.kubernetes.io/router.middlewares: $ns-s3-headers@kubernetescrd
spec:
  ingressClassName: traefik
$([ $tls_at = ingress ] && echo "  tls: [{ hosts: [s3.$host], secretName: $rel-tls }]")
  rules:
    - host: s3.$host
      http: { paths: [{ path: /, pathType: Prefix, backend: { service: { name: s3, port: { number: 9000 } } } }] }
EOF
k rollout status deploy/s3 --timeout=5m >/dev/null && ok "SeaweedFS running" || bad "test S3"
for b in ochocast-media ochocast-miniature ochocast-profile-picture ochocast-branding; do
  for _ in $(seq 30); do
    k exec deploy/s3 -- sh -c "echo 's3.bucket.create -name $b' | weed shell -master=localhost:9333 -filer=localhost:8888" >/dev/null 2>&1
    k exec deploy/s3 -- sh -c "echo s3.bucket.list | weed shell -master=localhost:9333 -filer=localhost:8888" 2>/dev/null \
      | grep -qE "(^|[[:space:]])$b[[:space:]]+size:" && break; sleep 2
  done
done
ok "buckets created"
for _ in $(seq 30); do [ "$(curl_ -o /dev/null -w '%{http_code}' "https://s3.$host/")" != 000 ] && break; sleep 2; done
code=$(curl_ -o /dev/null -w '%{http_code}' "https://s3.$host/ochocast-media/none")
[ "$code" = 403 ] || [ "$code" = 404 ] && ok "S3 answers over HTTPS with the test certificate ($code without a signature)" \
  || bad "S3 over HTTPS: $code $(curl -sS --cacert "$tmp/ca.crt" --resolve "s3.$host:443:127.0.0.1" -o /dev/null "https://s3.$host/" 2>&1)"

echo "[install]"
# Small requests: the runner has 4 cores. The subtitle batch runs every minute instead of every night.
set_=(--set host=$host --set ingress.className=traefik --set trustedCA.configMap=ochocast-ca
  --set objectStorage.endpoint=https://s3.$host --set objectStorage.region=us-east-1 --set objectStorage.existingSecret=ochocast-s3
  --set objectStorage.partChecksum=etag --set oidc.bundled.registrationAllowed=true
  --set recorder.enabled=true --set sfu.mode=kubernetes --set sfu.kubernetes.host=sfu.$host --set sfu.kubernetes.autoscaling.maxReplicas=1
  --set transcoding.enabled=true
  --set transcoding.worker.resources.requests.cpu=250m --set transcoding.worker.resources.requests.memory=512Mi
  --set transcoding.merge.resources.requests.cpu=250m --set transcoding.merge.resources.requests.memory=512Mi
  --set transcoding.render.resources.requests.cpu=250m --set transcoding.render.resources.requests.memory=512Mi
  --set transcription.enabled=true --set transcription.worker.model=tiny --set-string "transcription.schedule=* * * * *"
  --set transcription.worker.resources.requests.cpu=500m --set transcription.worker.resources.requests.memory=1Gi)
if [ $tls_at = edge ]; then
  set_+=(--set ingress.tls.enabled=false --set ingress.tls.terminatedUpstream=true)
else
  set_+=(--set ingress.tls.secretName=$rel-tls --set ingress.tls.sfuSecretName=$rel-tls)
fi
# The imported images exist only on the nodes: never pull them (the contract-<N> tag is pulled Always).
[ -n "${LOCAL_IMAGES:-}" ] && set_+=(--set image.pullPolicy=IfNotPresent)
helm install $rel charts/ochocast -n $ns "${set_[@]}" --wait --timeout 15m >"$tmp/helm.log" 2>&1 \
  && ok "helm install from an empty database: HTTPS (TLS ended by the $tls_at), transcoding, merging, montages, subtitles, live recording" \
  || { bad "helm install"; tail -5 "$tmp/helm.log"; exit 1; }
helm test $rel -n $ns >/dev/null 2>&1 && ok "helm test" || bad "helm test"
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/)" = 200 ] && ok "site over HTTPS, certificate from the test CA" || bad "site over HTTPS"
[ "$(k get statefulset $rel-transcript -o jsonpath='{.spec.replicas}')" = 0 ] && ok "Whisper worker installed at 0 pods" || bad "Whisper worker not at 0"

echo "[register + token]"
register_token
# The site's first call creates the application user.
[ "$(api users/login -o /dev/null -w '%{http_code}')" = 200 ] && ok "API accepts the Keycloak token" || bad "token rejected by the backend"

echo "[transcoding]"
make_speech_video && ok "test video with French speech (espeak-ng)" || { bad "speech video"; exit 1; }
upload_transcoded "Media test" && speech_vid=$vid

echo "[subtitles and search]"
[ -n "${speech_vid:-}" ] && vid=$speech_vid && check_subtitles

echo "[montage]"
[ -n "${speech_vid:-}" ] && vid=$speech_vid && edit_render

echo "[merge of recorded lives]"
renew_token
create_event_track
arm_track true && ok "track armed by its organizer" || bad "arming refused"
record_live 1 && ok "first live recorded: one segment" || bad "first live: no segment"
record_live 2 && ok "second live recorded: two segments" || bad "second live: no second segment"
# Fails with the application's main of 2026-12-09: its merge worker passes -vsync, which FFmpeg 9
# removed (docs/known-issues.md). Left failing until the application fixes it.
merge_publish "Merged live"

echo "[network policies, enforced by k3s]"
helm upgrade $rel charts/ochocast -n $ns --reset-then-reuse-values --wait --timeout 5m \
  --set networkPolicy.enabled=true --set networkPolicy.ingressControllerNamespace=kube-system >/dev/null 2>&1 \
  && ok "every pod ready with policies on" || bad "a pod blocked by the policies"
upload_transcoded "Media test with policies" && { check_subtitles; edit_render; }
merge_publish "Merged live with policies"

echo
[ "$fails" -eq 0 ] && echo "all media tests passed" || { echo "$fails media test(s) failed"; exit 1; }

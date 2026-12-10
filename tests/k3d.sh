#!/usr/bin/env bash
# Chart end-to-end test on a throwaway k3d cluster (Traefik, local-path storage, NetworkPolicy
# enforced by k3s): installs the chart from an empty database next to a test S3, in its production
# shape: two backend replicas sharing the chat through Redis, a two-pod Keycloak cluster, the SFU
# control plane and its autoscaled workers in the cluster, the recorder, every pod hardened.
# Registers a user, calls the API, checks the SFU's internal API is closed, publishes a live over
# WHIP on an armed track (the worker's notification starts the recorder), drains an SFU worker, backs the database up to S3 and restores the dump,
# upgrades and restarts, then turns the network policies on.
# Usage: tests/k3d.sh   (needs k3d, kubectl, helm, docker, curl, openssl, jq; host port 80 free)
#        LOCAL_IMAGES=1 tests/k3d.sh uses ochocast-{frontend,backend,sfu-controlplane,sfu,live-recorder}:local
#        (docker compose -f docker-compose.yml -f sfu.yml build, in compose/, or images pulled and
#        retagged by .github/workflows/images.yml) instead of pulling the published images.
# Never touches your kubeconfig; the cluster is deleted on exit.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
cd "$(dirname "$0")/.."

cluster=ochocast-test ns=ochocast rel=ochocast host=ochocast.test base=http://ochocast.test
tmp=$(mktemp -d)
export KUBECONFIG=$tmp/kubeconfig
trap 'k3d cluster delete $cluster >/dev/null 2>&1; rm -rf "$tmp"' EXIT
k() { kubectl -n $ns "$@"; }
# Uploads the test video in parts straight to S3, as the frontend does: "ready" once it plays back unchanged.
upload() {
  local st
  upload_video "$tmp/t.mp4" smoke || { echo failed; return; }
  st=$(k exec statefulset/$rel-postgresql -- psql -U ochocast -d ochocast -Atc "select transcoding_status from video_entity where id='$vid'" 2>/dev/null | tr -d '[:space:]')
  [ "$st" = ready ] && video_plays && echo ready || echo "status ${st:-none}, playback failed"
}
secret() { k get secret "$1" -o "jsonpath={.data.$2}" | base64 -d; }

echo "[cluster]"
k3d cluster create $cluster -p "80:80@loadbalancer" --wait \
  --kubeconfig-update-default=false --kubeconfig-switch-context=false >"$tmp/k3d.log" 2>&1 \
  && k3d kubeconfig get $cluster >"$KUBECONFIG" && ok "k3d cluster" || { bad "k3d cluster"; tail -5 "$tmp/k3d.log"; exit 1; }
app=$(sed -n 's/^appVersion: "\(.*\)"$/\1/p' charts/ochocast/Chart.yaml)
if [ -n "${LOCAL_IMAGES:-}" ]; then
  for i in ochocast-frontend ochocast-backend; do docker tag $i:local ghcr.io/ochocast/ochocast-deploy/$i:$app; done
  docker tag ochocast-live-recorder:local ghcr.io/ochocast/ochocast-deploy/live-recorder:$app
  docker tag ochocast-sfu-controlplane:local ghcr.io/ochocast/ochocast-deploy/sfu-controlplane:$app
  docker tag ochocast-sfu:local ghcr.io/ochocast/ochocast-deploy/sfu:$app
  k3d image import -c $cluster ghcr.io/ochocast/ochocast-deploy/{ochocast-frontend,ochocast-backend,live-recorder,sfu-controlplane,sfu}:$app >/dev/null 2>&1 \
    && ok "local images imported as the chart defaults" || bad "image import"
fi
# Pods reach the public names through Traefik, as browsers do.
kubectl -n kube-system create configmap coredns-custom --from-literal=ochocast.override="
rewrite name exact $host traefik.kube-system.svc.cluster.local
rewrite name exact s3.$host traefik.kube-system.svc.cluster.local
rewrite name exact sfu.$host traefik.kube-system.svc.cluster.local" >/dev/null
kubectl -n kube-system rollout restart deploy/coredns >/dev/null

echo "[test S3]"
kubectl create namespace $ns >/dev/null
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
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: { name: test-services }
spec:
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

echo "[install]"
# Self sign-up on: the test registers its users on the sign-in page.
set_=(--set host=$host --set ingress.className=traefik --set ingress.tls.enabled=false
  --set objectStorage.endpoint=http://s3.$host --set objectStorage.region=us-east-1 --set objectStorage.partChecksum=etag
  --set oidc.bundled.registrationAllowed=true --set oidc.bundled.replicas=2
  --set redis.mode=bundled --set backend.replicas=2
  --set recorder.enabled=true --set sfu.mode=kubernetes --set sfu.kubernetes.host=sfu.$host
  --set sfu.kubernetes.autoscaling.maxReplicas=1 --set sfu.kubernetes.drainTimeoutSeconds=300
  --set sfu.turn.bundled.enabled=true --set sfu.turn.bundled.host=k3d-$cluster-server-0
  --set 'sfu.turn.bundled.allowedPeerIPs={172.16.0.0-172.31.255.255}')
# The imported images exist only on the nodes: never pull them (the contract-<N> tag is pulled Always).
[ -n "${LOCAL_IMAGES:-}" ] && set_+=(--set image.pullPolicy=IfNotPresent)
helm install $rel charts/ochocast -n $ns -f charts/ochocast/examples/values-minimal.yaml "${set_[@]}" \
  --wait --timeout 15m >"$tmp/helm.log" 2>&1 && ok "helm install from an empty database (2 backends, 2 Keycloaks, SFU)" \
  || { bad "helm install"; tail -5 "$tmp/helm.log"; k get pods
       for p in $(k get pods --no-headers | awk '$2 !~ /^([0-9]+)\/\1$/ && $3 != "Completed" {print $1}'); do
         echo "  [$p]"; k logs "$p" --all-containers --tail 15 2>&1 | sed 's/^/    /'
         k logs "$p" --all-containers --previous --tail 15 2>/dev/null | sed 's/^/    (previous) /'
       done; exit 1; }
[ "$(k get pods -o jsonpath='{range .items[*]}{.spec.containers[*].securityContext.capabilities.drop}{"\n"}{end}' | grep -c ALL)" -ge 9 ] \
  && ok "pods run with every capability dropped" || bad "pods without hardening"
helm test $rel -n $ns >/dev/null 2>&1 && ok "helm test" || bad "helm test"
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/)" = 200 ] && ok "frontend / through the ingress" || bad "frontend /"
curl_ $base/auth/realms/ochocast/.well-known/openid-configuration | grep -q "\"issuer\":\"$base/auth/realms/ochocast\"" \
  && ok "keycloak issuer matches the public URL" || bad "keycloak issuer"
# Those paths fall through to the frontend's catch-all: Keycloak must not be the one answering.
! curl_ $base/auth/realms/master/.well-known/openid-configuration | grep -q '"issuer"' \
  && ! curl_ $base/auth/admin/master/console/ | grep -qi keycloak \
  && ok "admin console and master realm not public" || bad "Keycloak admin reachable from the public site"

echo "[TURN relay]"
# The k3d nodes sit on a private Docker network: allowedPeerIPs opens it, nothing else private.
turn_ip=$(k get pod -l app.kubernetes.io/component=turn -o jsonpath='{.items[0].status.hostIP}')
turn_out=$(k exec deploy/$rel-turn -- sh -c "turnutils_uclient -y -n 5 -m 1 -l 120 -u \"\$TURN_USERNAME\" -w \"\$TURN_PASSWORD\" $turn_ip" 2>&1)
grep -q 'Total lost packets 0 (' <<<"$turn_out" \
  && ok "bundled coturn allocates relays with the generated user and relays media between them" \
  || bad "TURN relay: $(tail -3 <<<"$turn_out" | tr '\n' ' ')"
turn_bad=$(k exec deploy/$rel-turn -- sh -c "turnutils_uclient -n 1 -m 1 -e 10.43.0.10 -r 53 -u \"\$TURN_USERNAME\" -w \"\$TURN_PASSWORD\" $turn_ip" 2>&1)
grep -qiE 'forbidden|403' <<<"$turn_bad" \
  && ok "coturn refuses to relay into the cluster network" || bad "coturn relays to 10.43.0.10: $(tail -2 <<<"$turn_bad" | tr '\n' ' ')"
k exec $rel-sfu-worker-0 -- env 2>/dev/null | grep -q "^TURN_SERVER=turn:k3d-$cluster-server-0:3478" \
  && ok "SFU workers get the bundled TURN relay" || bad "SFU workers lack TURN_SERVER"

echo "[register + token]"
register_token

echo "[backend]"
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/api/users/login)" = 401 ] && ok "API refuses anonymous calls" || bad "anonymous call not refused"
[ "$(curl_ -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" $base/api/users/login)" = 200 ] \
  && ok "API accepts the Keycloak token" || bad "token rejected by the backend"

echo "[SFU: internal API closed]"
cp_() { k exec deploy/$rel-backend -c backend -- node -e "fetch('http://$rel-sfu-controlplane:8090$1',{method:'$2',headers:{'X-SFU-Control-Token':process.argv[1]}}).then(async r=>console.log(r.status,await r.text()))" "${3:-}" 2>/dev/null; }
for path in /control/topology /control/register_sfu /room/create /room/exists /recorder /metrics; do
  [ "$(curl_ -o /dev/null -w '%{http_code}' "http://sfu.$host$path")" = 404 ] || { bad "$path public on the SFU host"; continue; }
done
ok "internal SFU API not routed from the Internet"
[ "$(curl_ -o /dev/null -w '%{http_code}' "http://sfu.$host/health")" = 200 ] && ok "SFU public endpoints reachable" || bad "SFU host unreachable"
cp_ /control/register_sfu POST | grep -q '^401' && ok "control plane refuses a worker without the token, even in the cluster" || bad "worker registration open"
cp_ /control/operator_status GET "$(secret $rel-sfu-control token)" | grep -q "\"id\":\"$rel-sfu-worker-0\"" \
  && ok "SFU worker registered with the token" || bad "no SFU worker registered"

echo "[video]"
make_test_video
[ "$(upload)" = ready ] && ok "video uploaded in parts to S3 and played back unchanged" || bad "video upload or playback failed"

echo "[live: WHIP publish, recording]"
create_event_track
recording_routes_closed
# A function: inside "$( )" bash 3.2 brace-expands the JavaScript object.
recorder_unsigned() { k exec deploy/$rel-backend -c backend -- node -e "fetch('http://$rel-recorder:8080/recording/start',{method:'POST',body:'{}'}).then(r=>console.log(r.status))" 2>/dev/null; }
[ "$(recorder_unsigned)" = 401 ] \
  && ok "recorder refuses a call that is not signed" || bad "recorder open inside the cluster"
arm_track true && ok "track armed by its organizer" || bad "arming refused"
open_live_room
anon=$(curl_ "http://sfu.$host/room/status?room_id=$track")
! grep -q "$key" <<<"$anon" && ok "room key hidden from anonymous room status" || bad "room key leaked: $anon"
host_ip=$(k get pod $rel-sfu-worker-0 -o jsonpath='{.status.hostIP}')
k run publisher --image="$ffmpeg_image" --restart=Never --command -- ffmpeg -loglevel error -re \
  -f lavfi -i testsrc=size=640x360:rate=30 -f lavfi -i sine=frequency=440 -t 600 \
  -c:v libx264 -profile:v baseline -tune zerolatency -pix_fmt yuv420p -g 30 -c:a libopus -ar 48000 -ac 2 \
  -f whip "http://$rel-sfu-controlplane:8090/whip?room_id=$track&key=$key" >/dev/null
live() { curl_ "http://sfu.$host/stream-status?room_id=$track" | grep -qiE '"(active|live|streaming)":true'; }
for _ in $(seq 60); do live && break; sleep 2; done
live && ok "live published over WHIP to a worker in the cluster ($host_ip)" || bad "no live: $(curl_ "http://sfu.$host/stream-status?room_id=$track"); $(k logs publisher 2>&1 | tail -2)"
renew_token
wait_recording && ok "the live started the recorder (webhook from the worker, armed flag)" \
  || bad "not recording: $(recording_state); worker: $(k logs $rel-sfu-worker-0 --tail 20 2>&1 | grep LIVE-EVENT | tr '
' ' '); recorder: $(k logs deploy/$rel-recorder --tail 3 2>&1 | tr '
' ' ')"
k exec deploy/$rel-recorder -- sh -c 'ls /var/recordings/recording-*.mp4' >/dev/null 2>&1 \
  && ok "the recording in progress is on the recorder's volume" || bad "recording not on the recorder's volume"
sleep 20
k delete pod publisher --wait=true >/dev/null
wait_segments 1 && ok "ending the live delivered a segment to the organizer" \
  || bad "no segment (recorder: $(k logs deploy/$rel-recorder --tail 3 2>&1 | tr '
' ' '); backend: $(k logs deploy/$rel-backend -c backend --tail 3 2>&1 | tr '
' ' '))"
[ -n "${segment:-}" ] && segment_plays 10 && ok "recorded segment plays, with video and audio" || bad "recorded segment not playable"
arm_track false && ok "track disarmed" || bad "disarming refused"
# A live for the drain below.
k run publisher --image="$ffmpeg_image" --restart=Never --command -- ffmpeg -loglevel error -re \
  -f lavfi -i testsrc=size=640x360:rate=30 -f lavfi -i sine=frequency=440 -t 600 \
  -c:v libx264 -profile:v baseline -tune zerolatency -pix_fmt yuv420p -g 30 -c:a libopus -ar 48000 -ac 2 \
  -f whip "http://$rel-sfu-controlplane:8090/whip?room_id=$track&key=$key" >/dev/null
for _ in $(seq 60); do live && break; sleep 2; done

echo "[SFU worker drain]"
k delete pod $rel-sfu-worker-0 --wait=false >/dev/null
sleep 15
[ -n "$(k get pod $rel-sfu-worker-0 -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null)" ] && live \
  && ok "a stopping worker keeps its live running" || bad "worker stopped with a live on it"
drain_log=$(k logs $rel-sfu-worker-0 2>&1 | grep 'DRAIN')
grep -qE 'DRAIN.*waiting for [1-9][0-9]* live' <<<"$drain_log" && ok "it drains: no new lives, waits for the current one" \
  || bad "no drain in the worker log: $(tr '\n' ' ' <<<"$drain_log")"
k delete pod publisher --wait=false >/dev/null
k wait --for=delete pod/$rel-sfu-worker-0 --timeout=120s >/dev/null 2>&1; sleep 5
k rollout status statefulset/$rel-sfu-worker --timeout=3m >/dev/null 2>&1 \
  && ok "worker stopped once its live ended, and came back" || bad "worker did not stop after its live"

echo "[backup and restore]"
count() { k exec "$1" -- psql -U postgres -d "$2" -Atc "select count(*) from $3" 2>/dev/null | tr -d '[:space:]'; }
src_videos=$(count statefulset/$rel-postgresql ochocast video_entity)
src_recordings=$(count statefulset/$rel-postgresql ochocast recording_entity)
src_users=$(count statefulset/$rel-postgresql keycloak user_entity)
k create job --from=cronjob/$rel-postgresql-backup backup-now >/dev/null
k wait --for=condition=complete job/backup-now --timeout=5m >/dev/null 2>&1 && ok "backup job completed" || bad "backup job: $(k logs job/backup-now --all-containers 2>&1 | tail -3)"
dump=$(k logs job/backup-now -c upload 2>/dev/null | grep -o 'ochocast-[0-9TZ]*\.sql\.gz' | tail -1)
[ -n "$dump" ] && ok "dump stored in the backups bucket ($dump)" || bad "no dump in the bucket"
k run restore --image="$(sed -n 's/^    image: \(postgres:.*\)$/\1/p' charts/ochocast/values.yaml | head -1)" --env=POSTGRES_PASSWORD=restore >/dev/null
k wait --for=condition=ready pod/restore --timeout=3m >/dev/null 2>&1; sleep 5
k exec deploy/s3 -- wget -qO- "http://127.0.0.1:8888/buckets/ochocast-backups/postgresql/$dump" 2>/dev/null \
  | k exec -i restore -- sh -c 'gunzip | psql -q -U postgres >/dev/null 2>&1'
n=$(count restore ochocast video_entity); r=$(count restore ochocast recording_entity); users=$(count restore keycloak user_entity)
[ "${src_videos:-0}" -ge 1 ] && [ "${src_recordings:-0}" -ge 1 ] && [ "${src_users:-0}" -ge 1 ] \
  && [ "$n" = "$src_videos" ] && [ "$r" = "$src_recordings" ] && [ "$users" = "$src_users" ] \
  && ok "dump restores on an empty server: $n videos, $r recordings, $users Keycloak users" \
  || bad "restore incomplete (videos ${n:-none}/$src_videos, recordings ${r:-none}/$src_recordings, users ${users:-none}/$src_users)"
k delete pod restore --wait=false >/dev/null

echo "[upgrade + restart]"
renew_token
pw=$(secret $rel-postgresql password); rec_secret=$(secret $rel-recording secret); hook_secret=$(secret $rel-sfu-webhook secret)
helm upgrade $rel charts/ochocast -n $ns --reset-then-reuse-values --wait --timeout 5m >/dev/null 2>&1 \
  && k rollout restart deploy/$rel-backend >/dev/null && k rollout status deploy/$rel-backend --timeout=5m >/dev/null \
  && ok "helm upgrade and backend restart" || bad "upgrade or restart"
[ "$(secret $rel-postgresql password)" = "$pw" ] && ok "generated database password kept" || bad "database password changed"
[ -n "$rec_secret" ] && [ -n "$hook_secret" ] && [ "$(secret $rel-recording secret)" = "$rec_secret" ] && [ "$(secret $rel-sfu-webhook secret)" = "$hook_secret" ] \
  && ok "generated recording and webhook secrets kept" || bad "recording or webhook secret changed"
newest=$(k get pod -l app.kubernetes.io/instance=$rel,app.kubernetes.io/component=backend --sort-by=.metadata.creationTimestamp -o name | tail -1)
migrate_log=$(k logs "$newest" -c db-migrate 2>&1)
grep -q "already initialised" <<<"$migrate_log" && ok "bootstrap skipped on a used database" \
  || bad "bootstrap ran again ($newest): $(tail -5 <<<"$migrate_log" | tr '\n' ' ')"
# Access tokens last 5 minutes: the upgrade takes longer. The session survives it (Keycloak cluster).
renew_token
[ -n "$token" ] && ok "sign-in session survives the upgrade" || bad "session lost in the upgrade"
code=$(curl_ -o "$tmp/after" -w '%{http_code}' -H "Authorization: Bearer $token" $base/api/users/login)
[ "$code" = 200 ] && ok "API still accepts the token after the restart" || bad "API after restart: $code $(head -c 200 "$tmp/after")"

echo "[network policies, enforced by k3s]"
# The backend reaches Keycloak and S3 by their public URLs, back through the ingress controller (as
# browsers need those URLs for signed uploads). Ports written in URLs are covered by tests/chart.sh.
helm upgrade $rel charts/ochocast -n $ns --reset-then-reuse-values --wait --timeout 5m \
  --set networkPolicy.enabled=true --set networkPolicy.ingressControllerNamespace=kube-system >/dev/null 2>&1 \
  && ok "every pod ready with policies on (Keycloak and S3 through the ingress)" || bad "a pod blocked by the policies"
helm test $rel -n $ns >/dev/null 2>&1 && ok "helm test passes the default-deny policies" || bad "helm test blocked"
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/)" = 200 ] && ok "ingress controller still reaches the frontend" || bad "frontend blocked"
renew_token
[ "$(upload)" = ready ] && ok "video upload works with policies on (backend to S3)" || bad "video upload blocked by the policies"
# The worker uses the node's network: it reaches the backend through the ingress, as policies allow.
renew_token
arm_track true && ok "track armed again" || bad "arming refused with policies on"
open_live_room
k delete pod publisher --ignore-not-found --wait=true >/dev/null
k run publisher --image="$ffmpeg_image" --restart=Never --command -- ffmpeg -loglevel error -re \
  -f lavfi -i testsrc=size=640x360:rate=30 -f lavfi -i sine=frequency=440 -t 600 \
  -c:v libx264 -profile:v baseline -tune zerolatency -pix_fmt yuv420p -g 30 -c:a libopus -ar 48000 -ac 2 \
  -f whip "http://$rel-sfu-controlplane:8090/whip?room_id=$track&key=$key" >/dev/null
wait_recording && ok "with policies on, the live started the recorder (worker to backend through the ingress)" \
  || bad "not recording with policies on: $(recording_state); worker: $(k logs $rel-sfu-worker-0 --tail 20 2>&1 | grep LIVE-EVENT | tr '\n' ' ')"
sleep 15
k delete pod publisher --wait=true >/dev/null
wait_segments 2 && segment_plays 5 && ok "with policies on, the segment reaches the organizer and plays" || bad "no second segment with policies on"
k delete job backup-now >/dev/null
k create job --from=cronjob/$rel-postgresql-backup backup-policies >/dev/null
k wait --for=condition=complete job/backup-policies --timeout=5m >/dev/null 2>&1 && ok "backup works with policies on" || bad "backup blocked by the policies"
k run intruder --image=busybox:1.36 --restart=Never --command -- nc -z -w 5 $rel-backend 80 >/dev/null
k wait pod/intruder --for=jsonpath='{.status.phase}'=Failed --timeout=60s >/dev/null 2>&1 \
  && ok "a pod outside the release cannot reach the backend" || bad "policies not enforced"

echo
[ "$fails" -eq 0 ] && echo "all k3d tests passed" || { echo "$fails k3d test(s) failed"; exit 1; }

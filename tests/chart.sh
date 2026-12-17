#!/usr/bin/env bash
# Chart contract tests: every example renders, every broken configuration is refused with a clear message.
# Usage: tests/chart.sh   (needs helm)
set -uo pipefail
. "$(dirname "$0")/lib.sh"
cd "$(dirname "$0")/../charts/ochocast"

echo "[lint and render examples]"
for f in examples/*.yaml; do
  if helm lint . -f "$f" >/dev/null 2>&1 && out=$(helm template t . -f "$f" 2>&1); then
    ok "$f"
  else
    bad "$f"; echo "$out" | tail -3
  fi
done

echo "[routes]"
out=$(helm template t . -f examples/values-minimal.yaml)
grep -q 'path: /socket.io' <<<"$out" && ok "chat is routed to the backend" || bad "no /socket.io route"
grep -q 'kind: StatefulSet' <<<"$out" && ok "bundled PostgreSQL rendered" || bad "bundled PostgreSQL missing"
out=$(helm template t . -f examples/values-external.yaml)
grep -q 'kind: StatefulSet' <<<"$out" && bad "external mode still renders PostgreSQL" || ok "external mode has no PostgreSQL pod"
grep -q 'kind: NetworkPolicy' <<<"$out" && ok "network policies rendered when enabled" || bad "network policies missing"
grep -q 'name: t-ochocast-within-release' <<<"$out" \
  && ok "network policies let the release's pods (and helm test) talk to each other" || bad "no within-release policy"
n=$(helm template t . -f examples/values-scaleway.yaml --set postgresql.mode=bundled --set nodeSelector.pool=x | grep -c 'pool: x')
[ "$n" = 12 ] && ok "nodeSelector reaches all 12 workloads (backup job, transcoding, montages and transcription included)" || bad "nodeSelector reaches $n of 12 workloads"
helm template t . -f examples/values-minimal.yaml | contains 'proxy-body-size: 16m' \
  && ok "upload thumbnails and subtitles allowed by default" || bad "default ingress refuses bodies over 1 MB"
helm template t . -f examples/values-scaleway.yaml --set ingress.tls.sfuSecretName=sfu-cert | contains 'secretName: sfu-cert' \
  && ok "SFU certificate Secret name can be set" || bad "ingress.tls.sfuSecretName ignored"

grep -A1 'name: UPLOAD_CHECKSUM_MODE' <<<"$out" | grep -q 'value: "sha256"' && ok "upload parts checked by SHA-256 by default" || bad "UPLOAD_CHECKSUM_MODE missing"
helm template t . -f examples/values-minimal.yaml --set objectStorage.partChecksum=etag | grep -A1 'name: UPLOAD_CHECKSUM_MODE' | contains 'value: "etag"' \
  && ok "ETag part checks for S3 services without SHA-256" || bad "objectStorage.partChecksum ignored"
grep -q 'port: 8080' <<<"$out" && ok "egress opens the recorder port from its URL" || bad "egress blocks the recorder on :8080"
grep -q 'name: db-migrate' <<<"$out" && grep -q 'command: \["node", "dist/main.js"\]' <<<"$out" \
  && ok "migrations in an init container under a lock, not at backend start" || bad "db-migrate missing"
for f in db-bootstrap.sh db-replay.js db-repair.js db-search-schema.js; do
  cmp -s "files/$f" "../../compose/backend/$f" && ok "chart and compose use the same $f" || bad "$f copies differ"
  grep -q "/$f:ro" ../../compose/docker-compose.yml && ok "compose mounts $f" || bad "compose does not mount $f"
  grep -q "  $f: |" <<<"$out" && ok "the chart ships $f" || bad "$f missing from the chart's db-scripts"
done
cmp -s files/ochocast-realm.json ../../compose/keycloak/ochocast-realm.json && ok "chart and compose import the same realm" || bad "ochocast-realm.json copies differ"
cmp -s files/queue-relay.py ../../compose/media/queue-relay.py && ok "chart and compose (media.yml) use the same queue-relay.py" || bad "queue-relay.py copies differ"
# Compose's queue keeps the chart's settings, and its backend waits longer than the queue may still deliver.
bq=$(helm template t . -f examples/values-onprem.yaml | awk 'BEGIN{RS="\n---\n"} /kind: ConfigMap/ && /elasticmq/')
receives=$(sed -n 's/^ *maxReceiveCount = \([0-9]*\)$/\1/p' <<<"$bq" | head -1)
visibility=$(sed -n 's/^ *defaultVisibilityTimeout = \([0-9]*\) seconds$/\1/p' <<<"$bq" | head -1)
[ -n "$receives" ] && [ -n "$visibility" ] \
  && [ "$(grep -c "maxReceiveCount = $receives$" ../../compose/media/elasticmq.conf)" = 3 ] \
  && [ "$(grep -c "defaultVisibilityTimeout = $visibility seconds" ../../compose/media/elasticmq.conf)" = 3 ] \
  && [ "$(sed -n 's/^ *TRANSCODING_REDISPATCH_AFTER_SECONDS: "\([0-9]*\)"$/\1/p' ../../compose/media.yml)" -gt $((receives * visibility)) ] \
  && [ "$(sed -n 's/^ *VIDEO_EDIT_RENDER_STALE_SECONDS: "\([0-9]*\)"$/\1/p' ../../compose/media.yml)" -gt $((receives * visibility)) ] \
  && ok "compose queue settings match the chart; redispatch after the last delivery" || bad "compose queue settings differ from the chart"

echo "[bundled Keycloak and recorder]"
out=$(helm template t . -f examples/values-minimal.yaml)
grep -q 'name: t-ochocast-keycloak$' <<<"$out" && ok "Keycloak runs in the release by default" || bad "no bundled Keycloak"
grep -q 'path: /auth/realms/ochocast$' <<<"$out" && ! grep -qE 'path: /auth(/admin|/realms/master)?$' <<<"$out" \
  && ok "only the ochocast realm is public, not the admin console" || bad "Keycloak routes wrong"
grep -A1 'name: AUTH_SERVER_URL' <<<"$out" | grep -q 'value: "https://live.example.org/auth"' \
  && ok "backend uses the bundled Keycloak's public URL" || bad "backend AUTH_SERVER_URL"
[ "$(grep -A2 '^kind: Secret' <<<"$out" | grep -cE '^  name: t-ochocast-(oidc|keycloak)$')" = 2 ] && ok "client and admin secrets generated" || bad "generated secrets missing"
grep -q 'recorder\|directAccessGrantsEnabled": true' files/ochocast-realm.json \
  && bad "realm still has a recorder user or the password grant" || ok "no recorder user and no password grant in the realm"
out=$(helm template t . -f examples/values-onprem.yaml)
grep -q 'KC_RECORDER_PASSWORD\|recorderPassword' <<<"$out" && bad "Keycloak still given a recorder password" || ok "Keycloak has no recorder password"

echo "[recording: one shared recorder, sfu.mode=kubernetes]"
workload() { awk -v k="$2" -v n="$3" 'BEGIN{RS="\n---\n"} $0 ~ "(^|\n)kind: "k"\n" && $0 ~ "\n  name: "n"\n"' <<<"$1"; }
envs() { grep -E '^ *- name: [A-Z_]+|^ *- \{ name: [A-Z_]+' <<<"$1" | sed -E 's/.*name: ([A-Z_]+).*/\1/' | sort -u; }
rec=$(workload "$out" Deployment t-ochocast-recorder); be=$(workload "$out" Deployment t-ochocast-backend)
worker=$(workload "$out" StatefulSet t-ochocast-sfu-worker); cp=$(workload "$out" Deployment t-ochocast-sfu-controlplane)
for e in RECORDING_SHARED_SECRET BACKEND_PUBLIC_URL CONTROL_PLANE_URL SFU_CONTROL_TOKEN TMPDIR; do
  envs "$rec" | grep -qx "$e" && ok "recorder has $e" || bad "recorder lacks $e"
done
envs "$rec" | grep -E 'KEYCLOAK|RECORDING_USER|RECORDER_SFU_URL' && bad "recorder keeps Keycloak settings or a fixed SFU" || ok "recorder has no Keycloak settings and no RECORDER_SFU_URL"
grep -A1 'name: BACKEND_PUBLIC_URL' <<<"$rec" | grep -q 'value: "http://t-ochocast-backend"' && ok "recorder uploads inside the cluster" || bad "recorder BACKEND_PUBLIC_URL"
grep -A1 'name: TMPDIR' <<<"$rec" | grep -q 'value: /var/recordings' && grep -q 'mountPath: /var/recordings' <<<"$rec" \
  && ok "recordings are written on the recorder's volume" || bad "recordings outside the recorder's volume"
grep -q 'terminationGracePeriodSeconds: 630' <<<"$rec" && ok "recorder gets the time to finish its uploads" || bad "recorder killed during its uploads"
for e in RECORDING_SHARED_SECRET SFU_WEBHOOK_SECRET RECORDING_UPLOAD_DIR RECORDING_VM_URL; do
  envs "$be" | grep -qx "$e" && ok "backend has $e" || bad "backend lacks $e"
done
grep -A1 'name: RECORDING_VM_URL' <<<"$be" | grep -q 'value: "http://t-ochocast-recorder:8080"' \
  && ok "backend calls the release's recorder" || bad "RECORDING_VM_URL not set to the recorder"
grep -q 'sizeLimit: 20Gi' <<<"$be" && grep -q 'mountPath: /var/tmp/recordings' <<<"$be" && grep -A1 'name: RECORDING_UPLOAD_DIR' <<<"$be" | grep -q 'value: /var/tmp/recordings' \
  && ok "segments land on their own sized scratch disk (the root filesystem is read-only)" || bad "no scratch disk for segments"
for e in SFU_WEBHOOK_SECRET BACKEND_URL; do envs "$worker" | grep -qx "$e" && ok "workers have $e" || bad "workers lack $e"; done
envs "$worker" | grep -qx RECORDING_SHARED_SECRET && bad "workers given the recording secret" || ok "workers do not get the recording secret"
grep -A1 'name: BACKEND_URL' <<<"$worker" | grep -q 'value: "https://ochocast.192.0.2.10.nip.io:8443"' \
  && ok "workers reach the backend on the public URL, through the ingress" || bad "workers' BACKEND_URL"
envs "$cp" | grep -E 'SFU_RECORDER_IMAGE_TAG|RECORDING_SHARED_SECRET|BACKEND_URL|SFU_WEBHOOK_SECRET' && bad "control plane has worker VM settings in kubernetes mode" || ok "control plane needs no recording settings in kubernetes mode"
grep -q 'name: t-ochocast-recording$' <<<"$out" && grep -q 'name: t-ochocast-sfu-webhook$' <<<"$out" && ok "recording and webhook secrets generated" || bad "recording or webhook Secret missing"
helm template t . -f examples/values-onprem.yaml --set sfu.kubernetes.backendUrl=http://t-ochocast-backend.ns.svc | grep -A1 'name: BACKEND_URL' | contains 'value: "http://t-ochocast-backend.ns.svc"' \
  && ok "the workers' backend URL can be set" || bad "sfu.kubernetes.backendUrl ignored"
grep -q 'TURN_' <<<"$out" && bad "TURN settings without sfu.turn" || ok "no TURN relay unless asked"
turn=(--set 'sfu.turn.urls={turn:turn.example.org:3478?transport=udp,turns:turn.example.org:5349}' --set sfu.turn.existingSecret=turn)
worker=$(workload "$(helm template t . -f examples/values-onprem.yaml "${turn[@]}")" StatefulSet t-ochocast-sfu-worker)
grep -A1 'name: TURN_SERVER' <<<"$worker" | grep -q 'value: "turn:turn.example.org:3478?transport=udp,turns:turn.example.org:5349"' \
  && grep -A4 'name: TURN_PASSWORD' <<<"$worker" | grep -q 'key: password' && grep -A4 'name: TURN_USERNAME' <<<"$worker" | grep -q 'name: turn' \
  && ok "SFU worker pods get the TURN relay (sfu.turn)" || bad "sfu.turn ignored in kubernetes mode"

echo "[recording: a recorder on each worker, sfu.mode=scaleway]"
out=$(helm template t . -f examples/values-scaleway.yaml)
cp=$(workload "$out" Deployment t-ochocast-sfu-controlplane); be=$(workload "$out" Deployment t-ochocast-backend)
envs "$(workload "$(helm template t . -f examples/values-scaleway.yaml "${turn[@]}")" Deployment t-ochocast-sfu-controlplane)" | grep -c '^TURN_' | grep -qx 3 \
  && ok "the control plane copies sfu.turn to worker VMs" || bad "sfu.turn ignored in scaleway mode"
for e in SFU_RECORDER_IMAGE_TAG SFU_RECORDER_PORT RECORDING_SHARED_SECRET SFU_WEBHOOK_SECRET BACKEND_URL; do
  envs "$cp" | grep -qx "$e" && ok "control plane has $e" || bad "control plane lacks $e"
done
grep -A1 'name: BACKEND_URL' <<<"$cp" | grep -q 'value: "https://live.example.org"' && ok "worker VMs reach the backend on the public URL" || bad "control plane BACKEND_URL"
grep -A1 'name: SFU_RECORDER_IMAGE_TAG' <<<"$cp" | grep -q 'value: "sha-0123456789ab"' && ok "worker recorders use the release's image tag" || bad "SFU_RECORDER_IMAGE_TAG"
workload "$out" Deployment t-ochocast-recorder | grep -q . && bad "shared recorder pod rendered in scaleway mode" || ok "no shared recorder pod in scaleway mode"
grep -q 'name: t-ochocast-recorder$' <<<"$out" && bad "recorder objects rendered in scaleway mode" || ok "no recorder volume or Service in scaleway mode"
envs "$be" | grep -qx RECORDING_VM_URL && bad "backend has a fixed recorder in scaleway mode" || ok "the control plane names each live's recorder"
for e in RECORDING_SHARED_SECRET SFU_WEBHOOK_SECRET RECORDING_UPLOAD_DIR; do envs "$be" | grep -qx "$e" && ok "backend has $e" || bad "backend lacks $e"; done
seg=$(workload "$out" Ingress t-ochocast-recording-segments)
grep -q 'path: /api/recordings/segments' <<<"$seg" && grep -q 'proxy-body-size: 8200m' <<<"$seg" && grep -q 'proxy-request-buffering: "off"' <<<"$seg" && ! grep -q 'cert-manager.io' <<<"$seg" \
  && ok "worker VMs can upload 8 GB segments through the ingress, on that route only" || bad "segment route missing or too small"
workload "$out" Ingress t-ochocast | grep -q 'proxy-body-size: 16m' && ok "the rest of the API keeps its body limit" || bad "API body limit changed"
out=$(helm template t . -f examples/values-scaleway.yaml --set networkPolicy.enabled=true)
grep -q 'port: 8083' <<<"$out" && grep -q 'port: 8090 }' <<<"$out" && ok "network policies let the backend and control plane reach worker VMs" || bad "worker VM ports blocked by the policies"
out=$(helm template t . -f examples/values-scaleway.yaml --set recorder.enabled=false)
envs "$(workload "$out" Deployment t-ochocast-sfu-controlplane)" | grep -E 'SFU_RECORDER_IMAGE_TAG|RECORDING_SHARED_SECRET|BACKEND_URL|SFU_WEBHOOK_SECRET' && bad "recording settings without a recorder" || ok "no recording settings without a recorder"
grep -q 'name: t-ochocast-recording$\|recording-segments\|recording-uploads' <<<"$out" && bad "recording objects without a recorder" || ok "no recording Secret, route or scratch disk without a recorder"
out=$(helm template t . -f examples/values-external.yaml)
envs "$(workload "$out" Deployment t-ochocast-backend)" | grep -qx SFU_WEBHOOK_SECRET && grep -q 'name: sfu-webhook' <<<"$out" && grep -q 'name: recording-shared' <<<"$out" \
  && ok "external SFU and recorder use the Secrets given" || bad "external recording Secrets"

app=$(sed -n 's/^appVersion: "\(.*\)"$/\1/p' Chart.yaml)
out=$(helm template t . -f examples/values-scaleway.yaml --set image.tag= --set image.registry=r.example)
n=$(grep -oE "image: \"r.example/[a-z-]+:$app\"" <<<"$out" | sort -u | wc -l | tr -d ' ')
[ "$n" = 5 ] && grep -A1 'name: SFU_IMAGE_TAG' <<<"$out" | grep -q "value: \"$app\"" && grep -A1 'name: SFU_RECORDER_IMAGE_TAG' <<<"$out" | grep -q "value: \"$app\"" \
  && ok "default image tag is the tested app version ($app), worker VMs included" || bad "default tag reaches $n of 5 images, or not the worker VMs"
[ "$app" = "contract-$(sed -n 's/^contract = \([0-9][0-9]*\)$/\1/p' ../../contract/ochocast.toml)" ] \
  && ok "appVersion is the contract's moving tag ($app)" || bad "appVersion $app does not match contract/ochocast.toml"
out=$(helm template t . -f examples/values-onprem.yaml --set image.tag=)
n=$(grep -cE 'image: .*:contract-[0-9]+"' <<<"$out")
[ "$n" -gt 0 ] && [ "$(grep -A1 -E 'image: .*:contract-[0-9]+"' <<<"$out" | grep -c 'imagePullPolicy: Always')" = "$n" ] \
  && ok "the moving tag is always pulled ($n containers)" || bad "contract-<N> images not pulled Always"
helm template t . -f examples/values-scaleway.yaml | contains 'imagePullPolicy: Always' && bad "a pinned sha- tag is pulled Always" || ok "a pinned tag is pulled once"
n=$(helm template t . -f examples/values-onprem.yaml --set image.tag= --set image.registry=r.example | grep -oE "image: \"r.example/[a-z-]+:$app\"" | sort -u | wc -l | tr -d ' ')
[ "$n" = 7 ] && ok "default tag reaches all 7 images in kubernetes mode" || bad "default tag reaches $n of 7 images in kubernetes mode"

echo "[on-premises: SFU workers in the cluster, public port, private CA]"
out=$(helm template t . -f examples/values-onprem.yaml)
grep -q 'name: t-ochocast-sfu-worker$' <<<"$out" && grep -q 'hostNetwork: true' <<<"$out" \
  && ok "SFU workers run in the cluster on the node's network" || bad "no SFU worker StatefulSet"
[ "$(grep -c 'kind: HorizontalPodAutoscaler' <<<"$out")" = 2 ] && ok "SFU workers and frontend autoscaled" || bad "autoscalers missing"
grep -A2 'kind: StatefulSet' <<<"$out" | grep -q 'name: t-ochocast-sfu-worker' && ! grep -A12 'name: t-ochocast-sfu-worker$' <<<"$out" | grep -q '^  replicas:' \
  && ok "the autoscaler owns the worker count" || bad "worker StatefulSet sets replicas"
! grep -q 'SCW_\|credentialsSecret\|secretRef:$' <<<"$(grep -A60 'name: t-ochocast-sfu-controlplane$' <<<"$out")" \
  && ok "control plane runs without Scaleway credentials" || bad "kubernetes mode still wired to Scaleway"
grep -A1 'name: REACT_APP_API_URL' <<<"$out" | grep -q 'value: "https://ochocast.192.0.2.10.nip.io"$' \
  && grep -A1 'name: REACT_APP_API_PORT' <<<"$out" | grep -q 'value: "8443"' \
  && ok "frontend gets the host and the port apart" || bad "frontend API URL or port"
grep -A1 'name: AUTH_SERVER_URL' <<<"$out" | grep -q 'value: "https://ochocast.192.0.2.10.nip.io:8443/auth"' \
  && grep -q 'name: KC_HOSTNAME, value: "https://ochocast.192.0.2.10.nip.io:8443/auth"' <<<"$out" \
  && ok "public port written in the Keycloak URLs" || bad "public port missing from Keycloak URLs"
grep -A1 'name: REACT_APP_SFU_CONTROL_PLANE_URL' <<<"$out" | grep -q 'value: "https://sfu.ochocast.192.0.2.10.nip.io:8443"' \
  && ok "SFU control plane URL has the public port" || bad "SFU URL"
[ "$(grep -c 'name: NODE_EXTRA_CA_CERTS' <<<"$out")" = 8 ] && grep -q 'name: SSL_CERT_FILE' <<<"$out" \
  && ok "backend, recorder, SFU workers, backup, transcoding workers, transcription worker and its recovery job trust the private CA" || bad "private CA not trusted"
helm template t . -f examples/values-minimal.yaml | contains 'NODE_EXTRA_CA_CERTS\|kind: HorizontalPodAutoscaler' \
  && bad "CA or autoscaler rendered without being asked" || ok "no CA and no autoscaler by default"
helm template t . -f examples/values-onprem.yaml --set networkPolicy.enabled=true | contains 'name: t-ochocast-sfu-workers$' \
  && ok "network policies let the control plane and its workers talk" || bad "SFU worker policy missing"

echo "[production hardening]"
out=$(helm template t . -f examples/values-onprem.yaml)
sfu_ing=$(awk '/^kind: Ingress/{i++} i==2' <<<"$out")
grep -q 'path: /whip$' <<<"$sfu_ing" && grep -q 'path: /viewer$' <<<"$sfu_ing" \
  && ! grep -qE 'path: /(control|room/create|room/exists|room/status|recorder|metrics)?$' <<<"$sfu_ing" \
  && ok "SFU ingress publishes only what streamers and viewers use" || bad "SFU ingress exposes the internal API"
helm template t . -f examples/values-scaleway.yaml | contains 'path: /control/register_sfu' \
  && ok "scaleway mode lets worker VMs register (token-protected)" || bad "scaleway workers cannot register"
[ "$(grep -c 'name: SFU_CONTROL_TOKEN' <<<"$out")" = 4 ] \
  && ok "control plane, workers, backend and recorder share the SFU control token" || bad "SFU control token not everywhere"
grep -q 'name: t-ochocast-sfu-control$' <<<"$out" && ok "SFU control token generated" || bad "SFU control token Secret missing"
grep -A1 'name: CONTROL_PLANE_URL' <<<"$out" | grep -q 'value: "http://t-ochocast-sfu-controlplane:8090"' \
  && [ "$(grep -A1 'name: CONTROL_PLANE_URL' <<<"$out" | grep -c 'value: "http://t-ochocast-sfu-controlplane:8090"')" = 2 ] \
  && ok "backend and recorder reach the control plane inside the cluster" || bad "backend or recorder uses the public control plane URL"
grep -q 'terminationGracePeriodSeconds: 7230' <<<"$out" && grep -q 'name: DRAIN_TIMEOUT' <<<"$out" \
  && ok "SFU workers drain their lives before stopping" || bad "SFU workers stop without draining"
dropped=$(grep -c 'drop: \[ALL\]' <<<"$out")
[ "$dropped" -ge 9 ] && ok "$dropped containers drop every Linux capability" || bad "only $dropped containers drop capabilities"
[ "$(grep -c 'allowPrivilegeEscalation: true\|privileged: true' <<<"$out")" = 0 ] && ok "no privileged container" || bad "privileged container rendered"
[ "$(grep -c 'automountServiceAccountToken: false' <<<"$out")" -ge 8 ] && ok "no pod mounts a Kubernetes token" || bad "a pod mounts a Kubernetes token"
helm template t . -f examples/values-onprem.yaml --set securityContext.enabled=false | contains 'drop: \[ALL\]' \
  && bad "securityContext.enabled=false ignored" || ok "hardening can be turned off for platforms that assign users"
out=$(helm template t . -f examples/values-minimal.yaml)
grep -q 'kind: CronJob' <<<"$out" && grep -q 'pg_dumpall' <<<"$out" && ok "bundled database backed up to S3 by default" || bad "no backup CronJob"
helm template t . -f examples/values-external.yaml | contains 'kind: CronJob' && bad "backup job with an external database" || ok "no backup job with an external database"
grep -q 'CREATE ROLE ochocast LOGIN' <<<"$out" && grep -q 'name: POSTGRES_USER, value: "postgres"' <<<"$out" \
  && ok "application database user is not the superuser" || bad "application runs as the database superuser"
grep -q 'jdbc:postgresql://t-ochocast-postgresql:5432/keycloak"' <<<"$out" && ! grep -q 'KC_DB_SCHEMA' <<<"$out" \
  && ok "bundled Keycloak has its own database and user" || bad "Keycloak shares the application database"
helm template t . -f examples/values-minimal.yaml --set oidc.bundled.database.dedicated=false | contains 'KC_DB_SCHEMA, value: keycloak' \
  && ok "releases from chart 0.2 keep Keycloak in the application database" || bad "legacy Keycloak layout lost"
grep -q 'name: KEYCLOAK_REGISTRATION_ALLOWED, value: "false"' <<<"$out" && ok "self sign-up off by default" || bad "self sign-up open by default"
legacy=$(helm template t . -f examples/values-minimal.yaml --set postgresql.bundled.superuser=ochocast --set oidc.bundled.database.dedicated=false)
grep -q 'name: POSTGRES_USER, value: "ochocast"' <<<"$legacy" && ! grep -q 'postgresPassword\|keycloakPassword\|CREATE ROLE' <<<"$legacy" \
  && grep -A2 'name: PGDATABASE, value: "ochocast"' <<<"$legacy" | grep -q 'key: password' \
  && ok "chart 0.2 databases upgrade in place (superuser and Keycloak layout kept, backups as that user)" || bad "legacy database layout"
grep -A1 'readinessProbe:' <<<"$out" | grep -q 'path: /api/health' \
  && ok "backend readiness checks /api/health" || bad "backend probes only the port"
out=$(helm template t . -f examples/values-minimal.yaml --set redis.mode=bundled --set backend.replicas=3 --set frontend.replicas=2 --set oidc.bundled.replicas=2)
[ "$(grep -c 'kind: PodDisruptionBudget' <<<"$out")" = 3 ] && ok "disruption budgets for every replicated component" || bad "disruption budgets missing"
grep -A1 'name: REDIS_URL' <<<"$out" | grep -q 'redis://t-ochocast-redis:6379' && ok "backend replicas share the chat through Redis" || bad "REDIS_URL missing"
grep -q 'topologySpreadConstraints' <<<"$out" && ok "replicas spread over nodes" || bad "no topology spread"
helm template t . -f examples/values-minimal.yaml | contains 'kind: PodDisruptionBudget' \
  && bad "a disruption budget blocks drains of a single replica" || ok "no disruption budget for single replicas"
out=$(helm template t . -f examples/values-scaleway.yaml --set postgresql.mode=bundled --set metrics.serviceMonitor.enabled=true --set metrics.prometheusRule.enabled=true)
[ "$(grep -c 'kind: ServiceMonitor' <<<"$out")" = 2 ] && grep -q 'alert: OchocastBackupLate' <<<"$out" && grep -q 'alert: OchocastComponentDown' <<<"$out" \
  && ok "ServiceMonitors and alert rules rendered" || bad "monitoring objects missing"
helm template t . -f examples/values-minimal.yaml | contains 'monitoring.coreos.com' && bad "monitoring objects without the CRDs" || ok "no Prometheus objects unless asked"
out=$(helm template t . -f examples/values-onprem.yaml --set metrics.serviceMonitor.enabled=true --set metrics.prometheusRule.enabled=true --set networkPolicy.enabled=true)
grep -q 'port: relay-metrics' <<<"$(workload "$out" PodMonitor t-ochocast-queue-relay)" \
  && [ "$(grep -c '{ name: relay-metrics, containerPort: 9100 }' <<<"$out")" = 3 ] \
  && [ "$(grep -A1 'name: METRICS_PORT' <<<"$out" | grep -c 'value: "9100"')" = 3 ] \
  && grep -A1 'name: DEAD_LETTER_QUEUE_URL' <<<"$out" | grep -q 'value: "https://t-ochocast-queue:8443/000000000000/merge-dead"' \
  && grep -A1 'name: DEAD_LETTER_QUEUE_URL' <<<"$out" | grep -q 'value: "https://t-ochocast-queue:8443/000000000000/render-dead"' \
  && ok "queue relays serve metrics (PodMonitor), the bundled dead-letter queues watched" || bad "queue relay metrics"
grep -q 'alert: OchocastJobsDeadLettered' <<<"$out" && grep -q 'alert: OchocastQueueRelayErrors' <<<"$out" \
  && grep -q 'kind="dead_letter"' <<<"$out" && ok "alerts on dead-lettered jobs and relay errors" || bad "job alerts missing"
workload "$out" NetworkPolicy t-ochocast-queue-relay-metrics | grep -q 'port: 9100 }' \
  && ok "network policies let Prometheus reach the relays' metrics port only" || bad "relay metrics blocked by the policies"
helm template t . -f examples/values-minimal.yaml --set metrics.prometheusRule.enabled=true | contains 'OchocastJobsDeadLettered' \
  && bad "job alerts without transcoding" || ok "no job alerts without transcoding"
out=$(helm template t . -f examples/values-scaleway.yaml --set transcoding.queue.external.transcodeDeadLetterQueueUrl=https://sqs.example.org/p/transcode-dead)
[ "$(grep -A1 'name: DEAD_LETTER_QUEUE_URL' <<<"$out" | grep -c 'value: "https://sqs.example.org/p/transcode-dead"')" = 1 ] \
  && ok "external dead-letter queue watched when its URL is given" || bad "transcodeDeadLetterQueueUrl ignored"

# The value files Argo CD gives an environment (applications.yaml), in its order.
envfiles() { # envfiles <staging|production>
  local app
  app=$(awk -v n="name: ochocast-$1" 'BEGIN{RS="\n---\n"} $0 ~ "\n  " n "\n"' ../../infra/scaleway/gitops/applications.yaml)
  sed -n 's|^        - \.\./\.\./\(infra/scaleway/gitops/environments/.*\.yaml\)$|-f ../../\1|p' <<<"$app"
}
for e in staging production; do
  out=$(helm template t . $(envfiles $e) 2>&1) \
    && ! grep -q 'helm.sh/resource-policy: keep' <<<"$out" \
    && ok "$e GitOps values render with no generated Secret (Argo CD)" || bad "$e GitOps values"
done

echo "[manifest structure]"
# helm template does not validate fields against the Kubernetes schema; the API server does, and
# refuses the whole release. Every container's ports and env entries must have their own shape.
shape='
import sys, yaml
bad = []
for doc in yaml.safe_load_all(sys.stdin):
    if not doc: continue
    spec = doc.get("spec", {})
    pod = spec.get("jobTemplate", {}).get("spec", spec).get("template", {}).get("spec", {})
    for c in pod.get("containers", []) + pod.get("initContainers", []):
        where = "%s/%s %s" % (doc["kind"], doc["metadata"]["name"], c["name"])
        for p in c.get("ports", []):
            if set(p) - {"name", "containerPort", "protocol", "hostPort"} or not isinstance(p.get("containerPort"), int):
                bad.append("%s port %s" % (where, p))
        for e in c.get("env", []):
            if "name" not in e or len(set(e) & {"value", "valueFrom"}) != 1:
                bad.append("%s env %s" % (where, e))
print("\n".join(bad))
'
for args in "-f examples/values-minimal.yaml" "-f examples/values-external.yaml" "-f examples/values-onprem.yaml" \
            "-f examples/values-scaleway.yaml" "-f examples/values-onprem.yaml --set trustedCA.configMap=ca --set metrics.serviceMonitor.enabled=true"; do
  res=$(helm template t . $args | python3 -c "$shape" 2>&1)
  [ -z "$res" ] && ok "well-formed ports and env: $args" || bad "malformed manifest ($args): $(head -3 <<<"$res")"
done
echo "[TLS ended before the ingress]"
out=$(helm template t . -f examples/values-scaleway.yaml --set ingress.tls.enabled=false --set ingress.tls.terminatedUpstream=true 2>&1) \
  && ok "every feature renders with TLS ended by a load balancer (transcoding, Scaleway recording)" || bad "terminatedUpstream refused: $(tail -1 <<<"$out")"
[ "$(awk 'BEGIN{RS="\n---\n"} /kind: Ingress\n/' <<<"$out" | grep -c '^  tls:')" = 0 ] \
  && ok "terminatedUpstream: the Ingresses have no tls section" || bad "terminatedUpstream: an Ingress asks for a certificate"
grep -A1 'name: PUBLIC_API_URL' <<<"$out" | grep -q 'value: "https://' \
  && grep -q 'name: KC_HOSTNAME, value: "https://' <<<"$out" \
  && grep -q 'name: KEYCLOAK_SSL_REQUIRED, value: "external"' <<<"$out" \
  && ok "terminatedUpstream: public URLs are https and Keycloak still requires HTTPS" || bad "terminatedUpstream public URLs"
echo "[bundled TURN relay]"
out=$(helm template t . -f examples/values-onprem.yaml --set sfu.turn.bundled.enabled=true --set sfu.turn.bundled.host=turn.example.org)
turn=$(workload "$out" Deployment t-ochocast-turn)
grep -q 'hostNetwork: true' <<<"$turn" && grep -q 'readOnlyRootFilesystem: true' <<<"$turn" \
  && grep -q 'add: \["NET_BIND_SERVICE"\]' <<<"$turn" \
  && grep -q -- '--denied-peer-ip=10.0.0.0-10.255.255.255' <<<"$turn" && grep -q -- '--denied-peer-ip=169.254.0.0-169.254.255.255' <<<"$turn" \
  && ok "coturn on the node's network, hardened, refusing private and link-local peers" || bad "bundled coturn"
[ -n "$(workload "$out" Secret t-ochocast-turn)" ] && ok "TURN user and password generated" || bad "no generated TURN Secret"
[ "$(grep -A1 'name: TURN_SERVER' <<<"$out" | grep -c 'value: "turn:turn.example.org:3478?transport=udp,turn:turn.example.org:3478?transport=tcp"')" = 1 ] \
  && grep -A1 'name: TURN_SERVER' <<<"$(workload "$out" StatefulSet t-ochocast-sfu-worker)" | grep -q 'turn:turn.example.org' \
  && ok "the SFU workers get the bundled relay's URLs" || bad "TURN_SERVER of the bundled relay"
out=$(helm template t . -f examples/values-onprem.yaml --set sfu.turn.bundled.enabled=true --set sfu.turn.bundled.host=t.example.org --set sfu.turn.existingSecret=mine)
[ -z "$(workload "$out" Secret t-ochocast-turn)" ] && grep -A3 'name: TURN_PASSWORD' <<<"$out" | grep -q 'name: mine' \
  && ok "bundled TURN with your own Secret: none generated" || bad "bundled TURN existingSecret"
echo "[administrators]"
helm template t . -f examples/values-minimal.yaml | contains 'name: t-ochocast-admins$' && bad "admins job without admins" || ok "no admins job unless admins are listed"
for f in values-minimal values-external; do
  out=$(helm template t . -f examples/$f.yaml --set 'admins={alice@example.org,bob@example.org}' --set networkPolicy.enabled=true)
  job=$(workload "$out" CronJob t-ochocast-admins)
  grep -q 'name: ADMIN_EMAILS, value: "alice@example.org,bob@example.org"' <<<"$job" \
    && grep -q 'psql -X -tA -v ON_ERROR_STOP=1 -v emails="$ADMIN_EMAILS" -f /sql/admins.sql' <<<"$job" \
    && grep -q 'readOnlyRootFilesystem: true' <<<"$job" \
    && grep -A1 'app.kubernetes.io/component, operator: In' <<<"$out" | grep -q 'backup, admins' \
    && ok "$f: listed e-mails promoted by a CronJob, as the application's database user" || bad "$f: admins CronJob"
done
grep -q 'name: PGHOST, value: "db.example.org"' <<<"$job" && grep -q "key: password" <<<"$job" \
  && ok "admins job uses the external database" || bad "admins job database settings"
cmp -s files/admins.sql ../../compose/postgres/admins.sql && ok "chart and compose run the same admins.sql" || bad "admins.sql copies differ"
echo "[reference GitOps environments: every feature, Argo CD's names]"
# No "| grep -q" after workload: grep exits at the first match and, under pipefail, awk's SIGPIPE fails the check.
gitops=../../infra/scaleway/gitops
for e in staging production; do
  r=ochocast-$e
  out=$(helm template $r . -n $e $(envfiles $e) 2>&1) || { bad "$e does not render: $(tail -1 <<<"$out")"; continue; }
  grep -q '^kind: Secret$' <<<"$out" && bad "$e renders a Secret (Argo CD would change it on every sync)" || ok "$e renders no Secret: all come from ./sealed"
  missing=""
  for w in ffmpeg-transcode ffmpeg-merge ffmpeg-render transcript-control ffmpeg-scaler; do
    [ -n "$(workload "$out" Deployment $r-$w)" ] || missing="$missing $w"
  done
  [ -n "$(workload "$out" StatefulSet $r-transcript)" ] || missing="$missing transcript"
  [ -n "$(workload "$out" CronJob $r-transcript-recovery)" ] || missing="$missing transcript-recovery"
  [ -z "$missing" ] && ok "$e runs transcoding, merge, montages and subtitles (workers, controller, recovery job)" || bad "$e lacks:$missing"
  [ -n "$(workload "$out" Deployment $r-queue)" ] && bad "$e runs the bundled queue" || ok "$e uses Scaleway Queues, no bundled queue"
  be=$(workload "$out" Deployment $r-backend)
  grep -A1 'name: TRANSCODING_QUEUE_URL' <<<"$be" | grep -q "/ochocast-$e-transcode\"" \
    && grep -A1 'name: RECORDING_MERGE_QUEUE_URL' <<<"$be" | grep -q "/ochocast-$e-merge\"" \
    && grep -A1 'name: VIDEO_EDIT_RENDER_QUEUE_URL' <<<"$be" | grep -q "/ochocast-$e-render\"" \
    && grep -A1 'name: TRANSCRIPTION_ENABLED' <<<"$be" | grep -q 'value: "true"' \
    && ok "$e backend queues uploads, merges and montages in its own queues and runs the subtitle batch" || bad "$e backend transcoding settings"
  grep -A3 'name: TRANSCODING_QUEUE_ACCESS_KEY' <<<"$be" | grep -q 'name: ochocast-queue$' \
    && [ "$(grep -A3 'name: QUEUE_ACCESS_KEY' <<<"$out" | grep -c 'name: ochocast-queue-relay$')" = 4 ] \
    && ok "$e backend sends with its key, the three relays and the scaler receive with theirs" || bad "$e queue keys"
  n=0; for w in "Deployment ffmpeg-transcode" "Deployment ffmpeg-merge" "Deployment ffmpeg-render" "StatefulSet transcript"; do
    set -- $w
    grep -q 'ochocast.io/media: "true"' <<<"$(workload "$out" $1 $r-$2)" && n=$((n+1))
  done
  [ "$n" = 4 ] && ok "$e media workers pinned to the worker nodes" || bad "$e: $n of 4 media workers pinned to the worker nodes"
  # Names Argo CD and cert-manager are given must be the rendered ones.
  app=$(awk -v n="name: $r" 'BEGIN{RS="\n---\n"} $0 ~ "\n  " n "\n"' $gitops/applications.yaml)
  grep -q "releaseName: $r$" <<<"$app" && ok "$e Argo CD release name is $r" || bad "$e Argo CD release name"
  ign=$(sed -n 's/^      name: \(.*-transcript\)$/\1/p' <<<"$app")
  [ -n "$ign" ] && grep -q '^  replicas: 0$' <<<"$(workload "$out" StatefulSet "$ign")" \
    && grep -q "kind: StatefulSet" <<<"$app" \
    && ok "$e ignoreDifferences targets the rendered subtitle worker ($ign)" || bad "$e ignoreDifferences name '$ign' is not a rendered StatefulSet"
  # The scaled FFmpeg workers: rendered without replicas (helm and Argo CD leave the scaler's count),
  # each one in ignoreDifferences, and none other than the scaler's own Role names.
  n=0; for w in ffmpeg-transcode ffmpeg-merge ffmpeg-render; do
    d=$(workload "$out" Deployment $r-$w)
    ! grep -q '^  replicas:' <<<"$d" && grep -q "^      name: $r-$w$" <<<"$app" && n=$((n+1))
  done
  role=$(awk 'BEGIN{RS="\n---\n"} /\nkind: Role\n/ && /ffmpeg-scaler/' <<<"$out")
  [ "$n" = 3 ] && grep -q "resourceNames: \[\"$r-ffmpeg-transcode\",\"$r-ffmpeg-merge\",\"$r-ffmpeg-render\"\]" <<<"$role" \
    && grep -q 'resources: \[deployments/scale\]' <<<"$role" \
    && ok "$e FFmpeg workers scaled to zero: no rendered replicas, ignored by Argo CD, scaler limited to their scale" \
    || bad "$e FFmpeg scale-to-zero: $n of 3 workers unrendered and ignored, or the scaler's Role is wider"
  cert=$gitops/environments/$e/sealed/internal-tls.yaml
  grep -q "secretName: $(sed -n 's/^  existingSecret: \(.*\)  #.*$/\1/p' <<<"$(sed -n '/^internalTLS:/,/^[a-z]/p' $gitops/environments/$e/values.yaml)")$" $cert \
    && ok "$e internal certificate written to internalTLS.existingSecret" || bad "$e internal certificate Secret name"
  missing=""
  for svc in $(awk 'BEGIN{RS="\n---\n"} /(^|\n)kind: Service\n/ && /name: https/' <<<"$out" | sed -n 's/^  name: //p'); do
    grep -q "^    - $svc$" $cert || missing="$missing $svc"
  done
  [ -z "$missing" ] && ok "$e internal certificate covers every internal HTTPS Service" || bad "$e internal certificate lacks:$missing"
done
out=$(helm template t . -f examples/values-scaleway.yaml --set transcoding.queue.external.relayExistingSecret=)
[ "$(grep -A3 'name: QUEUE_ACCESS_KEY' <<<"$out" | grep -c 'name: ochocast-queue$')" = 3 ] \
  && ok "relays share the backend's queue key when they have none of their own" || bad "relay key fallback"
out=$(helm template t . -f examples/values-scaleway.yaml --set nodeSelector.pool=x --set transcoding.merge.nodeSelector.pool=media)
grep -q 'pool: media' <<<"$(workload "$out" Deployment t-ochocast-ffmpeg-merge)" && grep -q 'pool: x' <<<"$(workload "$out" Deployment t-ochocast-ffmpeg-transcode)" \
  && ok "each FFmpeg worker can run on its own nodes, else on the chart's" || bad "transcoding nodeSelector"

echo "[release channels]"
images="ochocast-frontend ochocast-backend sfu-controlplane sfu live-recorder ffmpeg-worker transcript"
[ "$(envfiles production | tail -1)" = "-f ../../infra/scaleway/gitops/environments/production/release.yaml" ] \
  && ok "Argo CD renders production with release.yaml last" || bad "production Application lacks release.yaml as its last value file"
out=$(helm template ochocast-production . -n production $(envfiles production))
app=$(grep -E '^ +image: ' <<<"$out" | grep -E "/($(tr ' ' '|' <<<"$images"))[:@]")
[ -n "$app" ] && ! grep -v '@sha256:[0-9a-f]\{64\}"$' <<<"$app" | grep -q . \
  && ok "production pulls every application image by digest ($(wc -l <<<"$app" | tr -d ' ') containers)" || bad "production pulls an application image by tag: $(grep -v '@sha256:' <<<"$app" | head -1)"
policies=$(grep 'imagePullPolicy:' <<<"$out" | tr -d ' "' | sort -u)
[ "$policies" = "imagePullPolicy:IfNotPresent" ] && ok "production never re-pulls (IfNotPresent only)" || bad "production pull policies: $policies"
tags=$(grep -A1 -E 'name: SFU_(RECORDER_)?IMAGE_TAG$' <<<"$out" | sed -n 's/.*value: //p' | sort -u)
[ "$tags" = "\"$(sed -n 's/^  tag: //p' ../../infra/scaleway/gitops/environments/production/release.yaml)\"" ] \
  && ok "SFU worker VMs pull the release's build ($tags)" || bad "SFU worker VMs pull: $tags"
helm template t . -f ../../infra/scaleway/gitops/environments/production/values.yaml >/dev/null 2>&1 \
  && bad "production renders without its release file" || ok "production refuses to render without release.yaml"
out=$(helm template ochocast-staging . -n staging $(envfiles staging))
grep -E '^ +image: ' <<<"$out" | grep -q '/ochocast-backend:contract-[0-9]*"$' && ! grep -q '@sha256:[0-9a-f]\{64\}"$' <<<"$(grep -E "/($(tr ' ' '|' <<<"$images"))@" <<<"$out")" \
  && ok "staging follows contract-<N>" || bad "staging does not follow contract-<N>"
# promote-stable.yml's script, against a fake registry: its file is what the production check accepts.
d=$(mktemp -d); mkdir "$d/bin"
cat > "$d/bin/docker" <<'FAKE'
#!/usr/bin/env bash
ref=$4; name=${ref##*/}; name=${name%%:*}
[ "$name" = transcript ] && [ -n "${NO_TRANSCRIPT:-}" ] && exit 1
printf '{"digest":"sha256:%s"}\n' "$(printf %s "$name" | sha256sum 2>/dev/null | cut -c1-64 || printf %s "$name" | shasum -a 256 | cut -c1-64)"
FAKE
chmod +x "$d/bin/docker"
cp ../../infra/scaleway/gitops/environments/production/release.yaml "$d/release.yaml"
table=$(PATH="$d/bin:$PATH" ../../.github/scripts/promote-stable.sh sha-0123456789ab ghcr.io/x "$d/release.yaml") \
  && [ "$(grep -c '^    [a-z-]*: sha256:[0-9a-f]\{64\}$' "$d/release.yaml")" = 7 ] \
  && grep -q '^  tag: sha-0123456789ab$' "$d/release.yaml" \
  && grep -q "| ochocast-backend | \`$(sed -n 's/^    ochocast-backend: //p' ../../infra/scaleway/gitops/environments/production/release.yaml)\` |" <<<"$table" \
  && out=$(helm template t . -f ../../infra/scaleway/gitops/environments/production/values.yaml -f "$d/release.yaml") \
  && grep -q '/ochocast-backend@sha256:' <<<"$out" \
  && ok "promote-stable.sh writes a release file production accepts, with the previous digests for rollback" || bad "promote-stable.sh output"
cp "$d/release.yaml" "$d/before.yaml"
NO_TRANSCRIPT=1 PATH="$d/bin:$PATH" ../../.github/scripts/promote-stable.sh sha-0123456789ac ghcr.io/x "$d/release.yaml" >/dev/null 2>&1 \
  && bad "promote-stable.sh accepted a build missing an image" || { cmp -s "$d/release.yaml" "$d/before.yaml" && ok "promote-stable.sh refuses an incomplete build and leaves the release file alone" || bad "incomplete build changed the release file"; }
PATH="$d/bin:$PATH" ../../.github/scripts/promote-stable.sh contract-1 ghcr.io/x "$d/release.yaml" >/dev/null 2>&1 \
  && bad "promote-stable.sh accepted contract-1" || ok "promote-stable.sh refuses a moving tag"
rm -rf "$d"

echo "[transcoding and transcription]"
# The values AGENTS.md (section 5) tells an agent to add turn both on, and render.
snippet=$(awk '/^## 5\. Install/{f=1} f&&/^```yaml/{g=1;next} g&&/^```/{exit} g' ../../AGENTS.md)
out=$(helm template t . -f examples/values-minimal.yaml -f <(printf '%s\n' "$snippet") 2>&1)
grep -q 'name: t-ochocast-ffmpeg-transcode$' <<<"$out" && grep -q 'name: t-ochocast-transcript$' <<<"$out" \
  && ok "AGENTS.md's values for transcoding and subtitles render both" || bad "AGENTS.md's transcoding values: $(tail -1 <<<"$out")"
out=$(helm template t . -f examples/values-onprem.yaml)
for w in queue ffmpeg-transcode ffmpeg-merge ffmpeg-render transcript transcript-control; do
  grep -q "^  name: t-ochocast-$w$" <<<"$out" || bad "no t-ochocast-$w"
done
ok "bundled queue, transcode, merge and render workers, transcription worker and its controller rendered"
be=$(workload "$out" Deployment t-ochocast-backend)
grep -A1 'name: TRANSCODING_QUEUE_PROVIDER' <<<"$be" | grep -q 'value: scaleway' \
  && grep -A1 'name: TRANSCODING_QUEUE_URL' <<<"$be" | grep -q 'value: "https://t-ochocast-queue:8443/000000000000/transcode"' \
  && grep -A1 'name: RECORDING_MERGE_QUEUE_URL' <<<"$be" | grep -q '/000000000000/merge"' \
  && grep -A1 'name: VIDEO_EDIT_RENDER_QUEUE_URL' <<<"$be" | grep -q 'value: "https://t-ochocast-queue:8443/000000000000/render"' \
  && grep -q '^      render {$' <<<"$out" && grep -q 'name = "render-dead"' <<<"$out" \
  && ok "backend sends jobs to the bundled queue over HTTPS" || bad "backend queue settings"
grep -A1 'name: WORKER_START_URL' <<<"$be" | grep -q 'value: "https://t-ochocast-transcript-control:8443/start"' \
  && grep -A1 'name: TRANSCRIPTION_API_URL' <<<"$be" | grep -q 'value: "https://t-ochocast-transcript:8443"' \
  && ok "backend starts the transcription worker through the controller, over HTTPS" || bad "backend transcription settings"
grep -A1 'name: TRANSCODING_REDISPATCH_AFTER_SECONDS' <<<"$be" | grep -q 'value: "23400"' \
  && grep -A1 'name: TRANSCODING_LEASE_SECONDS' <<<"$be" | grep -q 'value: "3600"' \
  && grep -A1 'name: RECORDING_MERGE_MAX_ATTEMPTS' <<<"$be" | grep -q 'value: "5"' \
  && grep -q 'defaultVisibilityTimeout = 3900 seconds' <<<"$out" \
  && [ "$(grep -A1 'name: VISIBILITY_TIMEOUT_SECONDS' <<<"$out" | grep -c 'value: "3900"')" = 3 ] \
  && grep -A1 'name: VIDEO_EDIT_RENDER_LEASE_SECONDS' <<<"$be" | grep -q 'value: "3600"' \
  && grep -A1 'name: VIDEO_EDIT_RENDER_MAX_ATTEMPTS' <<<"$be" | grep -q 'value: "3"' \
  && grep -A1 'name: VIDEO_EDIT_RENDER_STALE_SECONDS' <<<"$be" | grep -q 'value: "23400"' \
  && ok "jobs re-sent only after the queue gave up on their message (6 x 3900 s), lease below the visibility" || bad "job pacing settings"
rw=$(workload "$out" Deployment t-ochocast-ffmpeg-render)
grep -A1 'name: FFMPEG_WORKER_MODE' <<<"$rw" | grep -q 'value: render' \
  && grep -A1 'name: TRANSCODING_MAX_SOURCE_BYTES' <<<"$rw" | grep -q 'value: "5368709120"' \
  && grep -A1 'name: QUEUE_URL' <<<"$rw" | grep -q '/000000000000/render"' \
  && grep -A1 'name: VIDEO_EDIT_ANALYSIS_ENABLED' <<<"$be" | grep -q 'value: "true"' \
  && ok "montages rendered and silences analysed by their own worker, behind their own queue" || bad "montage render worker"
out=$(helm template t . -f examples/values-onprem.yaml --set transcoding.render.enabled=false)
! grep -q 'ffmpeg-render\|VIDEO_EDIT_RENDER_QUEUE_URL\|render-dead' <<<"$out" \
  && ok "transcoding.render.enabled=false: no render worker, queue or setting (saving a montage answers 503)" || bad "render left on"
helm template t . -f examples/values-scaleway.yaml --set transcoding.queue.external.maxReceiveCount=3 | grep -A1 'name: TRANSCODING_REDISPATCH_AFTER_SECONDS' | contains 'value: "15600"' \
  && helm template t . -f examples/values-scaleway.yaml --set transcoding.queue.external.maxReceiveCount=3 | grep -A1 'name: RECORDING_MERGE_MAX_ATTEMPTS' | contains 'value: "3"' \
  && ok "re-dispatch delay follows the external queue's redrive policy" || bad "external maxReceiveCount ignored"
grep -q 'name: trust-bundle' <<<"$be" && ok "backend trusts the internal CA" || bad "backend does not trust the internal CA"
grep -q 'kind: Secret' <<<"$(workload "$out" Secret t-ochocast-internal-tls)" && ok "internal certificate generated" || bad "no internal certificate"
[ "$(workload "$out" StatefulSet t-ochocast-transcript | sed -n 's/^  replicas: //p')" = 0 ] && ok "transcription worker stopped between batches" || bad "transcription worker always running"
# A claim with no pod never binds on WaitForFirstConsumer storage, and "helm install --wait" waits for it.
grep -q 'volumeClaimTemplates:' <<<"$(workload "$out" StatefulSet t-ochocast-transcript)" && ! grep -q 'name: t-ochocast-transcript-models' <<<"$out" \
  && ok "model cache claimed with the worker's first pod (no claim left unbound at 0 pods)" || bad "model cache claim without a pod"
# ElasticMQ listens on loopback: its probe goes through the TLS sidecar.
grep -A1 'readinessProbe:' <<<"$(workload "$out" Deployment t-ochocast-queue)" | grep -q 'port: 8443, scheme: HTTPS' \
  && ok "bundled queue's readiness checked through its TLS sidecar" || bad "bundled queue probed on its loopback port"
grep -A1 'name: TRANSCRIPT_ALLOWED_AUDIO_HOSTS' <<<"$out" | grep -q 'value: "s3.ochocast.192.0.2.10.nip.io"' \
  && ok "transcription worker only downloads from the S3 host" || bad "audio host allow-list"
grep -q 'resourceNames: \["t-ochocast-transcript"\]\|- t-ochocast-transcript$' <<<"$(workload "$out" Role t-ochocast-transcript-control)" \
  && ok "the controller may only scale the transcription worker" || bad "controller Role too wide"
out=$(helm template t . -f examples/values-scaleway.yaml)
grep -q 'name: t-ochocast-queue$' <<<"$out" && bad "bundled queue rendered with an external one" || ok "external queue: no bundled queue"
grep -A1 'name: TRANSCODING_QUEUE_ENDPOINT' <<<"$out" | grep -q 'sqs.mnq.fr-par.scaleway.com' && ok "external queue endpoint given to the backend" || bad "external queue endpoint"
grep -qE '^  name: t-ochocast-(ffmpeg|transcript|queue|internal-tls)' <<<"$(helm template t . -f examples/values-minimal.yaml)" && bad "transcoding rendered without being asked" || ok "no transcoding or transcription by default"
grep -A1 'name: TRANSCODING_QUEUE_PROVIDER' <<<"$(helm template t . -f examples/values-minimal.yaml)" | grep -q 'value: disabled' \
  && ok "backend told transcoding is off" || bad "transcoding provider not disabled"

echo "[refused configurations]"
refuse() { # refuse <expected message> <helm --set ...>
  local want="$1"; shift
  local out
  if out=$(helm template t . -f examples/values-minimal.yaml "$@" 2>&1); then
    bad "accepted: $*"
  elif grep -q -- "$want" <<<"$out"; then
    ok "refused: $* -> \"$want\""
  else
    bad "wrong message for $*: $(tail -1 <<<"$out")"
  fi
}
refuse "host is required"              --set host=
refuse "image.registry is required"    --set image.registry=
refuse "postgresql.mode=external needs" --set postgresql.mode=external
refuse "objectStorage.endpoint"        --set objectStorage.existingSecret=
refuse "oidc.mode=external needs"     --set oidc.mode=external
refuse "keep oidc.frontendClientId"    --set oidc.frontendClientId=web
refuse "recorder.enabled needs live"   --set recorder.enabled=true
refuse "partChecksum"                  --set objectStorage.partChecksum=md5
refuse "backend.recordingUrl needs live" --set backend.recordingUrl=http://recorder.example.org:8080
refuse "needs sfu.webhookSecret.existingSecret" --set sfu.mode=external --set sfu.external.url=https://sfu.example.org --set sfu.controlToken.existingSecret=c --set recorder.enabled=true
refuse "needs recorder.sharedSecret.existingSecret" --set sfu.mode=external --set sfu.external.url=https://sfu.example.org --set sfu.controlToken.existingSecret=c --set sfu.webhookSecret.existingSecret=w --set backend.recordingUrl=http://recorder.example.org:8080
refuse "needs ingress.tls.enabled"     -f examples/values-scaleway.yaml --set ingress.tls.enabled=false
refuse "at least 8Gi"                  -f examples/values-onprem.yaml --set backend.recordingUploadSizeLimit=4Gi
refuse "does not match pattern"        -f examples/values-onprem.yaml --set backend.recordingUploadSizeLimit=20G
refuse "sfu.mode=external needs"       --set sfu.mode=external
refuse "sfu.mode=scaleway needs"       --set sfu.mode=scaleway
refuse "sfu"                           --set sfu.mode=janus
refuse "postgresql"                    --set postgresql.mode=sqlite
refuse "does not match pattern"        --set host=https://live.example.org
refuse "does not match pattern"        --set oidc.serverUrl=auth.example.org
refuse "does not match pattern"        --set sfu.mode=external --set sfu.external.url=sfu.example.org
refuse "needs redis.mode"              --set backend.replicas=2
refuse "needs redis.mode"              --set backend.autoscaling.enabled=true
refuse "redis.external.existingSecret" --set redis.mode=external
refuse "controlToken.existingSecret"   --set sfu.mode=external --set sfu.external.url=https://sfu.example.org
refuse "database.existingSecret"       --set oidc.bundled.database.host=kc-db.example.org
refuse "buckets.backups"               --set objectStorage.buckets.backups=
refuse "sfu.mode=kubernetes needs"     --set sfu.mode=kubernetes
refuse "goes past port 65535"          --set sfu.mode=kubernetes --set sfu.kubernetes.host=sfu.example.org --set sfu.kubernetes.iceUdpPortMin=65500
refuse "minReplicas is above"          --set sfu.mode=kubernetes --set sfu.kubernetes.host=sfu.example.org --set sfu.kubernetes.autoscaling.minReplicas=5
refuse "does not match pattern"        --set ingress.publicPort=https
refuse "does not match pattern"        --set 'admins={alice}'
refuse "sfu.turn.bundled needs sfu.mode=kubernetes" -f examples/values-scaleway.yaml --set sfu.turn.bundled.enabled=true --set sfu.turn.bundled.host=t.example.org
refuse "sfu.turn.bundled.host is required" -f examples/values-onprem.yaml --set sfu.turn.bundled.enabled=true
refuse "relayPortMin must be below relayPortMax" -f examples/values-onprem.yaml --set sfu.turn.bundled.enabled=true --set sfu.turn.bundled.host=t.example.org --set sfu.turn.bundled.relayPortMin=50000 --set sfu.turn.bundled.relayPortMax=49000
refuse "sfu.turn needs sfu.mode kubernetes or scaleway" --set 'sfu.turn.urls={turn:t.example.org:3478}' --set sfu.turn.existingSecret=turn
refuse "sfu.turn.urls needs sfu.turn.existingSecret" -f examples/values-onprem.yaml --set 'sfu.turn.urls={turn:t.example.org:3478}'
refuse "does not match pattern"        -f examples/values-onprem.yaml --set 'sfu.turn.urls={t.example.org:3478}' --set sfu.turn.existingSecret=turn
refuse "transcoding.enabled needs ingress.tls.enabled" --set transcoding.enabled=true --set ingress.tls.enabled=false
refuse "transcoding.enabled needs ingress.tls.enabled" --set transcoding.enabled=true --set ingress.tls.enabled=false --set transcoding.backendUrl=https://live.example.org/api
refuse "transcoding.backendUrl must be an https URL" --set transcoding.enabled=true --set transcoding.backendUrl=http://backend/api
refuse "transcoding.queue.mode"        -f examples/values-onprem.yaml --set transcoding.queue.mode=redis
refuse "transcoding.queue.mode=external needs" -f examples/values-onprem.yaml --set transcoding.queue.mode=external
refuse "endpoint must be https"        -f examples/values-scaleway.yaml --set transcoding.queue.external.endpoint=http://sqs.example.org
refuse "needs transcoding.queue.external.mergeQueueUrl" -f examples/values-scaleway.yaml --set transcoding.queue.external.mergeQueueUrl=
refuse "needs transcoding.queue.external.renderQueueUrl" -f examples/values-scaleway.yaml --set transcoding.queue.external.renderQueueUrl=
refuse "renderMaxAttempts must be at most" -f examples/values-scaleway.yaml --set transcoding.jobs.renderMaxAttempts=6
refuse "must be above maxReceiveCount x visibilityTimeoutSeconds (19500 s)" -f examples/values-onprem.yaml --set transcoding.jobs.redispatchAfterSeconds=7200
refuse "must be above maxReceiveCount x visibilityTimeoutSeconds (39000 s)" -f examples/values-scaleway.yaml --set transcoding.queue.external.maxReceiveCount=10 --set transcoding.jobs.redispatchAfterSeconds=21600
refuse "must be at least transcoding.jobs.leaseSeconds + 60" -f examples/values-onprem.yaml --set transcoding.jobs.leaseSeconds=3900
refuse "leaseSeconds must be at least 3330" -f examples/values-onprem.yaml --set transcoding.jobs.leaseSeconds=600
refuse "mergeMaxAttempts must be at most the queue's maxReceiveCount (5)" -f examples/values-onprem.yaml --set transcoding.jobs.mergeMaxAttempts=8
refuse "transcoding.render.replicas must be 1 or more with transcoding.scaleToZero.enabled" -f examples/values-onprem.yaml --set transcoding.scaleToZero.enabled=true --set transcoding.render.replicas=0
refuse "cooldownSeconds must be at least 120" -f examples/values-onprem.yaml --set transcoding.scaleToZero.enabled=true --set transcoding.scaleToZero.cooldownSeconds=60
refuse "transcription.enabled needs transcoding.enabled" -f examples/values-onprem.yaml --set transcoding.enabled=false
refuse "needs an https objectStorage.endpoint" -f examples/values-onprem.yaml --set objectStorage.endpoint=http://s3.example.org
pins=(--set image.tag=sha-0123456789ab); for i in $images; do pins+=(--set image.digests.$i=sha256:$(printf '%064d' 0)); done
helm template t . -f examples/values-minimal.yaml --set release.channel=production "${pins[@]}" >/dev/null 2>&1 \
  && ok "release.channel=production renders with a build and seven digests" || bad "production channel refuses a pinned release"
refuse "needs image.tag set to the release's build" --set release.channel=production
refuse "needs image.tag set to the release's build" --set release.channel=production "${pins[@]}" --set image.tag=contract-2
refuse "image.digests.transcript is missing" --set release.channel=production "${pins[@]:0:14}"
refuse "refuses sfu.scaleway.workerImage.tag=\"contract-1\"" --set release.channel=production "${pins[@]}" --set sfu.scaleway.workerImage.tag=contract-1
refuse "refuses recorder.image.tag=\"contract-1\"" --set release.channel=production "${pins[@]}" --set recorder.image.tag=contract-1
refuse "does not match pattern"        --set image.digests.sfu=sha256:abc
refuse "value must be one of"          --set image.digests.redis=sha256:$(printf '%064d' 0)
refuse "value must be one of"          --set release.channel=prod

echo
[ "$fails" -eq 0 ] && echo "all chart tests passed" || { echo "$fails chart test(s) failed"; exit 1; }

#!/usr/bin/env bash
# Chart contract tests: every example renders, every broken configuration is refused with a clear message.
# Usage: tests/chart.sh   (needs helm)
set -uo pipefail
cd "$(dirname "$0")/../charts/ochocast"
fails=0
ok()  { echo "  ok    $1"; }
bad() { echo "  FAIL  $1"; fails=$((fails + 1)); }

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
[ "$n" = 6 ] && ok "nodeSelector reaches all 6 workloads" || bad "nodeSelector reaches $n of 6 workloads"
helm template t . -f examples/values-minimal.yaml | grep -q 'proxy-body-size: 16m' \
  && ok "upload thumbnails and subtitles allowed by default" || bad "default ingress refuses bodies over 1 MB"
helm template t . -f examples/values-scaleway.yaml --set ingress.tls.sfuSecretName=sfu-cert | grep -q 'secretName: sfu-cert' \
  && ok "SFU certificate Secret name can be set" || bad "ingress.tls.sfuSecretName ignored"

grep -A1 'name: UPLOAD_CHECKSUM_MODE' <<<"$out" | grep -q 'value: "sha256"' && ok "upload parts checked by SHA-256 by default" || bad "UPLOAD_CHECKSUM_MODE missing"
helm template t . -f examples/values-minimal.yaml --set objectStorage.partChecksum=etag | grep -A1 'name: UPLOAD_CHECKSUM_MODE' | grep -q 'value: "etag"' \
  && ok "ETag part checks for S3 services without SHA-256" || bad "objectStorage.partChecksum ignored"
grep -q 'port: 8080' <<<"$out" && ok "egress opens the recorder port from its URL" || bad "egress blocks the recorder on :8080"
grep -q 'name: db-bootstrap' <<<"$out" && ok "database bootstrap init container rendered" || bad "db-bootstrap missing"
cmp -s files/db-bootstrap.sh ../../compose/backend/db-bootstrap.sh && ok "chart and compose use the same db-bootstrap.sh" || bad "db-bootstrap.sh copies differ"
cmp -s files/ochocast-realm.json ../../compose/keycloak/ochocast-realm.json && ok "chart and compose import the same realm" || bad "ochocast-realm.json copies differ"

echo "[bundled Keycloak and recorder]"
out=$(helm template t . -f examples/values-minimal.yaml)
grep -q 'name: t-ochocast-keycloak$' <<<"$out" && ok "Keycloak runs in the release by default" || bad "no bundled Keycloak"
grep -q 'path: /auth/realms/ochocast$' <<<"$out" && ! grep -qE 'path: /auth(/admin|/realms/master)?$' <<<"$out" \
  && ok "only the ochocast realm is public, not the admin console" || bad "Keycloak routes wrong"
grep -A1 'name: AUTH_SERVER_URL' <<<"$out" | grep -q 'value: "https://live.example.org/auth"' \
  && ok "backend uses the bundled Keycloak's public URL" || bad "backend AUTH_SERVER_URL"
[ "$(grep -A2 '^kind: Secret' <<<"$out" | grep -cE '^  name: t-ochocast-(oidc|keycloak)$')" = 2 ] && ok "client and admin secrets generated" || bad "generated secrets missing"
out=$(helm template t . -f examples/values-scaleway.yaml)
grep -A1 'name: RECORDING_VM_URL' <<<"$out" | grep -q 'value: "http://t-ochocast-recorder:8080"' \
  && ok "backend calls the release's recorder" || bad "RECORDING_VM_URL not set to the recorder"

app=$(sed -n 's/^appVersion: "\(.*\)"$/\1/p' Chart.yaml)
n=$(helm template t . -f examples/values-scaleway.yaml --set image.tag= --set image.registry=r.example | grep -oE "image: \"r.example/[a-z-]+:$app\"|value: \"$app\"" | sort -u | wc -l | tr -d ' ')
[ "$n" = 5 ] && ok "default image tag is the tested app version ($app)" || bad "default tag reaches $n of 5 images"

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
refuse "needs recorder.existingSecret" -f examples/values-external.yaml --set recorder.enabled=true
refuse "sfu.mode=external needs"       --set sfu.mode=external
refuse "sfu.mode=scaleway needs"       --set sfu.mode=scaleway
refuse "sfu"                           --set sfu.mode=janus
refuse "postgresql"                    --set postgresql.mode=sqlite
refuse "does not match pattern"        --set host=https://live.example.org
refuse "does not match pattern"        --set oidc.serverUrl=auth.example.org
refuse "does not match pattern"        --set sfu.mode=external --set sfu.external.url=sfu.example.org
refuse "maximum"                       --set backend.replicas=2

echo
[ "$fails" -eq 0 ] && echo "all chart tests passed" || { echo "$fails chart test(s) failed"; exit 1; }

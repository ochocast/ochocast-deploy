#!/usr/bin/env bash
# Chart end-to-end test on a throwaway k3d cluster (Traefik, local-path storage, NetworkPolicy
# enforced by k3s): installs the chart from an empty database (with its bundled Keycloak and the
# recorder) next to a test S3, registers a user, calls the API, checks the recorder's sign-in,
# upgrades and restarts, then turns the network policies on.
# Usage: tests/k3d.sh   (needs k3d, kubectl, helm, docker, curl, openssl; host port 80 free)
#        LOCAL_IMAGES=1 tests/k3d.sh uses ochocast-{frontend,backend,live-recorder}:local
#        (built by tests/compose.sh, and docker compose -f docker-compose.yml -f sfu.yml build recorder)
#        instead of pulling the published images.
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
  k3d image import -c $cluster ghcr.io/ochocast/ochocast-deploy/{ochocast-frontend,ochocast-backend,live-recorder}:$app >/dev/null 2>&1 \
    && ok "local images imported as the chart defaults" || bad "image import"
fi
# Pods reach the public names through Traefik, as browsers do.
kubectl -n kube-system create configmap coredns-custom --from-literal=ochocast.override="
rewrite name exact $host traefik.kube-system.svc.cluster.local
rewrite name exact s3.$host traefik.kube-system.svc.cluster.local" >/dev/null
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
set_=(--set host=$host --set ingress.className=traefik --set ingress.tls.enabled=false
  --set objectStorage.endpoint=http://s3.$host --set objectStorage.region=us-east-1 --set objectStorage.partChecksum=etag
  --set recorder.enabled=true --set sfu.mode=external --set sfu.external.url=http://sfu.invalid)
helm install $rel charts/ochocast -n $ns -f charts/ochocast/examples/values-minimal.yaml "${set_[@]}" \
  --wait --timeout 10m >"$tmp/helm.log" 2>&1 && ok "helm install from an empty database" || { bad "helm install"; tail -5 "$tmp/helm.log"; k get pods; exit 1; }
helm test $rel -n $ns >/dev/null 2>&1 && ok "helm test" || bad "helm test"
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/)" = 200 ] && ok "frontend / through the ingress" || bad "frontend /"
curl_ $base/auth/realms/ochocast/.well-known/openid-configuration | grep -q "\"issuer\":\"$base/auth/realms/ochocast\"" \
  && ok "keycloak issuer matches the public URL" || bad "keycloak issuer"
# Those paths fall through to the frontend's catch-all: Keycloak must not be the one answering.
! curl_ $base/auth/realms/master/.well-known/openid-configuration | grep -q '"issuer"' \
  && ! curl_ $base/auth/admin/master/console/ | grep -qi keycloak \
  && ok "admin console and master realm not public" || bad "Keycloak admin reachable from the public site"

echo "[register + token]"
register_token

echo "[backend]"
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/api/users/login)" = 401 ] && ok "API refuses anonymous calls" || bad "anonymous call not refused"
[ "$(curl_ -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" $base/api/users/login)" = 200 ] \
  && ok "API accepts the Keycloak token" || bad "token rejected by the backend"

echo "[video]"
make_test_video
[ "$(upload)" = ready ] && ok "video uploaded in parts to S3 and played back unchanged" || bad "video upload or playback failed"

echo "[recorder sign-in]"
# Asked inside the cluster as the recorder does; the token must carry the public issuer and pass the backend.
rec=$(k exec deploy/$rel-recorder -- wget -qO- --post-data "grant_type=password&client_id=nest-back&client_secret=$(secret $rel-oidc clientSecret)&username=recorder&password=$(secret $rel-keycloak recorderPassword)" \
  http://$rel-keycloak:8080/auth/realms/ochocast/protocol/openid-connect/token 2>/dev/null | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')
[ -n "$rec" ] && ok "recorder account gets a token from the bundled Keycloak" || bad "recorder sign-in refused"
python3 -c 'import base64,json,sys; p=sys.argv[1].split(".")[1]; print(json.loads(base64.urlsafe_b64decode(p+"="*(-len(p)%4)))["iss"])' "$rec" 2>/dev/null \
  | grep -qx "$base/auth/realms/ochocast" && ok "its token carries the public issuer" || bad "recorder token issuer"
[ "$(curl_ -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $rec" $base/api/users/login)" = 200 ] \
  && ok "backend accepts the recorder's token" || bad "backend refuses the recorder's token"

echo "[upgrade + restart]"
pw=$(secret $rel-postgresql password)
helm upgrade $rel charts/ochocast -n $ns --reuse-values --wait --timeout 5m >/dev/null 2>&1 \
  && k rollout restart deploy/$rel-backend >/dev/null && k rollout status deploy/$rel-backend --timeout=5m >/dev/null \
  && ok "helm upgrade and backend restart" || bad "upgrade or restart"
[ "$(secret $rel-postgresql password)" = "$pw" ] && ok "generated database password kept" || bad "database password changed"
newest=$(k get pod -l app.kubernetes.io/instance=$rel,app.kubernetes.io/component=backend --sort-by=.metadata.creationTimestamp -o name | tail -1)
k logs "$newest" -c db-bootstrap | grep -q "already initialised" && ok "bootstrap skipped on a used database" || bad "bootstrap ran again"
[ "$(curl_ -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" $base/api/users/login)" = 200 ] \
  && ok "API still accepts the token after the restart" || bad "API after restart"

echo "[network policies, enforced by k3s]"
# The backend reaches Keycloak and S3 by their public URLs, back through the ingress controller (as
# browsers need those URLs for signed uploads). Ports written in URLs are covered by tests/chart.sh.
helm upgrade $rel charts/ochocast -n $ns --reuse-values --wait --timeout 5m \
  --set networkPolicy.enabled=true --set networkPolicy.ingressControllerNamespace=kube-system >/dev/null 2>&1 \
  && ok "every pod ready with policies on (Keycloak and S3 through the ingress)" || bad "a pod blocked by the policies"
helm test $rel -n $ns >/dev/null 2>&1 && ok "helm test passes the default-deny policies" || bad "helm test blocked"
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/)" = 200 ] && ok "ingress controller still reaches the frontend" || bad "frontend blocked"
renew_token
[ "$(upload)" = ready ] && ok "video upload works with policies on (backend to S3)" || bad "video upload blocked by the policies"
k run intruder --image=busybox:1.36 --restart=Never --command -- nc -z -w 5 $rel-backend 80 >/dev/null
k wait pod/intruder --for=jsonpath='{.status.phase}'=Failed --timeout=60s >/dev/null 2>&1 \
  && ok "a pod outside the release cannot reach the backend" || bad "policies not enforced"

echo
[ "$fails" -eq 0 ] && echo "all k3d tests passed" || { echo "$fails k3d test(s) failed"; exit 1; }

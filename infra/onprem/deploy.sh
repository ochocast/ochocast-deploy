#!/usr/bin/env bash
# Deploys Ochocast on the k3s installed by install-k3s.sh, as your user (no root):
#   infra/onprem/deploy.sh
# Builds the seven images from the application (../ochocast, its main branch on origin) into a local
# registry, after checking it fits this template (contract/check.py), then installs cert-manager with a
# private CA, SeaweedFS as the S3 storage, and the chart with live streaming (SFU workers scaled on
# CPU), the recorder, transcoding and nightly subtitles.
#
# Settings (environment):
#   PUBLIC_IP     address browsers and OBS use to reach this machine (the site name points to it). Default: the NetBird (wt0) or
#                 Tailscale address if there is one, else the address of the default route.
#   DOMAIN        site hostname. Default: ochocast.<PUBLIC_IP>.nip.io (public DNS answering <PUBLIC_IP>);
#                 the storage is s3.<DOMAIN> and the SFU sfu.<DOMAIN>.
#   HTTPS_PORT    Traefik's HTTPS port set by install-k3s.sh. Default 8443.
#   OCHOCAST_SRC  the application repository. Default: ../ochocast next to this repository.
#   OCHOCAST_REF  the application branch, tag or commit to deploy, fetched from OCHOCAST_SRC's origin.
#                 Default: main. Re-running deploys the newest commit of it.
#   STATE_DIR     where the CA and the storage key are kept. Default ~/.local/share/ochocast-onprem.
#   ADMIN_EMAILS  comma-separated e-mail addresses of the application's administrators: each gets the
#                 role within 5 minutes of its first sign-in (chart value "admins"). Default: none.
# Re-running it upgrades the release in place and keeps data, CA and passwords.
set -euo pipefail
cd "$(dirname "$0")/../.."
repo=$PWD

. infra/onprem/env.sh
docker_or_sg "$repo/infra/onprem/deploy.sh" "$@"
CERT_MANAGER_VERSION=v1.18.2
REGISTRY_IMAGE=registry:2.8.3
s3_image=$(sed -n 's/^ *image: \(chrislusf\/seaweedfs.*\)$/\1/p' compose/docker-compose.yml | head -1)
mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"
step() { echo; echo "[$*]"; }

for c in kubectl helm docker git openssl curl python3; do command -v $c >/dev/null || { echo "missing: $c" >&2; exit 1; }; done
kubectl get node >/dev/null || { echo "kubectl cannot reach the cluster: run sudo infra/onprem/install-k3s.sh first" >&2; exit 1; }

step "application"
git -C "$OCHOCAST_SRC" fetch -q origin || echo "  cannot fetch origin: using the commits already there"
commit=$(git -C "$OCHOCAST_SRC" rev-parse --verify -q "origin/$OCHOCAST_REF^{commit}" || git -C "$OCHOCAST_SRC" rev-parse --verify "$OCHOCAST_REF^{commit}")
app=${commit:0:12}
src=$STATE_DIR/src-$app
if [ ! -d "$src" ]; then
  mkdir -p "$src.tmp" && git -C "$OCHOCAST_SRC" archive "$commit" | tar -x -C "$src.tmp" && mv "$src.tmp" "$src"
fi
# Stops before building when the application needs something this template does not provide.
python3 contract/check.py "$src" || { echo "application $app does not fit this template (docs/versions.md)" >&2; exit 1; }
echo "$app" >"$STATE_DIR/app"
echo "site $base, SFU media on $PUBLIC_IP, application $OCHOCAST_REF at $app"

step "images"
if ! docker inspect ochocast-registry >/dev/null 2>&1; then
  docker run -d --name ochocast-registry --restart unless-stopped -p 127.0.0.1:5000:5000 \
    -v ochocast-registry:/var/lib/registry $REGISTRY_IMAGE >/dev/null
fi
# name context dockerfile [target], as .github/workflows/images.yml
while read -r name ctx file target; do
  img=$registry/$name:sha-$app
  if curl -fs "http://localhost:5000/v2/ochocast/$name/manifests/sha-$app" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' >/dev/null; then
    echo "  $name: already built"; continue
  fi
  echo "  $name: building"
  docker build -q -t "$img" ${target:+--target "$target"} -f "$src/$file" "$src/$ctx" >/dev/null
  docker push -q "$img" >/dev/null
done <<'EOF'
ochocast-frontend frontend frontend/Dockerfile
ochocast-backend backend backend/Dockerfile
sfu-controlplane sfuServer sfuServer/Dockerfile.controlplane
sfu sfuServer sfuServer/Dockerfile.sfu
live-recorder liveRecoder liveRecoder/Dockerfile
ffmpeg-worker ffmpegServer ffmpegServer/Dockerfile
transcript ffmpegServer ffmpegServer/Dockerfile.transcript cpu
EOF

step "private CA"
if [ ! -f "$STATE_DIR/ca.key" ]; then
  openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=Ochocast on-premises CA" \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
    -keyout "$STATE_DIR/ca.key" -out "$STATE_DIR/ca.crt" 2>/dev/null
  chmod 600 "$STATE_DIR/ca.key"
fi
helm repo add jetstack https://charts.jetstack.io >/dev/null 2>&1 || true
helm repo update jetstack >/dev/null
helm upgrade --install cert-manager jetstack/cert-manager -n cert-manager --create-namespace \
  --version $CERT_MANAGER_VERSION --set crds.enabled=true --wait --timeout 10m >/dev/null
kubectl -n cert-manager create secret tls ochocast-ca --cert="$STATE_DIR/ca.crt" --key="$STATE_DIR/ca.key" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl apply -f - >/dev/null <<EOF
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: { name: ochocast-ca }
spec: { ca: { secretName: ochocast-ca } }
EOF
echo "  CA certificate: $STATE_DIR/ca.crt (trust it on each computer that opens the site)"

step "cluster DNS"
# Pods reach the public names through Traefik, as browsers do: the backend signs S3 URLs for
# s3.<DOMAIN> and checks tokens issued by <DOMAIN>/auth.
kubectl -n kube-system create configmap coredns-custom --dry-run=client -o yaml --from-literal=ochocast.override="
rewrite name exact $DOMAIN traefik.kube-system.svc.cluster.local
rewrite name exact s3.$DOMAIN traefik.kube-system.svc.cluster.local
rewrite name exact sfu.$DOMAIN traefik.kube-system.svc.cluster.local" | kubectl apply -f - >/dev/null
kubectl -n kube-system rollout restart deploy/coredns >/dev/null

step "S3 storage (SeaweedFS)"
kubectl create namespace $ns --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# No trailing newline: the key is written into SeaweedFS's JSON config.
[ -f "$STATE_DIR/s3-secret-key" ] || (umask 077; openssl rand -hex 24 | tr -d '\n' >"$STATE_DIR/s3-secret-key")
k create secret generic ochocast-s3 --from-literal=accessKey=ochocast --from-literal=secretKey="$(cat "$STATE_DIR/s3-secret-key")" \
  --dry-run=client -o yaml | k apply -f - >/dev/null
k create configmap ochocast-ca --from-file=ca.crt="$STATE_DIR/ca.crt" --dry-run=client -o yaml | k apply -f - >/dev/null
k apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: StatefulSet
metadata: { name: s3 }
spec:
  serviceName: s3
  selector: { matchLabels: { app: s3 } }
  template:
    metadata: { labels: { app: s3 } }
    spec:
      containers:
        - name: s3
          image: $s3_image
          command: ["/bin/sh", "-c"]
          args:
            - |
              echo "{\"identities\":[{\"name\":\"ochocast\",\"credentials\":[{\"accessKey\":\"ochocast\",\"secretKey\":\"\$S3_SECRET_KEY\"}],\"actions\":[\"Admin\",\"Read\",\"Write\",\"List\",\"Tagging\"]}]}" >/tmp/s3.json
              exec weed server -dir=/data -s3 -s3.port=9000 -s3.config=/tmp/s3.json -master.volumeSizeLimitMB=1024 -volume.max=1000
          env:
            - name: S3_SECRET_KEY
              valueFrom: { secretKeyRef: { name: ochocast-s3, key: secretKey } }
          ports: [{ name: s3, containerPort: 9000 }]
          readinessProbe: { tcpSocket: { port: s3 }, periodSeconds: 10 }
          volumeMounts: [{ name: data, mountPath: /data }]
  volumeClaimTemplates:
    - metadata: { name: data }
      spec: { accessModes: [ReadWriteOnce], resources: { requests: { storage: 50Gi } } }
---
apiVersion: v1
kind: Service
metadata: { name: s3 }
spec: { selector: { app: s3 }, ports: [{ name: s3, port: 9000, targetPort: s3 }] }
---
# SeaweedFS rebuilds the signed host from X-Forwarded-Host (which already has the port) plus
# X-Forwarded-Port, giving host:8443:8443 and SignatureDoesNotMatch on any non-standard port.
# It also sends no CORS headers: the site's pages upload video parts here and read each part's ETag
# (compose/Caddyfile does the same). Traefik answers the preflight itself.
apiVersion: traefik.io/v1alpha1
kind: Middleware
metadata: { name: s3-headers }
spec:
  headers:
    customRequestHeaders: { X-Forwarded-Port: "" }
    accessControlAllowOriginList: ["$base"]
    accessControlAllowMethods: [GET, HEAD, PUT]
    accessControlAllowHeaders: ["*"]
    accessControlExposeHeaders: [ETag]
    accessControlMaxAge: 3000
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: s3
  annotations:
    cert-manager.io/cluster-issuer: ochocast-ca
    traefik.ingress.kubernetes.io/router.middlewares: $ns-s3-headers@kubernetescrd
spec:
  ingressClassName: traefik
  tls: [{ hosts: [s3.$DOMAIN], secretName: s3-tls }]
  rules:
    - host: s3.$DOMAIN
      http: { paths: [{ path: /, pathType: Prefix, backend: { service: { name: s3, port: { name: s3 } } } }] }
EOF
k rollout status statefulset/s3 --timeout=5m >/dev/null
weed_sh() { k exec s3-0 -- sh -c "echo '$1' | weed shell -master=localhost:9333 -filer=localhost:8888" 2>/dev/null; }
for b in ochocast-media ochocast-miniature ochocast-profile-picture ochocast-branding; do
  for _ in $(seq 30); do
    weed_sh "s3.bucket.list" | grep -qE "(^|[[:space:]])$b[[:space:]]+size:" && break
    weed_sh "s3.bucket.create -name $b" >/dev/null; sleep 2
  done
done
echo "  buckets ready"

step "Ochocast"
# Installed with chart 0.2 or older: keep its database layout (docs/upgrading.md).
keep=()
if k get secret $rel-postgresql >/dev/null 2>&1 && [ -z "$(k get secret $rel-postgresql -o jsonpath='{.data.postgresPassword}')" ]; then
  keep=(--set postgresql.bundled.superuser=ochocast --set oidc.bundled.database.dedicated=false)
  echo "  existing database from chart 0.2: layout kept"
fi
admins=()
[ -z "${ADMIN_EMAILS:-}" ] || admins=(--set "admins={${ADMIN_EMAILS// /}}")
# OCHOCAST_SIGNUP=true opens self sign-up (read on the first install only; later, the admin console).
helm upgrade --install $rel charts/ochocast -n $ns -f charts/ochocast/examples/values-onprem.yaml ${keep[@]+"${keep[@]}"} \
  ${admins[@]+"${admins[@]}"} \
  --set oidc.bundled.registrationAllowed="${OCHOCAST_SIGNUP:-false}" \
  --set host="$DOMAIN" \
  --set objectStorage.endpoint="https://s3.$DOMAIN:$HTTPS_PORT" \
  --set sfu.kubernetes.host="sfu.$DOMAIN" \
  --set ingress.publicPort="$HTTPS_PORT" \
  --set image.registry=$registry \
  --set image.tag="sha-$app" \
  --wait --timeout 15m
helm test $rel -n $ns >/dev/null && echo "  helm test passed"

cat <<EOF

Ochocast is running.
  Site:       $base
  OBS (WHIP): server https://sfu.$DOMAIN:$HTTPS_PORT/whip?room_id=<track id>&key=<key>
              (both are shown on the track's settings page)
  CA:         $STATE_DIR/ca.crt

On your computer, trust the CA once (macOS):
  scp $(id -un)@$PUBLIC_IP:$STATE_DIR/ca.crt ~/Downloads/ochocast-ca.crt
  sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ~/Downloads/ochocast-ca.crt
Then open $base and sign in. Accounts: Keycloak admin console (NOTES of "helm status $rel -n $ns"),
or rerun a first install with OCHOCAST_SIGNUP=true to let people register themselves.
Administrators: rerun with ADMIN_EMAILS=you@example.org (role given within 5 minutes of sign-in).
Check: infra/onprem/smoke.sh   Load the SFU to watch it scale: infra/onprem/load.sh
EOF

#!/usr/bin/env bash
# Warms the pool: a k3d host cluster with what every tenant shares, done once, off the claim's clock.
# - k3d (k3s: Traefik, local-path storage, metrics-server sampling every 10 s) and a local OCI registry
#   for the chart;
# - the application's images imported into the node (they are private on ghcr.io);
# - Argo CD at the version infra/scaleway/platform/install.sh pins, with an ApplicationSet that gives
#   every cluster labelled ochocast.io/pool-tenant=true its own copy of the chart;
# - every public image a tenant runs (vcluster, PostgreSQL, Valkey...) pulled on the node.
# These run in parallel after the cluster exists.
# Usage: bench/warm-pool/host-up.sh   (k3d, kubectl, helm, docker; host ports 80 and 5055 free)
# Prints the time of each stage. The kubeconfig is written to $POOL_DIR (never your ~/.kube/config).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
: "${POOL_DIR:=$here/.pool}"
mkdir -p "$POOL_DIR"
export KUBECONFIG=$POOL_DIR/kubeconfig
cluster=ochocast-pool registry=ochocast-pool-registry
ARGOCD_VERSION=$(sed -n 's/^ARGOCD_VERSION=//p' "$repo/infra/scaleway/platform/install.sh")
VCLUSTER_CHART=0.38.0
app=$(sed -n 's/^appVersion: "\(.*\)"$/\1/p' "$repo/charts/ochocast/Chart.yaml")
chart_version=$(sed -n 's/^version: //p' "$repo/charts/ochocast/Chart.yaml")
now() { python3 -c 'import time;print(time.time())'; }
t0=$(now)
stage() { printf '%7.1f s  %s\n' "$(python3 -c "print($(now)-$t0)")" "$1"; }

k3d cluster create $cluster -p "80:80@loadbalancer" --registry-create "$registry:0.0.0.0:5055" --wait \
  --kubeconfig-update-default=false --kubeconfig-switch-context=false >"$POOL_DIR/k3d.log" 2>&1
k3d kubeconfig get $cluster >"$KUBECONFIG"
stage "k3d cluster and registry"

# The rest is independent: each part runs in the background and prints its own line when done.
for i in ochocast-frontend ochocast-backend live-recorder sfu-controlplane sfu; do
  docker image inspect "ghcr.io/ochocast/ochocast-deploy/$i:$app" >/dev/null
done
# k3d can report "Successfully imported" when its tarball was lost (run 50089999108: "ctr: open
# /k3d/images/...tar: no such file or directory", the import racing the tools node k3d had just used
# to create the cluster): each image is checked on the node, and the import retried.
import_checked() {
  local try img missing
  for try in 1 2 3; do
    k3d image import -c $cluster "$@" >>"$POOL_DIR/import.log" 2>&1
    missing=
    for img in "$@"; do
      docker exec k3d-$cluster-server-0 crictl inspecti "$img" >/dev/null 2>&1 || missing="$missing $img"
    done
    [ -z "$missing" ] && return 0
    echo "import $try: not on the node:$missing" >>"$POOL_DIR/import.log"; sleep 2
  done
  echo "images not imported after 3 tries:$missing" >&2; return 1
}
images() {
  import_checked ghcr.io/ochocast/ochocast-deploy/{ochocast-frontend,ochocast-backend,live-recorder,sfu-controlplane,sfu}:$app
  docker build -q -t ochocast-keycloak-pool:local "$here/keycloak" >/dev/null
  import_checked ochocast-keycloak-pool:local
  stage "application images imported ($app), Keycloak built for the pool"
}
charts() {
  helm package "$repo/charts/ochocast" -d "$POOL_DIR" >/dev/null
  helm push "$POOL_DIR/ochocast-$chart_version.tgz" oci://localhost:5055/charts --plain-http >/dev/null 2>&1
  [ -f "$POOL_DIR/vcluster-$VCLUSTER_CHART.tgz" ] \
    || helm pull --repo https://charts.loft.sh vcluster --version $VCLUSTER_CHART -d "$POOL_DIR"
  stage "chart $chart_version in the pool's registry"
}
# Every public image a tenant runs, pulled on the node now rather than during the first claim.
prepull() {
  local s3 img
  s3=$(sed -n 's/^ *image: \(chrislusf\/seaweedfs.*\)$/\1/p' "$repo/compose/docker-compose.yml" | head -1)
  for img in $( { helm template vc "$POOL_DIR/vcluster-$VCLUSTER_CHART.tgz" -f "$here/vcluster-values.yaml"
                  helm template ochocast "$repo/charts/ochocast" -f "$here/tenant-values.yaml" --set host=t.ochocast.test \
                    --set objectStorage.endpoint=http://s3.t.ochocast.test --set sfu.kubernetes.host=sfu.t.ochocast.test
                } | sed -n 's/^ *image: "*\([^"]*\)"*$/\1/p' | grep -vE '^(ghcr.io/ochocast/|ochocast-keycloak-pool)' | sort -u) "$s3"; do
    docker exec k3d-$cluster-server-0 crictl pull "$img" >>"$POOL_DIR/prepull.log" 2>&1 &
  done
  wait
  stage "public images pulled on the node"
}
argocd() {
  # k3s's metrics-server samples every 10 s instead of 15 s: an HPA shows a value sooner after a pod
  # starts. metrics-server refuses a resolution not above its kubelet request timeout (10 s by default),
  # so that timeout becomes 5 s (a scrape on this one node takes well under a second).
  until kubectl -n kube-system get deploy metrics-server >/dev/null 2>&1; do sleep 1; done
  kubectl -n kube-system get deploy metrics-server -o json \
    | jq '.spec.template.spec.containers[0].args |= (map(select(startswith("--metric-resolution") or startswith("--kubelet-request-timeout") | not))
          + ["--metric-resolution=10s", "--kubelet-request-timeout=5s"])' \
    | kubectl replace -f - >"$POOL_DIR/metrics-server.log" 2>&1
  kubectl create namespace argocd >/dev/null
  kubectl apply -n argocd --server-side \
    -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" >/dev/null
  # Pool tuning: look at the Git/Helm sources every 20 s instead of 3 min (a claim never waits for it:
  # a new cluster Secret creates its Application at once).
  kubectl -n argocd patch configmap argocd-cm --type merge -p '{"data":{"timeout.reconciliation":"20s"}}' >/dev/null
  kubectl -n argocd rollout status deploy/argocd-repo-server --timeout=5m >/dev/null
  kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=5m >/dev/null
  kubectl -n argocd rollout status deploy/argocd-applicationset-controller --timeout=5m >/dev/null
  kubectl -n kube-system rollout status deploy/metrics-server --timeout=5m >/dev/null
  stage "Argo CD $ARGOCD_VERSION, metrics-server every 10 s"
}
images & p1=$!
argocd & p2=$!
charts   # seconds; the pre-pull reads the vcluster chart it fetches
prepull & p3=$!
fail=
for p in $p1 $p2 $p3; do wait $p || fail=1; done
[ -z "$fail" ] || { echo "the pool failed: see $POOL_DIR/*.log"; exit 1; }

values=$(sed 's/^/            /' "$here/tenant-values.yaml")
kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: pool-charts
  namespace: argocd
  labels: { argocd.argoproj.io/secret-type: repository }
stringData:
  type: helm
  name: pool-charts
  url: $registry:5000/charts
  enableOCI: "true"
  insecureOCIForceHttp: "true"
---
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata:
  name: ochocast-tenants
  namespace: argocd
spec:
  goTemplate: true
  goTemplateOptions: ["missingkey=error"]
  generators:
    - clusters:
        selector:
          matchLabels: { ochocast.io/pool-tenant: "true" }
  template:
    metadata:
      name: 'ochocast-{{.name}}'
    spec:
      project: default
      source:
        repoURL: $registry:5000/charts
        chart: ochocast
        targetRevision: "$chart_version"
        helm:
          releaseName: ochocast
          parameters:
            - { name: host, value: '{{index .metadata.annotations "ochocast.io/host"}}' }
            - { name: objectStorage.endpoint, value: 'http://s3.{{index .metadata.annotations "ochocast.io/host"}}' }
            - { name: sfu.kubernetes.host, value: 'sfu.{{index .metadata.annotations "ochocast.io/host"}}' }
          values: |
$values
      destination:
        server: '{{.server}}'
        namespace: ochocast
      syncPolicy:
        automated: { prune: true, selfHeal: true }
        retry: { limit: 20, backoff: { duration: 5s, factor: 1, maxDuration: 5s } }
EOF
stage "ApplicationSet for tenants"
echo "pool ready: KUBECONFIG=$KUBECONFIG"

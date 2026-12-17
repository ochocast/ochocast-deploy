#!/usr/bin/env bash
# Warms the pool: a k3d host cluster with what every tenant shares, done once, off the claim's clock.
# - k3d (k3s: Traefik, metrics-server, local-path storage) and a local OCI registry for the chart;
# - the application's images imported into the node (they are private on ghcr.io);
# - Argo CD at the version infra/scaleway/platform/install.sh pins, with an ApplicationSet that gives
#   every cluster labelled ochocast.io/pool-tenant=true its own copy of the chart;
# - one throwaway claim, so that every public image (vcluster, Postgres, Keycloak...) is on the node.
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

for i in ochocast-frontend ochocast-backend live-recorder sfu-controlplane sfu; do
  docker image inspect "ghcr.io/ochocast/ochocast-deploy/$i:$app" >/dev/null
done
k3d image import -c $cluster ghcr.io/ochocast/ochocast-deploy/{ochocast-frontend,ochocast-backend,live-recorder,sfu-controlplane,sfu}:$app \
  >"$POOL_DIR/import.log" 2>&1
docker build -q -t ochocast-keycloak-pool:local "$here/keycloak" >/dev/null
k3d image import -c $cluster ochocast-keycloak-pool:local >>"$POOL_DIR/import.log" 2>&1
stage "application images imported ($app), Keycloak built for the pool"

helm package "$repo/charts/ochocast" -d "$POOL_DIR" >/dev/null
helm push "$POOL_DIR/ochocast-$chart_version.tgz" oci://localhost:5055/charts --plain-http >/dev/null 2>&1
[ -f "$POOL_DIR/vcluster-$VCLUSTER_CHART.tgz" ] \
  || helm pull --repo https://charts.loft.sh vcluster --version $VCLUSTER_CHART -d "$POOL_DIR"
stage "chart $chart_version in the pool's registry"

kubectl create namespace argocd >/dev/null
kubectl apply -n argocd --server-side \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" >/dev/null
# Pool tuning: look at the Git/Helm sources every 20 s instead of 3 min (a claim never waits for it:
# a new cluster Secret creates its Application at once).
kubectl -n argocd patch configmap argocd-cm --type merge -p '{"data":{"timeout.reconciliation":"20s"}}' >/dev/null
kubectl -n argocd rollout status deploy/argocd-repo-server --timeout=5m >/dev/null
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=5m >/dev/null
kubectl -n argocd rollout status deploy/argocd-applicationset-controller --timeout=5m >/dev/null
stage "Argo CD $ARGOCD_VERSION"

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

#!/usr/bin/env bash
# Installs the cluster platform, pinned: Traefik (ingress, replaces the retired ingress-nginx),
# cert-manager, Sealed Secrets, metrics-server (for the autoscalers), the Scaleway CSI driver
# (StorageClass scw-bssd, so databases, recordings and SFU state survive restarts), Argo CD, and
# optionally kube-prometheus-stack (Prometheus, Alertmanager, Grafana) for the chart's alerts, the
# Let's Encrypt issuer and the private CA of the environments' internal HTTPS.
# Usage: ACME_EMAIL=you@example.org KUBECONFIG=~/.kube/ochocast.yaml \
#        CSI_SCW_ACCESS_KEY=... CSI_SCW_SECRET_KEY=... CSI_SCW_PROJECT_ID=... [CSI_SCW_ZONE=fr-par-1] \
#        [MONITORING=1] ./install.sh
# The CSI key needs the Instances and Block Storage permission sets on the cluster's project.
set -euo pipefail
: "${ACME_EMAIL:?set ACME_EMAIL, the contact address Let's Encrypt uses}"
: "${CSI_SCW_ACCESS_KEY:?set CSI_SCW_ACCESS_KEY (Scaleway API key for the CSI driver)}"
: "${CSI_SCW_SECRET_KEY:?set CSI_SCW_SECRET_KEY}"
: "${CSI_SCW_PROJECT_ID:?set CSI_SCW_PROJECT_ID (the cluster's project)}"
cd "$(dirname "$0")"

TRAEFIK_CHART=41.6.1
CERT_MANAGER_CHART=v1.19.2
SEALED_SECRETS_CHART=2.18.0
METRICS_SERVER_CHART=3.14.0
SCALEWAY_CSI_CHART=0.2.2
KUBE_PROMETHEUS_STACK_CHART=92.8.0
ARGOCD_VERSION=v3.2.6

helm repo add traefik https://traefik.github.io/charts >/dev/null
helm repo add jetstack https://charts.jetstack.io >/dev/null
helm repo add sealed-secrets https://bitnami.github.io/sealed-secrets >/dev/null
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ >/dev/null
helm repo add scaleway https://helm.scw.cloud/ >/dev/null
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null
helm repo update >/dev/null

# Talos enforces Pod Security "baseline" in every namespace. These three need host access: Traefik
# (hostNetwork, ports 80/443), the CSI node plugin (privileged, mounts volumes) and node-exporter
# (host network and PID). Everything else stays at baseline.
for ns in traefik scaleway-csi monitoring; do
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl label namespace "$ns" pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
done

# No cloud load balancer: Traefik listens on 80/443 of every node (hostNetwork), and redirects
# HTTP to HTTPS (Let's Encrypt follows the redirect for its HTTP-01 checks).
helm upgrade --install traefik traefik/traefik -n traefik --create-namespace \
  --version "$TRAEFIK_CHART" -f traefik-values.yaml --wait

helm upgrade --install cert-manager jetstack/cert-manager -n cert-manager --create-namespace \
  --version "$CERT_MANAGER_CHART" --set crds.enabled=true --wait

helm upgrade --install sealed-secrets sealed-secrets/sealed-secrets -n kube-system \
  --version "$SEALED_SECRETS_CHART" --set fullnameOverride=sealed-secrets-controller --wait

# Talos kubelets serve self-signed certificates.
helm upgrade --install metrics-server metrics-server/metrics-server -n kube-system \
  --version "$METRICS_SERVER_CHART" --set 'args={--kubelet-insecure-tls}' --wait

kubectl create namespace scaleway-csi --dry-run=client -o yaml | kubectl apply -f -
kubectl -n scaleway-csi create secret generic scaleway-csi \
  --from-literal=SCW_ACCESS_KEY="$CSI_SCW_ACCESS_KEY" --from-literal=SCW_SECRET_KEY="$CSI_SCW_SECRET_KEY" \
  --from-literal=SCW_DEFAULT_PROJECT_ID="$CSI_SCW_PROJECT_ID" --from-literal=SCW_DEFAULT_ZONE="${CSI_SCW_ZONE:-fr-par-1}" \
  --dry-run=client -o yaml | kubectl apply -f -
helm upgrade --install scaleway-csi scaleway/scaleway-csi -n scaleway-csi \
  --version "$SCALEWAY_CSI_CHART" -f scaleway-csi-values.yaml --wait

if [ -n "${MONITORING:-}" ]; then
  helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack -n monitoring \
    --create-namespace --version "$KUBE_PROMETHEUS_STACK_CHART" -f monitoring-values.yaml --wait --timeout 15m
fi

kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -n argocd --server-side \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

sed "s|ACME_EMAIL|${ACME_EMAIL}|" cluster-issuer.yaml | kubectl apply -f -
# Private CA for each environment's internal HTTPS (chart internalTLS, see internal-ca.yaml).
kubectl apply -f internal-ca.yaml

echo
echo "Platform ready. Back up the Sealed Secrets key now (you need it to restore the cluster):"
echo "  kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-secrets-key.yaml"
echo "  (store it encrypted, outside Git)"

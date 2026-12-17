#!/usr/bin/env bash
# Installs the cluster platform, pinned: Traefik (ingress, replaces the retired ingress-nginx),
# cert-manager, Sealed Secrets, metrics-server (for the autoscalers), the Scaleway CSI driver
# (StorageClass scw-bssd, so databases, recordings and SFU state survive restarts), Argo CD, and
# optionally kube-prometheus-stack (Prometheus, Alertmanager, Grafana) for the chart's alerts, the
# Let's Encrypt issuer and the private CA of the environments' internal HTTPS.
# Usage: ACME_EMAIL=you@example.org KUBECONFIG=~/.kube/ochocast.yaml \
#        CSI_SCW_ACCESS_KEY=... CSI_SCW_SECRET_KEY=... CSI_SCW_PROJECT_ID=... [CSI_SCW_ZONE=fr-par-1] \
#        [MONITORING=1 ALERT_SLACK_WEBHOOK_URL=... [ALERT_HEARTBEAT_URL=...]] ./install.sh
# The CSI key needs the Instances and Block Storage permission sets on the cluster's project.
# MONITORING=1 needs somewhere to send the alerts (alerting-values.sh): ALERT_SLACK_WEBHOOK_URL, or
# ALERT_ROUTING=none to install Prometheus with alerts nobody receives (they show in Alertmanager only).
set -euo pipefail
: "${ACME_EMAIL:?set ACME_EMAIL, the contact address Let's Encrypt uses}"
: "${CSI_SCW_ACCESS_KEY:?set CSI_SCW_ACCESS_KEY (Scaleway API key for the CSI driver)}"
: "${CSI_SCW_SECRET_KEY:?set CSI_SCW_SECRET_KEY}"
: "${CSI_SCW_PROJECT_ID:?set CSI_SCW_PROJECT_ID (the cluster's project)}"
if [ -n "${MONITORING:-}" ] && [ -z "${ALERT_SLACK_WEBHOOK_URL:-}" ] && [ "${ALERT_ROUTING:-}" != none ]; then
  echo "MONITORING=1: set ALERT_SLACK_WEBHOOK_URL (where alerts go), or ALERT_ROUTING=none to send them nowhere" >&2
  exit 1
fi
cd "$(dirname "$0")"

TRAEFIK_CHART=41.6.1
CERT_MANAGER_CHART=v1.19.2
SEALED_SECRETS_CHART=2.18.0
METRICS_SERVER_CHART=3.14.0
SCALEWAY_CSI_CHART=0.2.2
KUBE_PROMETHEUS_STACK_CHART=92.8.0
ARGOCD_VERSION=v3.2.6

# The releases do not depend on each other: they install in parallel, each logging to
# $LOGS/<release>.log, and the script waits for all of them. Charts come straight from their
# repositories (--repo), so no `helm repo add` or `helm repo update` is needed. The monitoring stack's
# volumes wait for the CSI driver installed alongside it; its 15 min timeout covers that.
LOGS=$(mktemp -d)
pids=() names=()
run() { local name=$1; shift; "$@" >"$LOGS/$name.log" 2>&1 & pids+=($!); names+=("$name"); }

# Talos enforces Pod Security "baseline" in every namespace. These three need host access: Traefik
# (hostNetwork, ports 80/443), the CSI node plugin (privileged, mounts volumes) and node-exporter
# (host network and PID). Everything else stays at baseline.
for ns in traefik scaleway-csi monitoring; do
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl label namespace "$ns" pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
done

# No cloud load balancer: Traefik listens on 80/443 of every node (hostNetwork), and redirects
# HTTP to HTTPS (Let's Encrypt follows the redirect for its HTTP-01 checks).
run traefik helm upgrade --install traefik traefik --repo https://traefik.github.io/charts -n traefik \
  --create-namespace --version "$TRAEFIK_CHART" -f traefik-values.yaml --wait

run cert-manager helm upgrade --install cert-manager cert-manager --repo https://charts.jetstack.io \
  -n cert-manager --create-namespace --version "$CERT_MANAGER_CHART" --set crds.enabled=true --wait

run sealed-secrets helm upgrade --install sealed-secrets sealed-secrets --repo https://bitnami.github.io/sealed-secrets \
  -n kube-system --version "$SEALED_SECRETS_CHART" --set fullnameOverride=sealed-secrets-controller --wait

# Talos kubelets serve self-signed certificates.
run metrics-server helm upgrade --install metrics-server metrics-server --repo https://kubernetes-sigs.github.io/metrics-server/ \
  -n kube-system --version "$METRICS_SERVER_CHART" --set 'args={--kubelet-insecure-tls}' --wait

kubectl create namespace scaleway-csi --dry-run=client -o yaml | kubectl apply -f -
kubectl -n scaleway-csi create secret generic scaleway-csi \
  --from-literal=SCW_ACCESS_KEY="$CSI_SCW_ACCESS_KEY" --from-literal=SCW_SECRET_KEY="$CSI_SCW_SECRET_KEY" \
  --from-literal=SCW_DEFAULT_PROJECT_ID="$CSI_SCW_PROJECT_ID" --from-literal=SCW_DEFAULT_ZONE="${CSI_SCW_ZONE:-fr-par-1}" \
  --dry-run=client -o yaml | kubectl apply -f -
run scaleway-csi helm upgrade --install scaleway-csi scaleway-csi --repo https://helm.scw.cloud/ -n scaleway-csi \
  --version "$SCALEWAY_CSI_CHART" -f scaleway-csi-values.yaml --wait

if [ -n "${MONITORING:-}" ]; then
  kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
  alerting=()
  if [ -n "${ALERT_SLACK_WEBHOOK_URL:-}" ]; then
    # The receivers' URLs go into a Secret through files, never on a command line or in the values.
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    mkdir "$work/receivers"
    (umask 077
     printf %s "$ALERT_SLACK_WEBHOOK_URL" >"$work/receivers/slack-webhook-url"
     if [ -n "${ALERT_HEARTBEAT_URL:-}" ]; then printf %s "$ALERT_HEARTBEAT_URL" >"$work/receivers/heartbeat-url"; fi)
    kubectl -n monitoring create secret generic alertmanager-receivers --from-file="$work/receivers" \
      --dry-run=client -o yaml | kubectl apply -f -
    ./alerting-values.sh >"$work/alerting-values.yaml"
    alerting=(-f "$work/alerting-values.yaml")
    [ -n "${ALERT_HEARTBEAT_URL:-}" ] \
      || echo "No ALERT_HEARTBEAT_URL: nobody will know if Prometheus or Alertmanager stops." >&2
  fi
  run kube-prometheus-stack helm upgrade --install kube-prometheus-stack kube-prometheus-stack \
    --repo https://prometheus-community.github.io/helm-charts -n monitoring \
    --version "$KUBE_PROMETHEUS_STACK_CHART" -f monitoring-values.yaml ${alerting[@]+"${alerting[@]}"} --wait --timeout 15m
fi

kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
run argocd kubectl apply -n argocd --server-side \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

failed=
for i in "${!pids[@]}"; do
  if wait "${pids[$i]}"; then echo "${names[$i]}: done"
  else echo "${names[$i]}: FAILED, last lines of $LOGS/${names[$i]}.log:"; tail -20 "$LOGS/${names[$i]}.log"; failed=1; fi
done
[ -z "$failed" ] || exit 1

# These need cert-manager's webhook, ready since its release above waited for it.
sed "s|ACME_EMAIL|${ACME_EMAIL}|" cluster-issuer.yaml | kubectl apply -f -
# Private CA for each environment's internal HTTPS (chart internalTLS, see internal-ca.yaml).
kubectl apply -f internal-ca.yaml

echo
echo "Platform ready. Back up the Sealed Secrets key now (you need it to restore the cluster):"
echo "  kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-secrets-key.yaml"
echo "  (store it encrypted, outside Git)"
if [ -n "${ALERT_SLACK_WEBHOOK_URL:-}" ]; then
  echo "Check that alerts reach you (a test alert, resolved after 5 minutes):"
  echo "  kubectl -n monitoring exec alertmanager-kube-prometheus-stack-alertmanager-0 -c alertmanager -- \\"
  echo "    amtool alert add OchocastTestAlert severity=warning --annotation=summary='Test alert, please ignore' \\"
  echo "    --alertmanager.url=http://localhost:9093"
fi

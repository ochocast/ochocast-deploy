#!/usr/bin/env bash
# Installs the cluster platform with the versions the reference instance runs (read on the live
# cluster in September 2026): ingress-nginx, cert-manager, Sealed Secrets, Argo CD.
# Usage: ACME_EMAIL=you@example.org KUBECONFIG=~/.kube/ochocast.yaml ./install.sh
set -euo pipefail
: "${ACME_EMAIL:?set ACME_EMAIL, the contact address Let's Encrypt uses}"
cd "$(dirname "$0")"

INGRESS_NGINX_CHART=4.14.1
CERT_MANAGER_CHART=v1.19.2
SEALED_SECRETS_CHART=2.18.0
ARGOCD_VERSION=v3.2.6

helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx >/dev/null
helm repo add jetstack https://charts.jetstack.io >/dev/null
helm repo add sealed-secrets https://bitnami-labs.github.io/sealed-secrets >/dev/null
helm repo update >/dev/null

# No cloud load balancer: the controller listens on 80/443 of every node (hostNetwork).
helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx -n ingress-nginx --create-namespace \
  --version "$INGRESS_NGINX_CHART" \
  --set controller.kind=DaemonSet \
  --set controller.hostNetwork=true \
  --set controller.dnsPolicy=ClusterFirstWithHostNet \
  --set controller.service.type=ClusterIP \
  --wait

helm upgrade --install cert-manager jetstack/cert-manager -n cert-manager --create-namespace \
  --version "$CERT_MANAGER_CHART" --set crds.enabled=true --wait

helm upgrade --install sealed-secrets sealed-secrets/sealed-secrets -n kube-system \
  --version "$SEALED_SECRETS_CHART" --set fullnameOverride=sealed-secrets-controller --wait

kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -n argocd --server-side \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

sed "s|ACME_EMAIL|${ACME_EMAIL}|" cluster-issuer.yaml | kubectl apply -f -

echo
echo "Platform ready. Back up the Sealed Secrets key now (you need it to restore the cluster):"
echo "  kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-secrets-key.yaml"
echo "  (store it encrypted, outside Git)"

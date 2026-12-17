#!/usr/bin/env bash
# Starts tenant n's virtual cluster ahead of a claim (a deeper pool: claim.sh then only deploys).
# Usage: bench/warm-pool/pool-fill.sh <n> [--no-wait]   (claim.sh runs it itself when the pool is empty)
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
: "${POOL_DIR:=$here/.pool}"
export KUBECONFIG=$POOL_DIR/kubeconfig
n=${1:?usage: pool-fill.sh <n> [--no-wait]} ns=pool-$1 vc=vc-$1
helm install $vc "$POOL_DIR/vcluster-0.38.0.tgz" -n $ns --create-namespace -f "$here/vcluster-values.yaml" \
  --set exportKubeConfig.server=https://$vc.$ns.svc:443 --set "controlPlane.proxy.extraSANs={$vc.$ns.svc}" \
  >"$POOL_DIR/$vc-helm.log" 2>&1 || { echo "vcluster install failed"; tail -5 "$POOL_DIR/$vc-helm.log"; exit 1; }
[ "${2:-}" = --no-wait ] && exit 0
kubectl -n $ns rollout status statefulset/$vc --timeout=10m >/dev/null

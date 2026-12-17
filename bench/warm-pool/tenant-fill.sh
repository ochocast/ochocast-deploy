#!/usr/bin/env bash
# Fills the pool with one tenant already deployed (the deepest pool): claim.sh deploys tenant n and
# keeps it, then its namespace is marked free for handover.sh. Not timed as a claim: in a pool this
# runs before anyone asks, and again after each handover to refill.
# Usage: bench/warm-pool/tenant-fill.sh <n>   (FILL_OUT=<file>.csv: claim.sh's line for the fill)
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
: "${POOL_DIR:=$here/.pool}"
export POOL_DIR KUBECONFIG=$POOL_DIR/kubeconfig
n=${1:?usage: tenant-fill.sh <n>}
if ! OUT=${FILL_OUT:-} TRACE='' "$here/claim.sh" "$n" keep | sed 's/^claim /fill /'; then
  # A failed fill leaves nothing behind (claim.sh keeps the tenant when told to keep it).
  kubectl -n argocd delete secret cluster-vc-$n --ignore-not-found >/dev/null 2>&1
  kubectl -n argocd delete application ochocast-vc-$n --ignore-not-found --wait=false >/dev/null 2>&1
  helm uninstall vc-$n -n pool-$n >/dev/null 2>&1
  kubectl -n pool-$n delete pods --all --force --grace-period=0 >/dev/null 2>&1
  kubectl delete namespace pool-$n --wait=false >/dev/null 2>&1
  exit 1
fi
kubectl label namespace pool-$n ochocast.io/pool-state=free --overwrite >/dev/null

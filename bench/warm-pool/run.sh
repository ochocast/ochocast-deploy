#!/usr/bin/env bash
# Alternates claims on an empty pool ("cold": the virtual cluster starts on the clock) and on a deeper
# pool ("prestarted": pool-fill.sh started it before), one tenant at a time, so both see the same machine.
# Usage: OUT=claims.csv bench/warm-pool/run.sh <rounds> [first n]
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
: "${POOL_DIR:=$here/.pool}"
export POOL_DIR KUBECONFIG=$POOL_DIR/kubeconfig
rounds=${1:?usage: run.sh <rounds> [first n]} n=${2:-10}
settle() { while kubectl get ns pool-$1 >/dev/null 2>&1; do sleep 2; done; sleep ${SETTLE:-30}; }
for _ in $(seq "$rounds"); do
  echo "load: $(uptime | sed 's/.*averages*: //')"
  "$here/claim.sh" $n; settle $n; n=$((n+1))
  "$here/pool-fill.sh" $n && sleep ${SETTLE:-30}
  echo "load: $(uptime | sed 's/.*averages*: //')"
  "$here/claim.sh" $n; settle $n; n=$((n+1))
done

#!/usr/bin/env bash
# The same platform from nothing, for comparison with a claim: no pool, no cached image. Removes the
# pool if there is one, then times host-up.sh followed by the first claim on that new pool (every
# public image is pulled then). The application's images are imported from the local Docker, as a
# pull from a registry would bring them. The pool is left running afterwards.
# Usage: bench/warm-pool/cold.sh   (OUT=<file>.csv appends: host_up,first_claim,total)
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
: "${OUT:=}"
export POOL_DIR=${COLD_POOL_DIR:-$(mktemp -d)}
now() { python3 -c 'import time;print(time.time())'; }
k3d cluster delete ochocast-pool >/dev/null 2>&1
docker rm -f ochocast-pool-registry >/dev/null 2>&1
t0=$(now)
"$here/host-up.sh" || exit 1
t1=$(now)
"$here/claim.sh" 1 || exit 1
t2=$(now)
read -r up claim total < <(python3 -c "print(round($t1-$t0,1), round($t2-$t1,1), round($t2-$t0,1))")
echo "cold: pool $up s + first claim $claim s = $total s"
[ -n "$OUT" ] && echo "$up,$claim,$total" >>"$OUT"
exit 0

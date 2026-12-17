#!/usr/bin/env bash
# Hands a tenant already deployed (tenant-fill.sh) to a customer, and times it until the customer can
# use it. The deploy happened before the request; this is what is left when someone asks:
#   claimed: one free tenant is taken, safely if two handovers race (the namespace's label is changed
#            only at the resourceVersion read, so the second one fails and takes another);
#   api:     the tenant's Kubernetes API answers (for the checks below);
#   access:  the customer's first account exists in the tenant's realm, and logging in with it
#            returns a token;
#   then the same "ready" as claim.sh, checked again: Argo CD Synced and Healthy, the site 200 on its
#   public name, Keycloak's issuer, every HPA reading CPU.
# The tenant keeps the public name it was filled with (t<n>.ochocast.test).
# Usage: bench/warm-pool/handover.sh [keep]   (without "keep" the tenant is released after timing;
#        OUT=<file>.csv appends: n,claimed,api,account,login,synced_healthy,site,issuer,hpa,ready)
# The account's password is random, made here, used once to log in and never printed or kept: only for
# a thrown-away tenant (AGENTS.md, rule 4: a real handover would send the customer a link to set it).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
: "${POOL_DIR:=$here/.pool}" "${OUT:=}" "${TIMEOUT:=120}"
export KUBECONFIG=$POOL_DIR/kubeconfig
keep=${1:-}
now() { python3 -c 'import time;print(time.time())'; }
el() { python3 -c "print(round($(now)-$t0,1))"; }

t0=$(now)
# 1. Take a free tenant.
ns=
for cand in $(kubectl get namespace -l ochocast.io/pool-state=free -o jsonpath='{range .items[*]}{.metadata.name}:{.metadata.resourceVersion}{" "}{end}'); do
  if kubectl label namespace "${cand%%:*}" ochocast.io/pool-state=claimed --overwrite \
       --resource-version="${cand##*:}" >/dev/null 2>&1; then ns=${cand%%:*}; break; fi
done
[ -n "$ns" ] || { echo "no free tenant in the pool (fill one with tenant-fill.sh)"; exit 1; }
t_claim=$(el)
n=${ns#pool-} vc=vc-${ns#pool-} host=t${ns#pool-}.ochocast.test
vk=$POOL_DIR/$vc.kubeconfig
pf=
release() {
  [ -n "$pf" ] && kill "$pf" 2>/dev/null
  [ -n "$keep" ] && return
  kubectl -n argocd delete secret "cluster-$vc" --ignore-not-found >/dev/null 2>&1
  kubectl -n argocd delete application "ochocast-$vc" --ignore-not-found --wait=false >/dev/null 2>&1
  helm uninstall $vc -n $ns >/dev/null 2>&1
  kubectl -n $ns delete pods --all --force --grace-period=0 >/dev/null 2>&1
  kubectl delete namespace $ns --wait=false >/dev/null 2>&1
}
trap release EXIT

# 2. The tenant's API, through a port-forward on a free local port (as claim.sh).
# The port-forward is restarted if it stops (kubectl ends it on some stream errors).
port=$(python3 -c 'import socket;s=socket.socket();s.bind(("",0));print(s.getsockname()[1])')
start_pf() { kubectl -n $ns port-forward svc/$vc $port:443 >>"$POOL_DIR/handover-$n.pf.log" 2>&1 & pf=$!; }
start_pf
kubectl -n $ns get secret vc-$vc -o jsonpath='{.data.config}' | base64 -d \
  | sed "s#server: .*#server: https://localhost:$port#" >"$vk"
v() { kill -0 "$pf" 2>/dev/null || { start_pf; sleep 0.3; }; kubectl --kubeconfig "$vk" "$@"; }
until v get --raw /readyz >/dev/null 2>&1; do
  python3 -c "import sys; sys.exit(0 if $(el) > $TIMEOUT else 1)" && { echo "TIMEOUT: tenant API"; exit 1; }
  sleep 0.1
done
t_api=$(el)

# 3. The customer's first account, made by kcadm.sh inside the Keycloak pod (the admin API is not
# public, and the admin password stays in the pod), then a login with it on the public realm. The exec
# goes to the pod's copy on the host (vcluster names it <pod>-x-<namespace>-x-<vcluster>), not through
# the port-forward.
curl_() { curl -s --max-time 5 --resolve "$host:80:127.0.0.1" "$@"; }
kc=http://$host/auth
kpod=$(v -n ochocast get pod -l app.kubernetes.io/component=keycloak --field-selector=status.phase=Running \
  -o jsonpath='{.items[0].metadata.name}')
user_pw=$(openssl rand -hex 24)
printf '%s\n' "$user_pw" | kubectl -n $ns exec -i "$kpod-x-ochocast-x-$vc" -c keycloak -- bash -c 'read -r pw
  exec /opt/keycloak/bin/kcadm.sh create users -r ochocast --no-config --server http://localhost:8080/auth \
    --realm master --user admin --password "$KC_BOOTSTRAP_ADMIN_PASSWORD" -s username=owner -s enabled=true \
    -s email=owner@'"$host"' -s emailVerified=true -s firstName=Tenant -s lastName=Owner \
    -s "credentials=[{\"type\":\"password\",\"value\":\"$pw\",\"temporary\":false}]"' >/dev/null 2>"$POOL_DIR/handover-$n.err" \
  || { echo "creating the customer's account failed:"; tail -3 "$POOL_DIR/handover-$n.err"; exit 1; }
t_account=$(el)
login=$(printf 'grant_type=password&client_id=admin-cli&username=owner&password=%s' "$user_pw" \
  | curl_ --data @- $kc/realms/ochocast/protocol/openid-connect/token | jq -r '.access_token // empty')
unset user_pw
[ -n "$login" ] || { echo "the customer's login failed"; exit 1; }
unset login
t_login=$(el)

# 4. Ready, checked again (the tenant was ready when it was filled; this proves it still is).
t_sync='' t_site='' t_iss='' t_hpa=''
while :; do
  [ -z "$t_sync" ] && [ "$(kubectl -n argocd get application ochocast-$vc -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)" = Synced/Healthy ] && t_sync=$(el)
  [ -z "$t_site" ] && [ "$(curl_ -o /dev/null -w '%{http_code}' http://$host/)" = 200 ] && t_site=$(el)
  [ -z "$t_iss" ] && curl_ $kc/realms/ochocast/.well-known/openid-configuration \
    | grep -q "\"issuer\":\"$kc/realms/ochocast\"" && t_iss=$(el)
  if [ -z "$t_hpa" ]; then
    h=$(v -n ochocast get hpa -o json 2>/dev/null | jq '[.items[] | (.status.currentMetrics // [])[0].resource.current.averageUtilization != null] | (length > 0 and all)')
    [ "$h" = true ] && t_hpa=$(el)
  fi
  [ -n "$t_sync" ] && [ -n "$t_site" ] && [ -n "$t_iss" ] && [ -n "$t_hpa" ] && break
  if python3 -c "import sys; sys.exit(0 if $(el) > $TIMEOUT else 1)"; then
    echo "TIMEOUT after $TIMEOUT s: synced=$t_sync site=$t_site issuer=$t_iss hpa=$t_hpa"
    v -n ochocast get hpa 2>&1 | head -5; tail -5 "$POOL_DIR/handover-$n.pf.log"; exit 1
  fi
  sleep 0.2
done
ready=$(el)
echo "handover $n (filled): claimed $t_claim s | API $t_api | account $t_account | login $t_login | Synced/Healthy $t_sync | site $t_site | issuer $t_iss | HPAs reading $t_hpa | READY $ready s"
[ -n "$OUT" ] && echo "$n,$t_claim,$t_api,$t_account,$t_login,$t_sync,$t_site,$t_iss,$t_hpa,$ready" >>"$OUT"
exit 0

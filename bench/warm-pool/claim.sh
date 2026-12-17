#!/usr/bin/env bash
# Claims one tenant from the warm pool (host-up.sh) and times it until the platform is usable:
#   start: the virtual cluster's install, or with a virtual cluster already started by pool-fill.sh
#          (a deeper pool), the claim itself;
#   ready: Argo CD reports the tenant's application Synced and Healthy, the site answers 200 on its
#          public name, Keycloak serves the ochocast realm with the public issuer, and every HPA in
#          the tenant reads a current CPU value.
# Usage: bench/warm-pool/claim.sh <n> [keep]   (tenant t<n>.ochocast.test; without "keep" it is released
#        after timing; OUT=<file>.csv appends: n,mode,vcluster_api,secrets,app_created,synced_healthy,site,
#        issuer,hpa,ready). TRACE=1 also logs when each pod is ready, when the metrics API first
#        lists it (tenant and host), and when each HPA is created, changes condition and first shows a
#        value, then prints that timeline with the HPAs' conditions and events (slows the probe loop).
# The tenant's Secrets get random values made here and never printed: acceptable only because the
# tenant is thrown away (AGENTS.md, rule 4: a real environment's Secrets come from a person or an
# in-cluster generator).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
: "${POOL_DIR:=$here/.pool}" "${OUT:=}" "${TIMEOUT:=900}"
export KUBECONFIG=$POOL_DIR/kubeconfig
n=${1:?usage: claim.sh <n> [keep]} keep=${2:-}
ns=pool-$n vc=vc-$n host=t$n.ochocast.test
vk=$POOL_DIR/$vc.kubeconfig
s3_image=$(sed -n 's/^ *image: \(chrislusf\/seaweedfs.*\)$/\1/p' "$here/../../compose/docker-compose.yml" | head -1)
now() { python3 -c 'import time;print(time.time())'; }
el() { python3 -c "print(round($(now)-$t0,1))"; }
pf=
release() {
  [ -n "$pf" ] && kill "$pf" 2>/dev/null
  [ -n "$keep" ] && return
  kubectl -n argocd delete secret "cluster-$vc" --ignore-not-found >/dev/null 2>&1
  kubectl -n argocd delete application "ochocast-$vc" --ignore-not-found --wait=false >/dev/null 2>&1
  helm uninstall $vc -n $ns >/dev/null 2>&1
  # Thrown away: no graceful stop (the backend's takes minutes and would load the next claim).
  kubectl -n $ns delete pods --all --force --grace-period=0 >/dev/null 2>&1
  kubectl delete namespace $ns --wait=false >/dev/null 2>&1
}
trap release EXIT

t0=$(now)
if helm status $vc -n $ns >/dev/null 2>&1; then
  mode=prestarted
else
  mode=cold
  "$here/pool-fill.sh" $n --no-wait || exit 1
fi

# The exported kubeconfig names the in-cluster Service (for Argo CD); this script reaches it through a
# port-forward on a free local port.
until kubectl -n $ns get secret vc-$vc >/dev/null 2>&1; do sleep 0.3; done
port=$(python3 -c 'import socket;s=socket.socket();s.bind(("",0));print(s.getsockname()[1])')
until kubectl -n $ns get pod -l app=vcluster,release=$vc -o jsonpath='{.items[0].status.containerStatuses[0].ready}' 2>/dev/null | grep -q true; do sleep 0.3; done
kubectl -n $ns port-forward svc/$vc $port:443 >/dev/null 2>&1 & pf=$!
kubectl -n $ns get secret vc-$vc -o jsonpath='{.data.config}' | base64 -d \
  | sed "s#server: .*#server: https://localhost:$port#" >"$vk"
until kubectl --kubeconfig "$vk" get --raw /readyz >/dev/null 2>&1; do sleep 0.3; done
t_api=$(el)
v() { kubectl --kubeconfig "$vk" "$@"; }

# The tenant's Secrets and its test S3 (SeaweedFS, as tests/k3d.sh, with the buckets made by a Job).
rand() { openssl rand -hex 24; }
v create namespace ochocast >/dev/null
v -n ochocast create secret generic ochocast-postgresql --from-literal=password="$(rand)" \
  --from-literal=postgresPassword="$(rand)" --from-literal=keycloakPassword="$(rand)" >/dev/null
v -n ochocast create secret generic ochocast-oidc --from-literal=clientSecret="$(rand)" >/dev/null
v -n ochocast create secret generic ochocast-keycloak --from-literal=adminPassword="$(rand)" >/dev/null
v -n ochocast create secret generic recording-shared-secret --from-literal=secret="$(rand)" >/dev/null
v -n ochocast create secret generic sfu-control-token --from-literal=token="$(rand)" >/dev/null
v -n ochocast create secret generic sfu-webhook-secret --from-literal=secret="$(rand)" >/dev/null
v -n ochocast create secret generic ochocast-s3 --from-literal=accessKey=ochocast --from-literal=secretKey="$(rand)" >/dev/null
v -n ochocast apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: { name: s3 }
spec:
  selector: { matchLabels: { app: s3 } }
  template:
    metadata: { labels: { app: s3 } }
    spec:
      containers:
        - name: s3
          image: $s3_image
          command: [sh, -c]
          args:
            - |
              echo "{\"identities\":[{\"name\":\"ochocast\",\"credentials\":[{\"accessKey\":\"ochocast\",\"secretKey\":\"\$S3_SECRET_KEY\"}],\"actions\":[\"Admin\",\"Read\",\"Write\",\"List\",\"Tagging\"]}]}" >/tmp/s3.json
              exec weed server -dir=/data -s3 -s3.port=9000 -s3.config=/tmp/s3.json -master.volumeSizeLimitMB=1024 -volume.max=1000 -master.raftHashicorp -master.raftBootstrap
          env:
            - name: S3_SECRET_KEY
              valueFrom: { secretKeyRef: { name: ochocast-s3, key: secretKey } }
---
apiVersion: v1
kind: Service
metadata: { name: s3 }
# weed shell also uses the master's and filer's gRPC ports (their port + 10000).
spec:
  selector: { app: s3 }
  ports:
    - { name: s3, port: 9000 }
    - { name: master, port: 9333 }
    - { name: master-grpc, port: 19333 }
    - { name: filer, port: 8888 }
    - { name: filer-grpc, port: 18888 }
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: { name: test-s3 }
spec:
  rules:
    - host: s3.$host
      http: { paths: [{ path: /, pathType: Prefix, backend: { service: { name: s3, port: { number: 9000 } } } }] }
---
apiVersion: batch/v1
kind: Job
metadata: { name: s3-buckets }
spec:
  backoffLimit: 20
  template:
    spec:
      restartPolicy: OnFailure
      containers:
        - name: buckets
          image: $s3_image
          command: [sh, -c]
          args:
            - |
              sh_() { echo "\$1" | weed shell -master=s3:9333 -filer=s3:8888 2>/dev/null; }
              until nc -z s3 9000 2>/dev/null; do sleep 0.2; done
              while :; do
                list=\$(sh_ "s3.bucket.list") missing=
                for b in ochocast-media ochocast-miniature ochocast-profile-picture ochocast-branding; do
                  echo "\$list" | grep -qE "(^|[[:space:]])\$b[[:space:]]+size:" || missing="\$missing \$b"
                done
                [ -z "\$missing" ] && break
                for b in \$missing; do sh_ "s3.bucket.create -name \$b" >/dev/null; done
                sleep 0.5
              done
EOF
t_sec=$(el)

# Hand the tenant to Argo CD: its ApplicationSet creates the application for every labelled cluster.
kubectl -n $ns get secret vc-$vc -o json | jq -c '{tlsClientConfig:{
    caData: (.data["certificate-authority"]), certData: (.data["client-certificate"]), keyData: (.data["client-key"])}}' \
  | kubectl -n argocd create secret generic cluster-$vc --from-literal=name=$vc \
      --from-literal=server=https://$vc.$ns.svc:443 --from-file=config=/dev/stdin --dry-run=client -o json \
  | jq ".metadata.labels={\"argocd.argoproj.io/secret-type\":\"cluster\",\"ochocast.io/pool-tenant\":\"true\"} | .metadata.annotations={\"ochocast.io/host\":\"$host\"}" \
  | kubectl apply -f - >/dev/null
t_app= t_sync= t_site= t_iss= t_hpa=
trace=$POOL_DIR/trace-$n.log; : >"$trace"; : >"$trace.seen"
mark() { grep -qxF "$1" "$trace.seen" && return; echo "$1" >>"$trace.seen"; echo "$(el) $1" >>"$trace"; }
trace_step() {
  local hj p
  hj=$(v -n ochocast get hpa -o json 2>/dev/null) || return
  for p in $(echo "$hj" | jq -r '.items[] | .metadata.name as $h
      | "hpa-created:\($h)", ((.status.conditions // [])[] | select(.type=="ScalingActive") | "hpa-ScalingActive=\(.status):\($h):\(.reason)"),
        (select((.status.currentMetrics // [])[0].resource.current.averageUtilization != null) | "hpa-value:\($h)")'); do mark "$p"; done
  for p in $(v -n ochocast get pods -o json 2>/dev/null | jq -r '.items[] | .metadata.name as $p
      | "pod-created:\($p)", (select(any(.status.conditions[]?; .type=="Ready" and .status=="True")) | "pod-ready:\($p)")'); do mark "$p"; done
  for p in $(v get --raw /apis/metrics.k8s.io/v1beta1/namespaces/ochocast/pods 2>/dev/null | jq -r '.items[].metadata.name'); do mark "metrics-tenant:$p"; done
  for p in $(kubectl get --raw /apis/metrics.k8s.io/v1beta1/namespaces/$ns/pods 2>/dev/null | jq -r '.items[].metadata.name'); do mark "metrics-host:$p"; done
  mark "backend-replicas:$(v -n ochocast get deploy -o json 2>/dev/null | jq -r '[.items[] | select(.metadata.name|endswith("backend")) | .spec.replicas] | .[0]')"
}
curl_() { curl -s --max-time 3 --resolve "$host:80:127.0.0.1" "$@"; }
while :; do
  [ -z "$t_app" ] && kubectl -n argocd get application ochocast-$vc >/dev/null 2>&1 && t_app=$(el)
  if [ -n "$t_app" ] && [ -z "$t_sync" ]; then
    st=$(kubectl -n argocd get application ochocast-$vc -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
    [ "$st" = Synced/Healthy ] && t_sync=$(el)
  fi
  [ -z "$t_site" ] && [ "$(curl_ -o /dev/null -w '%{http_code}' http://$host/)" = 200 ] && t_site=$(el)
  [ -z "$t_iss" ] && curl_ http://$host/auth/realms/ochocast/.well-known/openid-configuration \
    | grep -q "\"issuer\":\"http://$host/auth/realms/ochocast\"" && t_iss=$(el)
  if [ -z "$t_hpa" ]; then
    h=$(v -n ochocast get hpa -o json 2>/dev/null | jq '[.items[] | (.status.currentMetrics // [])[0].resource.current.averageUtilization != null] | (length > 0 and all)')
    [ "$h" = true ] && t_hpa=$(el)
  fi
  [ -n "${TRACE:-}" ] && [ -n "$t_app" ] && trace_step
  [ -n "$t_sync" ] && [ -n "$t_site" ] && [ -n "$t_iss" ] && [ -n "$t_hpa" ] && break
  if python3 -c "import sys; sys.exit(0 if $(el) > $TIMEOUT else 1)"; then
    echo "TIMEOUT after $TIMEOUT s: app=$t_app synced=$t_sync site=$t_site issuer=$t_iss hpa=$t_hpa"
    kubectl -n argocd get application ochocast-$vc -o jsonpath='{.status.sync.status}/{.status.health.status} {.status.conditions}{"\n"}' 2>/dev/null
    v -n ochocast get pods,hpa 2>&1 | head -30
    exit 1
  fi
  sleep 0.5
done
ready=$(python3 -c "print(max($t_sync,$t_site,$t_iss,$t_hpa))")
# A Mac that slept during the claim counts the sleep: such a run is reported, not kept.
slept=$(pmset -g log 2>/dev/null | python3 -c "
import sys,datetime
t0=$t0; t1=t0+$ready
for l in sys.stdin:
    if ' Sleep ' in l and 'Entering Sleep' in l:
        t=datetime.datetime.strptime(l[:25],'%Y-%m-%d %H:%M:%S %z').timestamp()
        if t0<=t<=t1: print('yes'); break")
[ -n "$slept" ] && mode="$mode,SLEPT"
echo "claim $n ($mode): vcluster API $t_api s | secrets+S3 $t_sec | app created $t_app | Synced/Healthy $t_sync | site $t_site | issuer $t_iss | HPAs reading $t_hpa | READY $ready s"
v -n ochocast get hpa --no-headers 2>/dev/null | awk '{print "  hpa", $1, $3, $4, $5}'
if [ -n "${TRACE:-}" ]; then
  rel='(. | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) - $t0 | floor'
  echo "  trace (s from the claim's start; application created at $t_app):"
  sort -n "$trace" | sed 's/^/    /'
  echo "  HPA conditions (s):"
  v -n ochocast get hpa -o json | jq -r --argjson t0 "$t0" ".items[] | .metadata.name as \$h | .status.conditions[]
    | \"    \\(.lastTransitionTime | $rel) \\(\$h) \\(.type)=\\(.status) \\(.reason): \\(.message)\""
  echo "  HPA and scaling events (s):"
  v -n ochocast get events -o json | jq -r --argjson t0 "$t0" ".items[]
    | select(.involvedObject.kind==\"HorizontalPodAutoscaler\" or .reason==\"ScalingReplicaSet\")
    | \"    \\((.lastTimestamp // .eventTime // .firstTimestamp) | $rel) \\(.involvedObject.kind)/\\(.involvedObject.name) \\(.reason) x\\(.count // 1): \\(.message)\"" | sort -n
  echo "  host metrics-server: $(kubectl -n kube-system get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}')"
fi
[ -n "$OUT" ] && [ -z "$slept" ] && echo "$n,$mode,$t_api,$t_sec,$t_app,$t_sync,$t_site,$t_iss,$t_hpa,$ready" >>"$OUT"
exit 0

#!/usr/bin/env bash
# Tests the monitoring the template ships, without a cluster:
#  1. the chart's alert rules, with promtool's unit tests (tests/monitoring/rules-test.yaml);
#  2. the platform's kube-prometheus-stack values (infra/scaleway/platform): Prometheus selects every
#     ServiceMonitor, PodMonitor and rule whatever its labels, and the Alertmanager configuration that
#     alerting-values.sh adds is valid;
#  3. delivery: that configuration, in a real Alertmanager, sends an alert to a Slack-format webhook
#     and the Watchdog to the heartbeat URL, both read from the receivers Secret's files.
# Needs helm, Docker and network access (the kube-prometheus-stack chart and the Prometheus images).
set -euo pipefail
cd "$(dirname "$0")/.."
. tests/lib.sh
tmp=$(mktemp -d)
net=ochocast-monitoring-test-$$
cleanup() {
  docker rm -f "$net-am" "$net-hook" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
platform=infra/scaleway/platform
kps_version=$(sed -n 's/^KUBE_PROMETHEUS_STACK_CHART=//p' $platform/install.sh)

echo "== alert rules (promtool)"
helm template t charts/ochocast -f charts/ochocast/examples/values-scaleway.yaml --set postgresql.mode=bundled \
  --set transcoding.enabled=true --set metrics.serviceMonitor.enabled=true --set metrics.prometheusRule.enabled=true \
  >"$tmp/chart.yaml"
# The PrometheusRule's spec is a Prometheus rule file.
awk 'BEGIN{RS="\n---\n"} /\nkind: PrometheusRule\n/' "$tmp/chart.yaml" | sed -n '/^spec:$/,$p' | sed '1d; s/^  //' >"$tmp/rules.yaml"
# The same with transcoding.scaleToZero: the scaler replaces the relays as the queue metrics' source.
helm template t charts/ochocast -f charts/ochocast/examples/values-scaleway.yaml --set postgresql.mode=bundled \
  --set transcoding.enabled=true --set transcoding.scaleToZero.enabled=true --set metrics.serviceMonitor.enabled=true \
  --set metrics.prometheusRule.enabled=true \
  | awk 'BEGIN{RS="\n---\n"} /\nkind: PrometheusRule\n/' | sed -n '/^spec:$/,$p' | sed '1d; s/^  //' >"$tmp/rules-scale-to-zero.yaml"
cp tests/monitoring/rules-test.yaml tests/monitoring/rules-test-scale-to-zero.yaml "$tmp/"

echo "== kube-prometheus-stack $kps_version with the platform values"
ALERT_SLACK_WEBHOOK_URL=set ALERT_HEARTBEAT_URL=set $platform/alerting-values.sh >"$tmp/alerting-values.yaml"
helm template kube-prometheus-stack kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts \
  --version "$kps_version" -n monitoring -f $platform/monitoring-values.yaml -f "$tmp/alerting-values.yaml" >"$tmp/kps.yaml"
prom_image=$(grep -o 'quay.io/prometheus/prometheus:v[0-9.]*' "$tmp/kps.yaml" | head -1)
am_image=$(grep -o 'quay.io/prometheus/alertmanager:v[0-9.]*' "$tmp/kps.yaml" | head -1)
[ -n "$prom_image" ] && [ -n "$am_image" ] || { bad "Prometheus and Alertmanager images not found in the render"; exit 1; }

# mktemp -d is mode 700 and the Prometheus image runs as nobody: on Linux it could not read the files.
chmod -R a+rX "$tmp"
if docker run --rm -v "$tmp:/w" -w /w --entrypoint promtool "$prom_image" check rules rules.yaml >"$tmp/check.log" 2>&1; then
  ok "rules valid ($(grep -c '  - alert: ' "$tmp/rules.yaml") alerts)"
else bad "promtool check rules"; cat "$tmp/check.log"; fi
if docker run --rm -v "$tmp:/w" -w /w --entrypoint promtool "$prom_image" test rules rules-test.yaml >"$tmp/test.log" 2>&1; then
  ok "component down ignores components scaled to zero; missing metrics alert after 15 minutes"
else bad "promtool test rules"; cat "$tmp/test.log"; fi
if docker run --rm -v "$tmp:/w" -w /w --entrypoint promtool "$prom_image" check rules rules-scale-to-zero.yaml >"$tmp/check.log" 2>&1 \
  && docker run --rm -v "$tmp:/w" -w /w --entrypoint promtool "$prom_image" test rules rules-test-scale-to-zero.yaml >"$tmp/test.log" 2>&1; then
  ok "scale-to-zero: queue alerts read the scaler while the workers are at 0; scaler failures alert"
else bad "promtool scale-to-zero rules"; cat "$tmp/check.log" "$tmp/test.log"; fi

prometheus=$(awk 'BEGIN{RS="\n---\n"} /\nkind: Prometheus\n/' "$tmp/kps.yaml")
for s in serviceMonitorSelector podMonitorSelector probeSelector scrapeConfigSelector ruleSelector; do
  sel=$(awk -v s="  $s:" 'index($0, s) == 1 {getline; print; exit}' <<<"$prometheus")
  # An empty selector ("{}") selects every object; NilUsesHelmValues left true renders matchLabels.
  if grep -q "  $s: {}" <<<"$prometheus" || { grep -q "^  $s:\$" <<<"$prometheus" && ! grep -q matchLabels <<<"$sel"; }; then
    ok "Prometheus selects every $s object"
  else bad "Prometheus $s limited to the stack's own labels: the chart's monitors would yield nothing"; fi
done
grep -q 'alertmanager-receivers' <<<"$(awk 'BEGIN{RS="\n---\n"} /\nkind: Alertmanager\n/' "$tmp/kps.yaml")" \
  && ok "Alertmanager mounts the receivers Secret" || bad "receivers Secret not mounted"

# The Alertmanager configuration as the chart stores it (Secret alertmanager-kube-prometheus-stack-alertmanager).
awk 'BEGIN{RS="\n---\n"} /\nkind: Secret\n/ && /\n  name: alertmanager-kube-prometheus-stack-alertmanager\n/' "$tmp/kps.yaml" \
  | sed -n 's/^  alertmanager.yaml: "*\([^"]*\)"*$/\1/p' >"$tmp/am.b64"
base64 -d <"$tmp/am.b64" >"$tmp/alertmanager.yaml" 2>/dev/null || true
grep -q 'receiver: team' "$tmp/alertmanager.yaml" || { bad "Alertmanager configuration not found in the render"; exit 1; }
mkdir -p "$tmp/secrets/alertmanager-receivers"
printf %s "http://$net-hook:8080/slack" >"$tmp/secrets/alertmanager-receivers/slack-webhook-url"
printf %s "http://$net-hook:8080/heartbeat" >"$tmp/secrets/alertmanager-receivers/heartbeat-url"
chmod -R a+rX "$tmp"
if docker run --rm -v "$tmp/alertmanager.yaml:/c.yaml:ro" -v "$tmp/secrets:/etc/alertmanager/secrets:ro" \
     --entrypoint amtool "$am_image" check-config /c.yaml >"$tmp/amtool.log" 2>&1; then
  ok "Alertmanager configuration valid"
else bad "amtool check-config"; cat "$tmp/amtool.log"; fi

echo "== delivery through a real Alertmanager"
docker network create "$net" >/dev/null
cat >"$tmp/hook.py" <<'EOF'
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        print(self.path, body.replace("\n", "\\n"), flush=True)
        self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
    def log_message(self, *a): pass
http.server.HTTPServer(("", 8080), H).serve_forever()
EOF
docker run -d -q --name "$net-hook" --network "$net" -v "$tmp/hook.py:/hook.py:ro" python:3.13-alpine \
  python -u /hook.py >/dev/null
docker run -d -q --name "$net-am" --network "$net" -v "$tmp/alertmanager.yaml:/c.yaml:ro" \
  -v "$tmp/secrets:/etc/alertmanager/secrets:ro" "$am_image" --config.file=/c.yaml >/dev/null
for _ in $(seq 30); do docker exec "$net-am" amtool --alertmanager.url=http://localhost:9093 config show >/dev/null 2>&1 && break; sleep 1; done
docker exec "$net-am" amtool --alertmanager.url=http://localhost:9093 alert add Watchdog severity=none >/dev/null
docker exec "$net-am" amtool --alertmanager.url=http://localhost:9093 alert add OchocastBackupLate \
  severity=critical namespace=production --annotation=summary='No successful Ochocast database backup for more than 26 hours' >/dev/null
# The team route waits group_wait (30 s) before its first notification.
for _ in $(seq 60); do
  hook=$(docker logs "$net-hook" 2>&1)
  grep -q '^/slack ' <<<"$hook" && grep -q '^/heartbeat ' <<<"$hook" && break
  sleep 1
done
hook=$(docker logs "$net-hook" 2>&1)
slack=$(grep '^/slack ' <<<"$hook" || true)
heartbeat=$(grep '^/heartbeat ' <<<"$hook" || true)
grep -q 'FIRING:1\] OchocastBackupLate (production)' <<<"$slack" \
  && grep -q 'critical\* No successful Ochocast database backup' <<<"$slack" \
  && ok "alert delivered to the Slack webhook read from the Secret" || { bad "no Slack notification"; echo "$hook" | head -5; }
grep -q '"alertname":"Watchdog"' <<<"$heartbeat" \
  && ok "Watchdog delivered to the heartbeat URL" || { bad "no heartbeat"; echo "$hook" | head -5; }
grep -q Watchdog <<<"$slack" && bad "Watchdog sent to people" || ok "Watchdog not sent to people"

echo
[ "$fails" -eq 0 ] && echo "all monitoring tests passed" || { echo "$fails monitoring test(s) failed"; exit 1; }

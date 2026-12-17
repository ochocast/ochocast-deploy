#!/usr/bin/env bash
# Prints the kube-prometheus-stack values that route alerts to people (install.sh adds them with
# MONITORING=1). It reads only whether each variable is set: the URLs themselves stay in the Secret
# alertmanager-receivers, which install.sh creates and Alertmanager reads at send time (*_file).
#   ALERT_SLACK_WEBHOOK_URL  required: incoming webhook in the Slack format (Slack, Mattermost,
#                            Rocket.Chat, Discord's .../slack URL). Every alert, then its resolution.
#   ALERT_HEARTBEAT_URL      optional, recommended: dead man's switch (Healthchecks.io, Cronitor...).
#                            Alertmanager calls it every 5 minutes with the always-firing Watchdog
#                            alert; set the check to expect a ping every 5 minutes with 10 minutes of
#                            grace, and to warn you on its own when the pings stop.
set -euo pipefail
: "${ALERT_SLACK_WEBHOOK_URL:?set ALERT_SLACK_WEBHOOK_URL}"
dir=/etc/alertmanager/secrets/alertmanager-receivers
heartbeat=null
[ -n "${ALERT_HEARTBEAT_URL:-}" ] && heartbeat=heartbeat

cat <<EOF
alertmanager:
  alertmanagerSpec:
    secrets: [alertmanager-receivers]
  config:
    route:
      receiver: team
      group_by: [namespace, alertname]
      group_wait: 30s
      group_interval: 5m
      repeat_interval: 12h
      routes:
        - receiver: "$heartbeat"
          matchers: ['alertname = "Watchdog"']
          group_wait: 0s
          group_interval: 1m
          repeat_interval: 5m
        # Never meant for people: it only silences info alerts.
        - receiver: "null"
          matchers: ['alertname = "InfoInhibitor"']
    receivers:
      - name: "null"
      - name: team
        slack_configs:
          - api_url_file: $dir/slack-webhook-url
            send_resolved: true
            title: '[{{ .Status | toUpper }}{{ if eq .Status "firing" }}:{{ .Alerts.Firing | len }}{{ end }}] {{ .CommonLabels.alertname }} ({{ .CommonLabels.namespace }})'
            text: '{{ range .Alerts }}*{{ .Labels.severity }}* {{ .Annotations.summary }}{{ "\n" }}{{ .Annotations.description }}{{ "\n" }}{{ end }}'
EOF
if [ "$heartbeat" = heartbeat ]; then
  cat <<EOF
      - name: heartbeat
        webhook_configs:
          - url_file: $dir/heartbeat-url
            send_resolved: false
EOF
fi

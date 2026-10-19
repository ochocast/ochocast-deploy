{{- define "ochocast.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "ochocast.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/* usage: include "ochocast.selectorLabels" (dict "root" . "component" "backend") */}}
{{- define "ochocast.selectorLabels" -}}
app.kubernetes.io/name: {{ .root.Chart.Name }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end -}}

{{/* Shared image tag: image.tag, or the application commit the chart is tested with. */}}
{{- define "ochocast.tag" -}}
{{- default .Chart.AppVersion .Values.image.tag -}}
{{- end -}}

{{/* usage: include "ochocast.image" (dict "root" . "image" .Values.frontend.image) */}}
{{- define "ochocast.image" -}}
{{- printf "%s/%s:%s" (trimSuffix "/" .root.Values.image.registry) .image.repository (default (include "ochocast.tag" .root) .image.tag) -}}
{{- end -}}

{{- define "ochocast.scheme" -}}
{{- if .Values.ingress.tls.enabled }}https{{ else }}http{{ end -}}
{{- end -}}

{{- define "ochocast.publicPort" -}}
{{- if .Values.ingress.publicPort }}{{ .Values.ingress.publicPort }}{{ else if .Values.ingress.tls.enabled }}443{{ else }}80{{ end -}}
{{- end -}}

{{/* "scheme://<hostname>[:port]": the port only when it is not the scheme's standard one. */}}
{{- define "ochocast.urlFor" -}}
{{- $port := include "ochocast.publicPort" .root -}}
{{- if has $port (list "80" "443") -}}
{{- printf "%s://%s" (include "ochocast.scheme" .root) .host -}}
{{- else -}}
{{- printf "%s://%s:%s" (include "ochocast.scheme" .root) .host $port -}}
{{- end -}}
{{- end -}}

{{- define "ochocast.publicUrl" -}}
{{- include "ochocast.urlFor" (dict "root" . "host" .Values.host) -}}
{{- end -}}

{{/* Hostname of the control plane ingress, for the modes that run the control plane in the release. */}}
{{- define "ochocast.sfuHost" -}}
{{- if eq .Values.sfu.mode "scaleway" }}{{ .Values.sfu.scaleway.host }}{{ else if eq .Values.sfu.mode "kubernetes" }}{{ .Values.sfu.kubernetes.host }}{{ end -}}
{{- end -}}

{{- define "ochocast.sfuUrl" -}}
{{- if eq .Values.sfu.mode "external" -}}
{{- .Values.sfu.external.url -}}
{{- else if has .Values.sfu.mode (list "scaleway" "kubernetes") -}}
{{- include "ochocast.urlFor" (dict "root" . "host" (include "ochocast.sfuHost" .)) -}}
{{- end -}}
{{- end -}}

{{/* Private CA trusted by Node.js (backend) and Go (recorder) on top of the public ones. */}}
{{- define "ochocast.trustedCA.env" -}}
{{- if .Values.trustedCA.configMap }}
- name: NODE_EXTRA_CA_CERTS
  value: /etc/ochocast-ca/ca.crt
# Go reads every file of these directories; the first one is the image's own bundle.
- name: SSL_CERT_DIR
  value: /etc/ssl/certs:/etc/ochocast-ca
{{- end }}
{{- end -}}

{{- define "ochocast.trustedCA.mount" -}}
{{- if .Values.trustedCA.configMap }}
- name: trusted-ca
  mountPath: /etc/ochocast-ca
  readOnly: true
{{- end }}
{{- end -}}

{{- define "ochocast.trustedCA.volume" -}}
{{- if .Values.trustedCA.configMap }}
- name: trusted-ca
  configMap:
    name: {{ .Values.trustedCA.configMap }}
    items:
      - { key: {{ .Values.trustedCA.key }}, path: ca.crt }
{{- end }}
{{- end -}}

{{/* Keycloak base URL and realm: the bundled one is served on <host>/auth with the ochocast realm. */}}
{{- define "ochocast.oidcServerUrl" -}}
{{- if eq .Values.oidc.mode "bundled" -}}
{{- printf "%s/auth" (include "ochocast.publicUrl" .) -}}
{{- else -}}
{{- trimSuffix "/" .Values.oidc.serverUrl -}}
{{- end -}}
{{- end -}}

{{- define "ochocast.oidcRealm" -}}
{{- if eq .Values.oidc.mode "bundled" }}ochocast{{ else }}{{ .Values.oidc.realm }}{{ end -}}
{{- end -}}

{{- define "ochocast.oidcIssuer" -}}
{{- printf "%s/realms/%s" (include "ochocast.oidcServerUrl" .) (include "ochocast.oidcRealm" .) -}}
{{- end -}}

{{/* Secret with the backend client secret ("clientSecret"); generated in bundled mode when not given. */}}
{{- define "ochocast.oidc.secretName" -}}
{{- default (printf "%s-oidc" (include "ochocast.fullname" .)) .Values.oidc.existingSecret -}}
{{- end -}}

{{/* Secret with the bundled Keycloak's "adminPassword" and the recorder account's "recorderPassword". */}}
{{- define "ochocast.keycloak.secretName" -}}
{{- default (printf "%s-keycloak" (include "ochocast.fullname" .)) .Values.oidc.bundled.existingSecret -}}
{{- end -}}

{{/* A Secret of random values, generated on first install and kept across upgrades and uninstall.
     usage: include "ochocast.generatedSecret" (dict "root" . "name" "x" "component" "keycloak" "keys" (list "a" "b"))
     Under "helm template" (Argo CD) the values change on every render: set the existingSecret instead. */}}
{{- define "ochocast.generatedSecret" -}}
{{- $existing := lookup "v1" "Secret" .root.Release.Namespace .name -}}
apiVersion: v1
kind: Secret
metadata:
  name: {{ .name }}
  labels:
    {{- include "ochocast.labels" .root | nindent 4 }}
    app.kubernetes.io/component: {{ .component }}
  annotations:
    helm.sh/resource-policy: keep
type: Opaque
data:
  {{- range .keys }}
  {{- if and $existing (index ($existing.data | default dict) .) }}
  {{ . }}: {{ index $existing.data . }}
  {{- else }}
  {{ . }}: {{ randAlphaNum 32 | b64enc }}
  {{- end }}
  {{- end }}
{{- end -}}

{{- define "ochocast.pg.host" -}}
{{- if eq .Values.postgresql.mode "bundled" -}}
{{- printf "%s-postgresql" (include "ochocast.fullname" .) -}}
{{- else -}}
{{- .Values.postgresql.external.host -}}
{{- end -}}
{{- end -}}

{{- define "ochocast.pg.port" -}}
{{- if eq .Values.postgresql.mode "bundled" }}5432{{ else }}{{ .Values.postgresql.external.port }}{{ end -}}
{{- end -}}

{{- define "ochocast.pg.database" -}}
{{- if eq .Values.postgresql.mode "bundled" }}{{ .Values.postgresql.bundled.database }}{{ else }}{{ .Values.postgresql.external.database }}{{ end -}}
{{- end -}}

{{- define "ochocast.pg.username" -}}
{{- if eq .Values.postgresql.mode "bundled" }}{{ .Values.postgresql.bundled.username }}{{ else }}{{ .Values.postgresql.external.username }}{{ end -}}
{{- end -}}

{{- define "ochocast.pg.secretName" -}}
{{- if eq .Values.postgresql.mode "bundled" -}}
{{- default (printf "%s-postgresql" (include "ochocast.fullname" .)) .Values.postgresql.bundled.existingSecret -}}
{{- else -}}
{{- .Values.postgresql.external.existingSecret -}}
{{- end -}}
{{- end -}}

{{- define "ochocast.pg.secretKey" -}}
{{- if eq .Values.postgresql.mode "bundled" }}password{{ else }}{{ .Values.postgresql.external.passwordKey }}{{ end -}}
{{- end -}}

{{- define "ochocast.pg.env" -}}
- name: PG_HOST
  value: {{ include "ochocast.pg.host" . | quote }}
- name: PG_PORT
  value: {{ include "ochocast.pg.port" . | quote }}
- name: PG_DATABASE
  value: {{ include "ochocast.pg.database" . | quote }}
- name: PG_USERNAME
  value: {{ include "ochocast.pg.username" . | quote }}
- name: PG_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ include "ochocast.pg.secretName" . }}
      key: {{ include "ochocast.pg.secretKey" . }}
{{- end -}}


{{/* S3 settings of the backend. */}}
{{- define "ochocast.stock.env" -}}
- name: STOCK_SERVER_URL
  value: {{ .Values.objectStorage.endpoint | quote }}
- name: STOCK_REGION
  value: {{ .Values.objectStorage.region | quote }}
- name: STOCK_CLIENT_ID
  valueFrom:
    secretKeyRef:
      name: {{ .Values.objectStorage.existingSecret }}
      key: accessKey
- name: STOCK_SECRET
  valueFrom:
    secretKeyRef:
      name: {{ .Values.objectStorage.existingSecret }}
      key: secretKey
- name: STOCK_MEDIA_BUCKET
  value: {{ .Values.objectStorage.buckets.media | quote }}
- name: STOCK_MINIATURE_BUCKET
  value: {{ .Values.objectStorage.buckets.miniature | quote }}
{{- end -}}

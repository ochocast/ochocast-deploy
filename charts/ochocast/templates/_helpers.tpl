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

{{/* usage: include "ochocast.image" (dict "root" . "image" .Values.frontend.image)
     <registry>/<name>@<digest> when image.digests pins that image, <registry>/<name>:<tag> otherwise. */}}
{{- define "ochocast.image" -}}
{{- $registry := trimSuffix "/" .root.Values.image.registry -}}
{{- $digest := index (default dict .root.Values.image.digests) .image.repository -}}
{{- if $digest -}}
{{- printf "%s/%s@%s" $registry .image.repository $digest -}}
{{- else -}}
{{- printf "%s/%s:%s" $registry .image.repository (default (include "ochocast.tag" .root) .image.tag) -}}
{{- end -}}
{{- end -}}

{{/* "true" when browsers reach the site over HTTPS: TLS ended by the ingress (ingress.tls.enabled)
     or before it, by a load balancer, CDN or tunnel (ingress.tls.terminatedUpstream). */}}
{{- define "ochocast.publicTLS" -}}
{{- if or .Values.ingress.tls.enabled .Values.ingress.tls.terminatedUpstream }}true{{ end -}}
{{- end -}}

{{- define "ochocast.scheme" -}}
{{- if include "ochocast.publicTLS" . }}https{{ else }}http{{ end -}}
{{- end -}}

{{- define "ochocast.publicPort" -}}
{{- if .Values.ingress.publicPort }}{{ .Values.ingress.publicPort }}{{ else if include "ochocast.publicTLS" . }}443{{ else }}80{{ end -}}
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

{{/* Secret with the bundled Keycloak's "adminPassword". */}}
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

{{/* The bundled server's superuser and the Secret key of its password. */}}
{{- define "ochocast.pg.superuserKey" -}}
{{- if eq .Values.postgresql.bundled.superuser .Values.postgresql.bundled.username }}password{{ else }}postgresPassword{{ end -}}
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

{{/* One ServiceAccount for the release; no pod mounts its token (none calls the Kubernetes API). */}}
{{- define "ochocast.serviceAccountName" -}}
{{- include "ochocast.fullname" . -}}
{{- end -}}

{{/* Pod-level hardening: RuntimeDefault seccomp, an optional fsGroup, plus podSecurityContext.
     usage: include "ochocast.podSecurity" (dict "root" . "fsGroup" 65534) */}}
{{- define "ochocast.podSecurity" -}}
{{- $ctx := dict -}}
{{- if .root.Values.securityContext.enabled -}}
{{- $_ := set $ctx "seccompProfile" (dict "type" "RuntimeDefault") -}}
{{- with .fsGroup }}{{ $_ := set $ctx "fsGroup" . }}{{ $_ := set $ctx "fsGroupChangePolicy" "OnRootMismatch" }}{{ end -}}
{{- end -}}
{{- $ctx = mergeOverwrite $ctx (deepCopy .root.Values.podSecurityContext) -}}
{{- with $ctx }}
securityContext:
  {{- toYaml . | nindent 2 }}
{{- end }}
serviceAccountName: {{ include "ochocast.serviceAccountName" .root }}
automountServiceAccountToken: false
{{- end -}}

{{/* Container hardening. usage: include "ochocast.containerSecurity" (dict "root" . "user" 1000 "readOnly" true)
     "user" 0 keeps the image's root user with only the capabilities in "add" (the frontend's nginx). */}}
{{- define "ochocast.containerSecurity" -}}
{{- if .root.Values.securityContext.enabled }}
securityContext:
  allowPrivilegeEscalation: false
  capabilities:
    drop: [ALL]
    {{- with .add }}
    add: {{ toJson . }}
    {{- end }}
  {{- if .user }}
  runAsNonRoot: true
  runAsUser: {{ .user }}
  runAsGroup: {{ .user }}
  {{- end }}
  readOnlyRootFilesystem: {{ .readOnly | default false }}
{{- end }}
{{- end -}}

{{/* Soft spread of a component's replicas over nodes. usage: include "ochocast.spread" (dict "root" . "component" "backend") */}}
{{- define "ochocast.spread" -}}
{{- if .root.Values.topologySpread }}
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels:
        {{- include "ochocast.selectorLabels" . | nindent 8 }}
{{- end }}
{{- end -}}

{{/* Scheduling settings shared by every pod. */}}
{{- define "ochocast.scheduling" -}}
{{- with .Values.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.affinity }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end -}}

{{/* Secret with the SFU control token ("token"). */}}
{{- define "ochocast.sfuControl.secretName" -}}
{{- default (printf "%s-sfu-control" (include "ochocast.fullname" .)) .Values.sfu.controlToken.existingSecret -}}
{{- end -}}

{{- define "ochocast.sfuControl.env" -}}
{{- if ne .Values.sfu.mode "none" }}
- name: SFU_CONTROL_TOKEN
  valueFrom:
    secretKeyRef:
      name: {{ include "ochocast.sfuControl.secretName" . }}
      key: token
{{- end }}
{{- end -}}

{{/* TURN relay of the SFU workers (sfu.turn): pods with sfu.mode=kubernetes, the control plane
     (copied to worker VMs) with sfu.mode=scaleway. */}}
{{- define "ochocast.sfuTurn.secretName" -}}
{{- default (printf "%s-turn" (include "ochocast.fullname" .)) .Values.sfu.turn.existingSecret -}}
{{- end -}}

{{/* TURN URLs, comma-separated: sfu.turn.urls, or the bundled coturn's. */}}
{{- define "ochocast.sfuTurn.urls" -}}
{{- $t := .Values.sfu.turn -}}
{{- if $t.urls -}}
{{- join "," $t.urls -}}
{{- else if $t.bundled.enabled -}}
{{- printf "turn:%s:%d?transport=udp,turn:%s:%d?transport=tcp" $t.bundled.host (int $t.bundled.port) $t.bundled.host (int $t.bundled.port) -}}
{{- end -}}
{{- end -}}

{{- define "ochocast.sfuTurn.env" -}}
{{- with include "ochocast.sfuTurn.urls" . }}
- name: TURN_SERVER
  value: {{ . | quote }}
- name: TURN_USERNAME
  valueFrom:
    secretKeyRef:
      name: {{ include "ochocast.sfuTurn.secretName" $ }}
      key: {{ $.Values.sfu.turn.usernameKey }}
- name: TURN_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ include "ochocast.sfuTurn.secretName" $ }}
      key: {{ $.Values.sfu.turn.passwordKey }}
{{- end }}
{{- end -}}

{{/* Control plane URL for the backend: inside the cluster when the release runs it. */}}
{{- define "ochocast.sfuInternalUrl" -}}
{{- if has .Values.sfu.mode (list "scaleway" "kubernetes") -}}
{{- printf "http://%s-sfu-controlplane:8090" (include "ochocast.fullname" .) -}}
{{- else -}}
{{- include "ochocast.sfuUrl" . -}}
{{- end -}}
{{- end -}}

{{/* Lives can be recorded: by a recorder of this chart or one you run elsewhere (backend.recordingUrl). */}}
{{- define "ochocast.recording.enabled" -}}
{{- if and (ne .Values.sfu.mode "none") (or .Values.recorder.enabled .Values.backend.recordingUrl) }}true{{ end -}}
{{- end -}}

{{/* One shared recorder pod in the release. With sfu.mode=scaleway each worker VM runs its own instead. */}}
{{- define "ochocast.recorder.inRelease" -}}
{{- if and .Values.recorder.enabled (ne .Values.sfu.mode "scaleway") }}true{{ end -}}
{{- end -}}

{{/* Secret with RECORDING_SHARED_SECRET ("secret"): the backend signs its calls to the recorder with
     it, and the recorder presents it when it uploads a segment. */}}
{{- define "ochocast.recording.secretName" -}}
{{- default (printf "%s-recording" (include "ochocast.fullname" .)) .Values.recorder.sharedSecret.existingSecret -}}
{{- end -}}

{{- define "ochocast.recording.env" -}}
- name: RECORDING_SHARED_SECRET
  valueFrom:
    secretKeyRef:
      name: {{ include "ochocast.recording.secretName" . }}
      key: secret
{{- end -}}

{{/* Secret with SFU_WEBHOOK_SECRET ("secret"): SFU workers present it when they tell the backend a
     live started or stopped. */}}
{{- define "ochocast.sfuWebhook.secretName" -}}
{{- default (printf "%s-sfu-webhook" (include "ochocast.fullname" .)) .Values.sfu.webhookSecret.existingSecret -}}
{{- end -}}

{{- define "ochocast.sfuWebhook.env" -}}
- name: SFU_WEBHOOK_SECRET
  valueFrom:
    secretKeyRef:
      name: {{ include "ochocast.sfuWebhook.secretName" . }}
      key: secret
{{- end -}}

{{/* The backend URL SFU workers call. Worker VMs are outside the cluster, and worker pods use the
     node's network, which network policies see as node traffic and do not let reach the backend's
     pods: both come in through the ingress, on the public URL. */}}
{{- define "ochocast.workerBackendUrl" -}}
{{- if and (eq .Values.sfu.mode "kubernetes") .Values.sfu.kubernetes.backendUrl -}}
{{- trimSuffix "/" .Values.sfu.kubernetes.backendUrl -}}
{{- else -}}
{{- include "ochocast.publicUrl" . -}}
{{- end -}}
{{- end -}}

{{/* Keycloak's database: its own on the bundled server, the one given in oidc.bundled.database, or
     (external PostgreSQL without one) the application database's "keycloak" schema. */}}
{{- define "ochocast.kc.dedicatedDb" -}}
{{- if or (and (eq .Values.postgresql.mode "bundled") .Values.oidc.bundled.database.dedicated) .Values.oidc.bundled.database.host }}true{{ end -}}
{{- end -}}

{{- define "ochocast.kc.dbHost" -}}
{{- default (include "ochocast.pg.host" .) .Values.oidc.bundled.database.host -}}
{{- end -}}

{{- define "ochocast.kc.dbPort" -}}
{{- if .Values.oidc.bundled.database.host }}{{ .Values.oidc.bundled.database.port }}{{ else }}{{ include "ochocast.pg.port" . }}{{ end -}}
{{- end -}}

{{- define "ochocast.kc.dbName" -}}
{{- if include "ochocast.kc.dedicatedDb" . }}{{ .Values.oidc.bundled.database.name }}{{ else }}{{ include "ochocast.pg.database" . }}{{ end -}}
{{- end -}}

{{- define "ochocast.kc.dbUser" -}}
{{- if include "ochocast.kc.dedicatedDb" . }}{{ .Values.oidc.bundled.database.username }}{{ else }}{{ include "ochocast.pg.username" . }}{{ end -}}
{{- end -}}

{{- define "ochocast.kc.dbSecretName" -}}
{{- if .Values.oidc.bundled.database.host -}}
{{- .Values.oidc.bundled.database.existingSecret -}}
{{- else -}}
{{- include "ochocast.pg.secretName" . -}}
{{- end -}}
{{- end -}}

{{- define "ochocast.kc.dbSecretKey" -}}
{{- if .Values.oidc.bundled.database.host -}}
{{- .Values.oidc.bundled.database.passwordKey -}}
{{- else if include "ochocast.kc.dedicatedDb" . -}}
keycloakPassword
{{- else -}}
{{- include "ochocast.pg.secretKey" . -}}
{{- end -}}
{{- end -}}

{{/* Redis URL for the backend's chat adapter. */}}
{{- define "ochocast.redis.env" -}}
{{- if eq .Values.redis.mode "bundled" }}
- name: REDIS_URL
  value: {{ printf "redis://%s-redis:6379" (include "ochocast.fullname" .) | quote }}
{{- else if eq .Values.redis.mode "external" }}
- name: REDIS_URL
  valueFrom:
    secretKeyRef:
      name: {{ .Values.redis.external.existingSecret }}
      key: url
{{- end }}
{{- end -}}

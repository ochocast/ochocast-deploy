{{/* Image pull policy: Always for the moving "contract-<N>" tag (a node would keep an old image
     under the same name), IfNotPresent otherwise, unless image.pullPolicy says. */}}
{{- define "ochocast.pullPolicy" -}}
{{- if .Values.image.pullPolicy -}}
{{- .Values.image.pullPolicy -}}
{{- else if hasPrefix "contract-" (include "ochocast.tag" .) -}}
Always
{{- else -}}
IfNotPresent
{{- end -}}
{{- end -}}

{{/* ---------- Transcoding ---------- */}}

{{- define "ochocast.transcoding.secretName" -}}
{{- default (printf "%s-transcoding" (include "ochocast.fullname" .)) .Values.transcoding.existingSecret -}}
{{- end -}}

{{- define "ochocast.queue.bundled" -}}
{{- if and .Values.transcoding.enabled (eq .Values.transcoding.queue.mode "bundled") }}true{{ end -}}
{{- end -}}

{{- define "ochocast.merge.enabled" -}}
{{- if and .Values.transcoding.enabled .Values.transcoding.merge.enabled }}true{{ end -}}
{{- end -}}

{{- define "ochocast.render.enabled" -}}
{{- if and .Values.transcoding.enabled .Values.transcoding.render.enabled }}true{{ end -}}
{{- end -}}

{{/* The queues the release uses, by name: transcode, then merge and render when enabled. */}}
{{- define "ochocast.queue.names" -}}
{{- $names := list "transcode" -}}
{{- if include "ochocast.merge.enabled" . }}{{ $names = append $names "merge" }}{{ end -}}
{{- if include "ochocast.render.enabled" . }}{{ $names = append $names "render" }}{{ end -}}
{{- join "," $names -}}
{{- end -}}

{{/* The bundled queue's HTTPS endpoint (ghostunnel in front of ElasticMQ). */}}
{{- define "ochocast.queue.endpoint" -}}
{{- if include "ochocast.queue.bundled" . -}}
{{- printf "https://%s-queue:8443" (include "ochocast.fullname" .) -}}
{{- else -}}
{{- trimSuffix "/" .Values.transcoding.queue.external.endpoint -}}
{{- end -}}
{{- end -}}

{{- define "ochocast.queue.region" -}}
{{- if include "ochocast.queue.bundled" . }}elasticmq{{ else }}{{ .Values.transcoding.queue.external.region }}{{ end -}}
{{- end -}}

{{/* usage: include "ochocast.queue.url" (dict "root" . "queue" "transcode") */}}
{{- define "ochocast.queue.url" -}}
{{- if include "ochocast.queue.bundled" .root -}}
{{- printf "%s/000000000000/%s" (include "ochocast.queue.endpoint" .root) .queue -}}
{{- else if eq .queue "merge" -}}
{{- .root.Values.transcoding.queue.external.mergeQueueUrl -}}
{{- else if eq .queue "render" -}}
{{- .root.Values.transcoding.queue.external.renderQueueUrl -}}
{{- else -}}
{{- .root.Values.transcoding.queue.external.transcodeQueueUrl -}}
{{- end -}}
{{- end -}}

{{/* Dead-letter queue of a queue, for the relays' metrics: "<queue>-dead" in the bundled queue,
     the URL given for an external one (empty: not watched).
     usage: include "ochocast.queue.deadLetterUrl" (dict "root" . "queue" "transcode") */}}
{{- define "ochocast.queue.deadLetterUrl" -}}
{{- if include "ochocast.queue.bundled" .root -}}
{{- printf "%s-dead" (include "ochocast.queue.url" .) -}}
{{- else if eq .queue "merge" -}}
{{- .root.Values.transcoding.queue.external.mergeDeadLetterQueueUrl -}}
{{- else if eq .queue "render" -}}
{{- .root.Values.transcoding.queue.external.renderDeadLetterQueueUrl -}}
{{- else -}}
{{- .root.Values.transcoding.queue.external.transcodeDeadLetterQueueUrl -}}
{{- end -}}
{{- end -}}

{{/* Secret and keys holding the queue's access key pair. */}}
{{- define "ochocast.queue.secretName" -}}
{{- if include "ochocast.queue.bundled" . -}}
{{- include "ochocast.transcoding.secretName" . -}}
{{- else -}}
{{- .Values.transcoding.queue.external.existingSecret -}}
{{- end -}}
{{- end -}}

{{/* Deliveries of one message before the queue moves it to its dead-letter queue. */}}
{{- define "ochocast.queue.maxReceiveCount" -}}
{{- if eq .Values.transcoding.queue.mode "external" -}}
{{- int .Values.transcoding.queue.external.maxReceiveCount -}}
{{- else -}}
{{- int .Values.transcoding.queue.bundled.maxReceiveCount -}}
{{- end -}}
{{- end -}}

{{/* TRANSCODING_REDISPATCH_AFTER_SECONDS: past the longest the queue keeps trying one message
     (maxReceiveCount deliveries, each hidden for the visibility timeout), plus one more timeout. */}}
{{- define "ochocast.jobs.redispatchAfter" -}}
{{- $j := .Values.transcoding.jobs -}}
{{- if $j.redispatchAfterSeconds -}}
{{- int $j.redispatchAfterSeconds -}}
{{- else -}}
{{- mul (add1 (int (include "ochocast.queue.maxReceiveCount" .))) (int .Values.transcoding.queue.visibilityTimeoutSeconds) -}}
{{- end -}}
{{- end -}}

{{/* The relays' key pair: their own (receive only) when given, else the backend's. */}}
{{- define "ochocast.queue.relaySecretName" -}}
{{- if and (not (include "ochocast.queue.bundled" .)) .Values.transcoding.queue.external.relayExistingSecret -}}
{{- .Values.transcoding.queue.external.relayExistingSecret -}}
{{- else -}}
{{- include "ochocast.queue.secretName" . -}}
{{- end -}}
{{- end -}}

{{- define "ochocast.transcoding.backendUrl" -}}
{{- if .Values.transcoding.backendUrl -}}
{{- trimSuffix "/" .Values.transcoding.backendUrl -}}
{{- else -}}
{{- printf "%s/api" (include "ochocast.publicUrl" .) -}}
{{- end -}}
{{- end -}}

{{/* Settings shared by the backend and the workers: the two job secrets. */}}
{{- define "ochocast.transcoding.secretsEnv" -}}
- name: TRANSCODING_DISPATCH_SECRET
  valueFrom:
    secretKeyRef:
      name: {{ include "ochocast.transcoding.secretName" . }}
      key: dispatchSecret
- name: TRANSCODING_CALLBACK_SECRET
  valueFrom:
    secretKeyRef:
      name: {{ include "ochocast.transcoding.secretName" . }}
      key: callbackSecret
{{- end -}}

{{/* Backend settings. The application names its SQS client "scaleway"; it speaks the plain SQS query
     API and works with any queue that does (the bundled ElasticMQ, AWS SQS, Scaleway Queues). */}}
{{- define "ochocast.transcoding.backendEnv" -}}
{{- if .Values.transcoding.enabled }}
- name: TRANSCODING_QUEUE_PROVIDER
  value: scaleway
- name: TRANSCODING_QUEUE_ENDPOINT
  value: {{ include "ochocast.queue.endpoint" . | quote }}
- name: TRANSCODING_QUEUE_REGION
  value: {{ include "ochocast.queue.region" . | quote }}
- name: TRANSCODING_QUEUE_URL
  value: {{ include "ochocast.queue.url" (dict "root" . "queue" "transcode") | quote }}
- name: TRANSCODING_QUEUE_ACCESS_KEY
  valueFrom:
    secretKeyRef:
      name: {{ include "ochocast.queue.secretName" . }}
      key: accessKey
- name: TRANSCODING_QUEUE_SECRET_KEY
  valueFrom:
    secretKeyRef:
      name: {{ include "ochocast.queue.secretName" . }}
      key: secretKey
{{ include "ochocast.transcoding.secretsEnv" . }}
# Paced on the queue (_checkConfig.tpl): a message the queue still holds is never sent twice.
- name: TRANSCODING_LEASE_SECONDS
  value: {{ .Values.transcoding.jobs.leaseSeconds | int | quote }}
- name: TRANSCODING_MAX_ATTEMPTS
  value: {{ .Values.transcoding.jobs.maxAttempts | int | quote }}
- name: TRANSCODING_REDISPATCH_AFTER_SECONDS
  value: {{ include "ochocast.jobs.redispatchAfter" . | quote }}
{{- if include "ochocast.merge.enabled" . }}
- name: RECORDING_MERGE_QUEUE_URL
  value: {{ include "ochocast.queue.url" (dict "root" . "queue" "merge") | quote }}
- name: RECORDING_MERGE_LEASE_SECONDS
  value: {{ .Values.transcoding.jobs.leaseSeconds | int | quote }}
- name: RECORDING_MERGE_MAX_ATTEMPTS
  value: {{ .Values.transcoding.jobs.mergeMaxAttempts | default (include "ochocast.queue.maxReceiveCount" .) | int | quote }}
{{- end }}
{{- if include "ochocast.render.enabled" . }}
# Montages: their own queue; same lease as the other jobs. A render or analysis nothing has run for
# longer than the queue may still deliver it fails (a render is never sent twice).
- name: VIDEO_EDIT_RENDER_QUEUE_URL
  value: {{ include "ochocast.queue.url" (dict "root" . "queue" "render") | quote }}
- name: VIDEO_EDIT_RENDER_LEASE_SECONDS
  value: {{ .Values.transcoding.jobs.leaseSeconds | int | quote }}
- name: VIDEO_EDIT_RENDER_MAX_ATTEMPTS
  value: {{ .Values.transcoding.jobs.renderMaxAttempts | int | quote }}
- name: VIDEO_EDIT_RENDER_STALE_SECONDS
  value: {{ include "ochocast.jobs.redispatchAfter" . | quote }}
- name: VIDEO_EDIT_ANALYSIS_ENABLED
  value: {{ .Values.transcoding.render.silenceAnalysis | quote }}
{{- end }}
{{- else }}
- name: TRANSCODING_QUEUE_PROVIDER
  value: disabled
{{- end }}
{{- end -}}

{{/* ---------- Transcription ---------- */}}

{{- define "ochocast.transcription.secretName" -}}
{{- default (printf "%s-transcription" (include "ochocast.fullname" .)) .Values.transcription.existingSecret -}}
{{- end -}}

{{- define "ochocast.transcription.controlUrl" -}}
{{- printf "https://%s-transcript-control:8443" (include "ochocast.fullname" .) -}}
{{- end -}}

{{/* WORKER_STOP_URL and its token: the backend and the recovery job. */}}
{{- define "ochocast.transcription.stopEnv" -}}
- name: WORKER_STOP_URL
  value: {{ printf "%s/stop" (include "ochocast.transcription.controlUrl" .) | quote }}
- name: WORKER_CONTROL_TOKEN
  valueFrom:
    secretKeyRef:
      name: {{ include "ochocast.transcription.secretName" . }}
      key: controlToken
{{- end -}}

{{- define "ochocast.transcription.backendEnv" -}}
{{- if .Values.transcription.enabled }}
- name: TRANSCRIPTION_ENABLED
  value: "true"
- name: TRANSCRIPTION_API_URL
  value: {{ printf "https://%s-transcript:8443" (include "ochocast.fullname" .) | quote }}
- name: TRANSCRIPT_API_KEY
  valueFrom:
    secretKeyRef:
      name: {{ include "ochocast.transcription.secretName" . }}
      key: apiKey
- name: WORKER_START_URL
  value: {{ printf "%s/start" (include "ochocast.transcription.controlUrl" .) | quote }}
{{ include "ochocast.transcription.stopEnv" . }}
- name: TRANSCRIPTION_CRON
  value: {{ .Values.transcription.schedule | quote }}
- name: TRANSCRIPTION_TIMEZONE
  value: {{ .Values.transcription.timezone | quote }}
{{- end }}
{{- end -}}

{{/* ---------- Internal TLS ---------- */}}

{{/* The release runs an internal HTTPS service: the bundled queue or the transcription worker. */}}
{{- define "ochocast.internalTLS.needed" -}}
{{- if or (include "ochocast.queue.bundled" .) .Values.transcription.enabled }}true{{ end -}}
{{- end -}}

{{- define "ochocast.internalTLS.secretName" -}}
{{- default (printf "%s-internal-tls" (include "ochocast.fullname" .)) .Values.internalTLS.existingSecret -}}
{{- end -}}

{{/* DNS names of the internal services, for the generated certificate. */}}
{{- define "ochocast.internalTLS.names" -}}
{{- $names := list -}}
{{- range (list "queue" "transcript" "transcript-control") -}}
{{- $svc := printf "%s-%s" (include "ochocast.fullname" $) . -}}
{{- $names = concat $names (list $svc (printf "%s.%s" $svc $.Release.Namespace) (printf "%s.%s.svc" $svc $.Release.Namespace) (printf "%s.%s.svc.cluster.local" $svc $.Release.Namespace)) -}}
{{- end -}}
{{- toJson $names -}}
{{- end -}}

{{/* Node.js trusts one extra CA file. Pods that call internal services build it from the internal CA
     and, when set, trustedCA (init container "trust-bundle"). */}}
{{- define "ochocast.trustBundle.initContainer" -}}
- name: trust-bundle
  image: {{ include "ochocast.image" (dict "root" . "image" .Values.backend.image) | quote }}
  imagePullPolicy: {{ include "ochocast.pullPolicy" . }}
  command:
    - sh
    - -c
    - cat /etc/ochocast-internal-ca/ca.crt {{ if .Values.trustedCA.configMap }}/etc/ochocast-ca/ca.crt {{ end }}> /etc/ochocast-trust/ca.crt
  {{- include "ochocast.containerSecurity" (dict "root" . "user" 1000 "readOnly" true) | nindent 2 }}
  resources:
    requests: { cpu: 10m, memory: 16Mi }
    limits: { cpu: 100m, memory: 64Mi }
  volumeMounts:
    - { name: internal-ca, mountPath: /etc/ochocast-internal-ca, readOnly: true }
    - { name: trust, mountPath: /etc/ochocast-trust }
    {{- include "ochocast.trustedCA.mount" . | nindent 4 }}
{{- end -}}

{{- define "ochocast.trustBundle.env" -}}
{{- if include "ochocast.internalTLS.needed" . }}
- name: NODE_EXTRA_CA_CERTS
  value: /etc/ochocast-trust/ca.crt
{{- else }}
{{- include "ochocast.trustedCA.env" . }}
{{- end }}
{{- end -}}

{{- define "ochocast.trustBundle.mount" -}}
{{- if include "ochocast.internalTLS.needed" . }}
- { name: trust, mountPath: /etc/ochocast-trust, readOnly: true }
{{- else }}
{{- include "ochocast.trustedCA.mount" . }}
{{- end }}
{{- end -}}

{{- define "ochocast.trustBundle.volumes" -}}
{{- if include "ochocast.internalTLS.needed" . }}
- name: internal-ca
  secret:
    secretName: {{ include "ochocast.internalTLS.secretName" . }}
    items:
      - { key: ca.crt, path: ca.crt }
- name: trust
  emptyDir: {}
{{- end }}
{{- include "ochocast.trustedCA.volume" . }}
{{- end -}}

{{/* ghostunnel sidecar: HTTPS on 8443 in front of a plain HTTP port of the same pod.
     usage: include "ochocast.tlsSidecar" (dict "root" . "target" 8080) */}}
{{- define "ochocast.tlsSidecar" -}}
- name: tls
  image: {{ .root.Values.internalTLS.image | quote }}
  imagePullPolicy: IfNotPresent
  args:
    - server
    - --listen=0.0.0.0:8443
    - --target=127.0.0.1:{{ .target }}
    - --cert=/etc/ochocast-tls/tls.crt
    - --key=/etc/ochocast-tls/tls.key
    # Clients are not asked for a certificate: each service checks its own token or signature.
    - --disable-authentication
  ports:
    - { name: https, containerPort: 8443 }
  readinessProbe:
    tcpSocket: { port: https }
    periodSeconds: 10
  {{- include "ochocast.containerSecurity" (dict "root" .root "user" 65534 "readOnly" true) | nindent 2 }}
  resources:
    {{- toYaml .root.Values.internalTLS.resources | nindent 4 }}
  volumeMounts:
    - { name: internal-tls, mountPath: /etc/ochocast-tls, readOnly: true }
{{- end -}}

{{- define "ochocast.tlsSidecar.volume" -}}
- name: internal-tls
  secret:
    secretName: {{ include "ochocast.internalTLS.secretName" . }}
    defaultMode: 0440
{{- end -}}

{{/* Host name of the S3 endpoint (no port), the only one the transcription worker downloads audio from. */}}
{{- define "ochocast.objectStorage.host" -}}
{{- regexReplaceAll ":[0-9]+$" (urlParse .Values.objectStorage.endpoint).host "" -}}
{{- end -}}

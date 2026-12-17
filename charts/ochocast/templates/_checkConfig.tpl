{{/* Fails the render with an explicit message when a required combination is missing. */}}
{{- define "ochocast.checkConfig" -}}
{{- $v := .Values -}}
{{- if not $v.host -}}
{{- fail "host is required: the public hostname, e.g. live.example.org" -}}
{{- end -}}
{{- if not $v.image.registry -}}
{{- fail "image.registry is required: leave the default (public images) or set the registry holding your own builds (docs/operations.md)" -}}
{{- end -}}
{{- if eq (default "dev" $v.release.channel) "production" -}}
{{- $fix := "dispatch .github/workflows/promote-stable.yml, or set release.channel to staging or dev (docs/versions.md, \"Release channels\")" -}}
{{- if or (not $v.image.tag) (hasPrefix "contract-" (toString $v.image.tag)) -}}
{{- fail (printf "release.channel=production needs image.tag set to the release's build (sha-<commit>), not the moving %q: the SFU worker VMs pull by tag; %s" (include "ochocast.tag" .) $fix) -}}
{{- end -}}
{{- $digests := default dict $v.image.digests -}}
{{- range $name := list "ochocast-frontend" "ochocast-backend" "sfu-controlplane" "sfu" "live-recorder" "ffmpeg-worker" "transcript" -}}
{{- if not (index $digests $name) -}}
{{- fail (printf "release.channel=production runs pinned images: image.digests.%s is missing; %s" $name $fix) -}}
{{- end -}}
{{- end -}}
{{- $tags := dict "frontend.image.tag" $v.frontend.image.tag "backend.image.tag" $v.backend.image.tag "recorder.image.tag" $v.recorder.image.tag "sfu.scaleway.image.tag" $v.sfu.scaleway.image.tag "sfu.scaleway.workerImage.tag" $v.sfu.scaleway.workerImage.tag "sfu.kubernetes.image.tag" $v.sfu.kubernetes.image.tag "sfu.kubernetes.workerImage.tag" $v.sfu.kubernetes.workerImage.tag "transcoding.worker.image.tag" $v.transcoding.worker.image.tag "transcription.worker.image.tag" $v.transcription.worker.image.tag -}}
{{- range $key, $tag := $tags -}}
{{- if hasPrefix "contract-" (toString $tag) -}}
{{- fail (printf "release.channel=production refuses %s=%q: a contract-<N> tag moves; leave it empty (image.tag applies) or pin a build" $key $tag) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if eq $v.postgresql.mode "external" -}}
{{- if or (not $v.postgresql.external.host) (not $v.postgresql.external.existingSecret) -}}
{{- fail "postgresql.mode=external needs postgresql.external.host and postgresql.external.existingSecret" -}}
{{- end -}}
{{- end -}}
{{- if or (not $v.objectStorage.endpoint) (not $v.objectStorage.existingSecret) -}}
{{- fail "objectStorage.endpoint and objectStorage.existingSecret are required (any S3-compatible storage)" -}}
{{- end -}}
{{- if eq $v.oidc.mode "external" -}}
{{- if or (not $v.oidc.serverUrl) (not $v.oidc.realm) (not $v.oidc.existingSecret) -}}
{{- fail "oidc.mode=external needs oidc.serverUrl, oidc.realm and oidc.existingSecret (a Keycloak realm, see docs/architecture.md), or use oidc.mode=bundled" -}}
{{- end -}}
{{- else if or (ne $v.oidc.frontendClientId "ochocast") (ne $v.oidc.backendClientId "nest-back") -}}
{{- fail "oidc.mode=bundled imports the clients ochocast and nest-back: keep oidc.frontendClientId and oidc.backendClientId at their defaults" -}}
{{- end -}}
{{- if and $v.recorder.enabled (eq $v.sfu.mode "none") -}}
{{- fail "recorder.enabled needs live streaming: set sfu.mode to external, scaleway or kubernetes" -}}
{{- end -}}
{{- if and $v.backend.recordingUrl (eq $v.sfu.mode "none") -}}
{{- fail "backend.recordingUrl needs live streaming: set sfu.mode to external, scaleway or kubernetes" -}}
{{- end -}}
{{- if include "ochocast.recording.enabled" . -}}
{{- if and (eq $v.sfu.mode "external") (not $v.sfu.webhookSecret.existingSecret) -}}
{{- fail "recording with sfu.mode=external needs sfu.webhookSecret.existingSecret: a Secret with the SFU_WEBHOOK_SECRET of your workers under \"secret\"" -}}
{{- end -}}
{{- if and (not $v.recorder.enabled) (not $v.recorder.sharedSecret.existingSecret) -}}
{{- fail "backend.recordingUrl needs recorder.sharedSecret.existingSecret: a Secret with the RECORDING_SHARED_SECRET of your recorder under \"secret\"" -}}
{{- end -}}
{{- if and (eq $v.sfu.mode "scaleway") (not (include "ochocast.publicTLS" .)) -}}
{{- fail "recording with sfu.mode=scaleway needs ingress.tls.enabled (or ingress.tls.terminatedUpstream): worker VMs send the recording and webhook secrets to the backend over the Internet" -}}
{{- end -}}
{{- if lt (int (trimSuffix "Gi" $v.backend.recordingUploadSizeLimit)) 8 -}}
{{- fail "backend.recordingUploadSizeLimit must be at least 8Gi: one recording segment can reach 8 GB, and a pod past its limit is evicted" -}}
{{- end -}}
{{- end -}}
{{- if and (eq $v.sfu.mode "external") (not $v.sfu.external.url) -}}
{{- fail "sfu.mode=external needs sfu.external.url" -}}
{{- end -}}
{{- with $v.sfu.turn.bundled -}}
{{- if .enabled -}}
{{- if ne $v.sfu.mode "kubernetes" -}}
{{- fail "sfu.turn.bundled needs sfu.mode=kubernetes (with sfu.mode=scaleway, infra/scaleway/sfu-support runs coturn: give it in sfu.turn.urls)" -}}
{{- end -}}
{{- if not .host -}}
{{- fail "sfu.turn.bundled.host is required: the public name or address of the node coturn runs on" -}}
{{- end -}}
{{- if ge (int .relayPortMin) (int .relayPortMax) -}}
{{- fail "sfu.turn.bundled.relayPortMin must be below relayPortMax" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $v.sfu.turn.urls -}}
{{- if not (has $v.sfu.mode (list "kubernetes" "scaleway")) -}}
{{- fail "sfu.turn needs sfu.mode kubernetes or scaleway (the release runs the workers); with sfu.mode=external, give TURN_SERVER, TURN_USERNAME and TURN_PASSWORD to your SFU workers" -}}
{{- end -}}
{{- if and (not $v.sfu.turn.existingSecret) (not $v.sfu.turn.bundled.enabled) -}}
{{- fail "sfu.turn.urls needs sfu.turn.existingSecret: a Secret with the TURN user and password (keys sfu.turn.usernameKey and passwordKey)" -}}
{{- end -}}
{{- end -}}
{{- if eq $v.sfu.mode "scaleway" -}}
{{- $s := $v.sfu.scaleway -}}
{{- if or (not $s.host) (not $s.credentialsSecret) (not $s.workerSecurityGroupId) (not $s.managedTag) -}}
{{- fail "sfu.mode=scaleway needs sfu.scaleway.host, credentialsSecret, workerSecurityGroupId and managedTag" -}}
{{- end -}}
{{- end -}}
{{- if eq $v.sfu.mode "kubernetes" -}}
{{- $k := $v.sfu.kubernetes -}}
{{- if not $k.host -}}
{{- fail "sfu.mode=kubernetes needs sfu.kubernetes.host" -}}
{{- end -}}
{{- if gt (int $k.autoscaling.minReplicas) (int $k.autoscaling.maxReplicas) -}}
{{- fail "sfu.kubernetes.autoscaling.minReplicas is above maxReplicas" -}}
{{- end -}}
{{- if gt (add $k.iceUdpPortMin (mul $k.autoscaling.maxReplicas $k.udpPortsPerWorker)) 65536 -}}
{{- fail "sfu.kubernetes: iceUdpPortMin + maxReplicas * udpPortsPerWorker goes past port 65535" -}}
{{- end -}}
{{- end -}}
{{- if and (or (gt (int $v.backend.replicas) 1) $v.backend.autoscaling.enabled) (eq $v.redis.mode "none") -}}
{{- fail "more than one backend replica needs redis.mode (bundled or external): the chat shares its rooms through Redis" -}}
{{- end -}}
{{- if and (eq $v.redis.mode "external") (not $v.redis.external.existingSecret) -}}
{{- fail "redis.mode=external needs redis.external.existingSecret (a Secret with the Redis URL under \"url\")" -}}
{{- end -}}
{{- if and $v.backend.autoscaling.enabled (gt (int $v.backend.autoscaling.minReplicas) (int $v.backend.autoscaling.maxReplicas)) -}}
{{- fail "backend.autoscaling.minReplicas is above maxReplicas" -}}
{{- end -}}
{{- if and (eq $v.oidc.mode "bundled") $v.oidc.bundled.database.host (not $v.oidc.bundled.database.existingSecret) -}}
{{- fail "oidc.bundled.database.host needs oidc.bundled.database.existingSecret (the Keycloak database user's password)" -}}
{{- end -}}
{{- if and (eq $v.postgresql.mode "bundled") $v.postgresql.bundled.backup.enabled (not $v.objectStorage.buckets.backups) -}}
{{- fail "postgresql.bundled.backup needs objectStorage.buckets.backups (or set postgresql.bundled.backup.enabled=false and back up the database yourself)" -}}
{{- end -}}
{{- if and (eq $v.sfu.mode "external") (not $v.sfu.controlToken.existingSecret) -}}
{{- fail "sfu.mode=external needs sfu.controlToken.existingSecret: a Secret with your control plane's SFU_CONTROL_TOKEN under \"token\"" -}}
{{- end -}}
{{- if $v.transcoding.enabled -}}
{{- /* PUBLIC_API_URL (HLS playlist URLs for browsers) follows the ingress scheme: the backend
     refuses to start with a queue unless it is https, whatever URL the workers report to. */ -}}
{{- if not (include "ochocast.publicTLS" .) -}}
{{- fail "transcoding.enabled needs ingress.tls.enabled, or ingress.tls.terminatedUpstream when a load balancer in front of the ingress ends TLS: the backend refuses to start with a queue unless its public URL (PUBLIC_API_URL, built from the ingress scheme) is https; transcoding.backendUrl only changes where workers send results" -}}
{{- end -}}
{{- if and $v.transcoding.backendUrl (not (hasPrefix "https://" $v.transcoding.backendUrl)) -}}
{{- fail "transcoding.backendUrl must be an https URL ending in /api" -}}
{{- end -}}
{{- if not (has $v.transcoding.queue.mode (list "bundled" "external")) -}}
{{- fail "transcoding.queue.mode must be bundled or external" -}}
{{- end -}}
{{- if eq $v.transcoding.queue.mode "external" -}}
{{- $e := $v.transcoding.queue.external -}}
{{- if or (not $e.endpoint) (not $e.region) (not $e.transcodeQueueUrl) (not $e.existingSecret) -}}
{{- fail "transcoding.queue.mode=external needs transcoding.queue.external.endpoint, region, transcodeQueueUrl and existingSecret" -}}
{{- end -}}
{{- if not (hasPrefix "https://" $e.endpoint) -}}
{{- fail "transcoding.queue.external.endpoint must be https: the application refuses a queue over plain HTTP" -}}
{{- end -}}
{{- if and $v.transcoding.render.enabled (not $e.renderQueueUrl) -}}
{{- fail "transcoding.render.enabled with an external queue needs transcoding.queue.external.renderQueueUrl (or set transcoding.render.enabled=false)" -}}
{{- end -}}
{{- if and $v.transcoding.merge.enabled (not $e.mergeQueueUrl) -}}
{{- fail "transcoding.merge.enabled with an external queue needs transcoding.queue.external.mergeQueueUrl (or set transcoding.merge.enabled=false)" -}}
{{- end -}}
{{- end -}}
{{- $j := $v.transcoding.jobs -}}
{{- $visibility := int $v.transcoding.queue.visibilityTimeoutSeconds -}}
{{- $receives := int (include "ochocast.queue.maxReceiveCount" .) -}}
{{- if lt (int $j.leaseSeconds) 3330 -}}
{{- fail "transcoding.jobs.leaseSeconds must be at least 3330: workers refuse a lease shorter than their deadline (TRANSCODING_JOB_TIMEOUT_MS, up to 3300 s) plus 30 s" -}}
{{- end -}}
{{- if lt $visibility (add (int $j.leaseSeconds) 60) -}}
{{- fail (printf "transcoding.queue.visibilityTimeoutSeconds (%d) must be at least transcoding.jobs.leaseSeconds + 60 (%d): a message seen again before the lease ends is dropped as already running" $visibility (add (int $j.leaseSeconds) 60)) -}}
{{- end -}}
{{- if le (int (include "ochocast.jobs.redispatchAfter" .)) (mul $receives $visibility) -}}
{{- fail (printf "transcoding.jobs.redispatchAfterSeconds must be above maxReceiveCount x visibilityTimeoutSeconds (%d s): the queue may still deliver the job, and sending it again duplicates it" (mul $receives $visibility)) -}}
{{- end -}}
{{- if and $v.transcoding.render.enabled (gt (int $j.renderMaxAttempts) $receives) -}}
{{- fail (printf "transcoding.jobs.renderMaxAttempts must be at most the queue's maxReceiveCount (%d): renders are never sent again, their message reaches the dead-letter queue first" $receives) -}}
{{- end -}}
{{- if $v.transcoding.scaleToZero.enabled -}}
{{- range $name, $w := dict "worker" $v.transcoding.worker "merge" $v.transcoding.merge "render" $v.transcoding.render -}}
{{- if and (or (eq $name "worker") $w.enabled) (lt (int $w.replicas) 1) -}}
{{- fail (printf "transcoding.%s.replicas must be 1 or more with transcoding.scaleToZero.enabled: the controller scales the worker between 0 and it" $name) -}}
{{- end -}}
{{- end -}}
{{- if lt (int $v.transcoding.scaleToZero.cooldownSeconds) 120 -}}
{{- fail "transcoding.scaleToZero.cooldownSeconds must be at least 120: queue counts lag, and a shorter cooldown stops workers that just took a job" -}}
{{- end -}}
{{- end -}}
{{- if and $v.transcoding.merge.enabled (gt (int $j.mergeMaxAttempts) $receives) -}}
{{- fail (printf "transcoding.jobs.mergeMaxAttempts must be at most the queue's maxReceiveCount (%d): merges are never sent again, their message reaches the dead-letter queue first" $receives) -}}
{{- end -}}
{{- end -}}
{{- if $v.transcription.enabled -}}
{{- if not $v.transcoding.enabled -}}
{{- fail "transcription.enabled needs transcoding.enabled: the transcoding workers extract the audio Whisper reads" -}}
{{- end -}}
{{- if not (hasPrefix "https://" $v.objectStorage.endpoint) -}}
{{- fail "transcription.enabled needs an https objectStorage.endpoint: the worker only downloads audio over HTTPS" -}}
{{- end -}}
{{- end -}}
{{- if $v.frontend.autoscaling.enabled -}}
{{- if gt (int $v.frontend.autoscaling.minReplicas) (int $v.frontend.autoscaling.maxReplicas) -}}
{{- fail "frontend.autoscaling.minReplicas is above maxReplicas" -}}
{{- end -}}
{{- end -}}
{{- end -}}

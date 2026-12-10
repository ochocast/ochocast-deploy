# Architecture and building blocks

## Components

| Component | What it does | Image (built from github.com/ochocast/ochocast) | Needs |
|---|---|---|---|
| frontend | React single-page app served by nginx. Reads its settings at container start (`frontend/env.sh` writes `window._env_`), so one image fits every deployment. | `frontend/Dockerfile` | nothing at runtime |
| backend | NestJS REST API under `/api` and the chat (socket.io on `/socket.io`). Runs pending database migrations at startup. | `backend/Dockerfile` | PostgreSQL, S3, Keycloak |
| PostgreSQL | Application data. Version 15. | `postgres:15` | a volume |
| S3 storage | Videos, thumbnails, profile pictures, branding (4 buckets). Browsers upload videos in parts and download files through pre-signed URLs. | any S3-compatible service | public URL reachable by browsers |
| Keycloak | Login (OIDC). A public client for the browser, a confidential client for the backend. Bundled by Compose and by the chart (`oidc.mode: bundled`), or yours. | `quay.io/keycloak/keycloak` | a database (bundled: a schema of the application database) |
| SFU control plane | Creates rooms, routes streamers (WHIP) and viewers to a worker. On Scaleway it can also create and delete worker VMs on demand. | `sfuServer/Dockerfile.controlplane` | workers |
| SFU worker | Relays WebRTC media (Pion). Registers itself with the control plane. | `sfuServer/Dockerfile.sfu` | public IP, open UDP range |
| coturn | Relays media for viewers behind restrictive networks. Optional. | Ubuntu package | public IP, UDP 3478 and a relay range |
| FFmpeg workers | Transcode uploaded videos (renditions, thumbnails, audio for subtitles), merge the segments of a recording, and render video montages (with the silence analysis that proposes cuts). Three Deployments of the same image (`FFMPEG_WORKER_MODE` transcode, merge or render), each with a relay that reads its queue and posts jobs to it. Chart `transcoding.enabled`, `compose/media.yml`. | `ffmpegServer/Dockerfile` | a queue, S3, the backend's public HTTPS URL |
| Job queue | Holds transcoding, merge and montage jobs; the backend sends, the relays receive. Any SQS API: bundled ElasticMQ behind TLS (`transcoding.queue.mode=bundled`), or Scaleway Queues, AWS SQS (`external`). Compose: ElasticMQ behind Caddy. | `softwaremill/elasticmq-native` | nothing (bundled), or three queues and one key pair (or one for the backend, one for the relays) |
| Transcription worker | Whisper (faster-whisper) behind an HTTP API: the backend sends it audio URLs in a nightly batch and stores subtitles. Scaled from 0 to 1 pod for the batch by a small controller (`worker-control.py`), so it costs nothing in between. Chart `transcription.enabled`; always on with `compose/media.yml`. | `ffmpegServer/Dockerfile.transcript` (target `cpu`) | S3 over HTTPS, a volume for the model, 2 to 4 GB of memory |
| live recorder | Records the lives of armed tracks to MP4 and uploads each one to the backend as a segment for the organizer. Optional: `compose/sfu.yml`, chart `recorder.enabled`. One shared recorder, or one on each worker VM with `sfu.mode=scaleway`. | `liveRecoder/Dockerfile` | the SFU (WebRTC viewer), the backend (`RECORDING_SHARED_SECRET`), a disk |

## Traffic

| From | To | Port / path | Purpose |
|---|---|---|---|
| Browser | ingress or proxy | 443 `/` | frontend |
| Browser | ingress or proxy | 443 `/api` | REST API |
| Browser | ingress or proxy | 443 `/socket.io` | chat (websocket) |
| Browser | Keycloak | 443 | login pages, tokens |
| Browser | S3 | 443 | pre-signed downloads |
| Browser, OBS | SFU control plane | 443 `/whip`, `/viewer`, `/stream-status`, `/room/viewers` | WHIP, viewer signalling, live status (the only public SFU routes) |
| Browser | ingress or proxy | 443 `/api/tracks/<id>/live-room` | a speaker's room key, through the backend |
| Browser, OBS | SFU worker | UDP range | media |
| Backend | PostgreSQL | 5432 | SQL |
| Backend | S3 | 443 | uploads |
| Backend | Keycloak | 443 | realm keys (token validation) |
| Backend | SFU control plane | internal (or 443 with an external SFU) | room creation, room keys, recorder discovery, with `SFU_CONTROL_TOKEN` |
| Backend | Redis | 6379 | chat between backend replicas (optional) |
| SFU worker | SFU control plane | internal, or 443 for Scaleway worker VMs | registration, heartbeat every 5 s, with `SFU_CONTROL_TOKEN` |
| SFU control plane | worker | signalling port | proxies WHIP and viewer requests |
| SFU worker | Backend | 443 `/api/recordings/live-events`, through the ingress (internal on Compose) | "live started" or "stopped", with `SFU_WEBHOOK_SECRET` |
| Backend | recorder | internal 8080, or the recorder port of a Scaleway worker VM | start, stop and status of a recording, signed with `RECORDING_SHARED_SECRET` |
| Recorder | SFU control plane | internal | which worker carries a live, with `SFU_CONTROL_TOKEN` (shared recorder only) |
| Recorder | SFU worker | signalling port, then UDP | receives the live as a WebRTC viewer |
| Recorder | Backend | internal `/api/recordings/segments`, or 443 through the ingress from a Scaleway worker VM | uploads a segment (up to 8 GB), with `RECORDING_SHARED_SECRET` |

## Recording a live

An organizer arms a track (`PUT /api/recordings/track/<id>/armed`); the flag stays across lives. When
a live starts, the worker carrying it tells the backend, which starts the recorder if the track is
armed. When the live stops, the backend stops the recorder, and the recorder uploads the file as an
unlisted segment. The organizer lists segments under `GET /api/recordings/track/<id>` and can publish
them. Arming during a live starts the recorder at once; disarming stops it and keeps the segment.

With `transcoding.enabled`, the organizer can merge segments into one video: the backend queues a
merge job, the merge worker joins the files and the result is transcoded like an upload. Without it,
the API answers 503 for a merge.

Video montages work the same way: the creator saves a montage (passages of the original, texts),
the backend queues a render job on its own queue, the render worker cuts, writes the texts, joins
and encodes the passages to HLS, and viewers get the montage while the original stays untouched.
The editor's silence analysis runs on the same worker. Without `transcoding.render.enabled`, saving
a montage answers 503.

## Transcoding and subtitles

A browser uploads a video in parts straight to S3, then the backend queues a transcoding job. The
relay next to a transcoding worker takes it from the queue and posts it to the worker, signed with
`TRANSCODING_DISPATCH_SECRET`. The worker downloads the source, makes the renditions and thumbnails,
uploads them, and reports to the backend's public URL (`TRANSCODING_BACKEND_URL`, HTTPS) signed with
`TRANSCODING_CALLBACK_SECRET`. A job that fails with a server error comes back to the queue a minute
later; after five tries it goes to the dead-letter queue, and the backend marks the video failed when
its lease runs out.

Every night (`transcription.schedule`), the backend asks the controller to start the transcription
worker, waits for its health check, sends the audio of each new video (pre-signed S3 URL), stores
the subtitles, and stops the worker. A CronJob stops it if the backend died during a batch.

Internal calls (backend to queue, relays to queue, backend to the transcription worker and its
controller) use HTTPS with the release's internal CA (`internalTLS`): the application refuses plain
HTTP for them in production.

On Compose (`compose/media.yml`) the same components run on one machine. Caddy serves the queue and
the transcription worker over HTTPS with its own internal CA (`tls internal`, on ports the machine
does not publish); a one-shot container copies that CA's root certificate, not its key, to a volume
the backend, the workers and the relays trust. The transcription worker is always on: the start and
stop URLs answer to the control token without doing anything.

## Settings each component reads

The complete list, with what provides each one, is the infrastructure contract
[`contract/ochocast.toml`](../contract/ochocast.toml), checked against the application by
`contract/check.py` ([`versions.md`](versions.md)). The main ones:

Frontend: `REACT_APP_API_URL`, `REACT_APP_API_PORT`, `REACT_APP_AUTHORIZATION_ENDPOINT`
(the realm issuer URL), `REACT_APP_CLIENT_ID`, `REACT_APP_REDIRECT_URI`,
`REACT_APP_SFU_CONTROL_PLANE_URL`.

Backend: `PORT`, `NODE_ENV`, `PUBLIC_API_URL`, `PG_HOST`, `PG_PORT`, `PG_DATABASE`,
`PG_USERNAME`, `PG_PASSWORD`, `AUTH_SERVER_URL`, `AUTH_REALM`, `AUTH_CLIENT_ID`, `AUTH_SECRET`,
`KEYCLOAK_TOKEN_VALIDATION`, `STOCK_SERVER_URL`, `STOCK_REGION`, `STOCK_CLIENT_ID`,
`STOCK_SECRET`, `STOCK_MEDIA_BUCKET`, `STOCK_MINIATURE_BUCKET`, `STOCK_PROFILE_PICTURE_BUCKET`,
`STOCK_BRANDING_BUCKET`, `CONTROL_PLANE_URL`, `SFU_CONTROL_TOKEN`, `CORS_ALLOWED_ORIGINS`, and
optionally `REDIS_URL`, `RECORDING_VM_URL`, `RECORDING_SHARED_SECRET`, `SFU_WEBHOOK_SECRET`,
`RECORDING_UPLOAD_DIR`, `UPLOAD_CHECKSUM_MODE`, for transcoding `TRANSCODING_QUEUE_PROVIDER`
(`scaleway`, the SQS client, or `disabled`), `TRANSCODING_QUEUE_ENDPOINT`, `_REGION`, `_URL`,
`_ACCESS_KEY`, `_SECRET_KEY`, `TRANSCODING_DISPATCH_SECRET`, `TRANSCODING_CALLBACK_SECRET`,
`RECORDING_MERGE_QUEUE_URL`, `VIDEO_EDIT_RENDER_QUEUE_URL`, `VIDEO_EDIT_RENDER_LEASE_SECONDS`,
`_MAX_ATTEMPTS`, `_STALE_SECONDS`, `VIDEO_EDIT_ANALYSIS_ENABLED`, and for subtitles `TRANSCRIPTION_ENABLED`, `TRANSCRIPTION_API_URL`,
`TRANSCRIPT_API_KEY`, `WORKER_START_URL`, `WORKER_STOP_URL`, `WORKER_CONTROL_TOKEN`,
`TRANSCRIPTION_CRON`, `TRANSCRIPTION_TIMEZONE`.

FFmpeg worker: `FFMPEG_WORKER_MODE`, `TRANSCODING_BACKEND_URL`, the two job secrets, the `STOCK_*`
storage settings, `TRANSCODING_WORK_DIR`, `TRANSCODING_MAX_DURATION_SECONDS` (transcode) or
`TRANSCODING_MAX_SOURCE_BYTES` (merge, render).

Transcription worker: `TRANSCRIPT_API_KEY`, `TRANSCRIPT_ALLOWED_AUDIO_HOSTS` (the S3 host),
`LOCAL_WHISPER_MODEL`, `WHISPER_MODEL_CACHE`, `TRANSCRIPT_PORT`.

Recorder: `BACKEND_PUBLIC_URL`, `RECORDING_SHARED_SECRET`, `CONTROL_PLANE_URL` and
`SFU_CONTROL_TOKEN` (shared recorder), or `RECORDER_SFU_URL` (on a worker VM, set by its bootstrap
script), `TMPDIR` (where recordings are written), `RECORDER_SHUTDOWN_GRACE_SECONDS`.

SFU worker: `BACKEND_URL`, `SFU_WEBHOOK_SECRET`, besides its control plane and media settings. On
`sfu.mode=scaleway` the control plane copies them to each VM it creates, with
`SFU_RECORDER_IMAGE_TAG`, `SFU_RECORDER_PORT` and `RECORDING_SHARED_SECRET`.

The chart and the Compose file set all of them; you only give hostnames and Secrets.

## Contract of each building block

What you must provide if you bring your own instead of using the template's.

| Block | Must offer | Check |
|---|---|---|
| Kubernetes | A supported version, a default StorageClass (for bundled PostgreSQL and SFU state), an ingress controller. A CNI that enforces NetworkPolicy if you enable them. | `kubectl get nodes`, `kubectl get storageclass` |
| Ingress + TLS | Routes `/`, `/api`, `/socket.io` of one host, websockets allowed. With `sfu.mode=scaleway` and the recorder, `/api/recordings/segments` takes bodies up to 8 GB for 30 minutes (the chart sets this for ingress-nginx; a Traefik needs `readTimeout: 0`). | `helm test` |
| PostgreSQL | Version 15, one database and one non-admin user owning it, reachable from the backend, backed up. The extensions `uuid-ossp` and `unaccent` (the user creates them in migrations: give it `CREATE` on the database, or create them first as an administrator). Session pooling only: no PgBouncer in transaction mode (migrations take an advisory lock). | `psql -c 'select 1'` from the cluster |
| S3 | Path-style addressing, pre-signed URLs and multipart uploads, a public URL browsers can reach, CORS allowing `GET` and `PUT` from your site's origin and exposing `ETag`, 4 buckets. | upload and play a video |
| Keycloak | A realm with: public client (standard flow, PKCE S256, redirect `https://<host>/*`, web origin `https://<host>`), confidential client with a secret for the backend. Admin console not public. See `compose/keycloak/ochocast-realm.json`. | `/realms/<realm>/.well-known/openid-configuration` answers |
| SFU | A control plane URL the browser and backend reach, and at least one registered worker with a public IP and an open UDP range. | `POST /room/create` returns `ready` |
| Job queue | Transcoding on: the SQS query API over HTTPS (`ReceiveMessage`, `DeleteMessage`, `ChangeMessageVisibility`, SigV4), two queues with a visibility timeout above the longest job (65 minutes) and a dead-letter queue. Or the bundled one. | the relays log `relaying <queue> to <worker>`, then no `receive failed` |
| Transcription | Subtitles on: memory for the model (2 GB for `small`), outbound HTTPS to Hugging Face on first start (or a pre-filled model volume), the S3 endpoint over HTTPS. | the nightly batch logs, or `POST /start` on the controller |
| TURN | Optional. coturn with long-term credentials, UDP/TCP 3478 and a relay range, given to the SFU workers with `sfu.turn` (chart) or `TURN_*` (Compose); `sfu.turn.bundled` runs it in the cluster next to worker pods. | a Trickle ICE test lists a `relay` candidate |

## Equivalent services

| Block | Scaleway (reference) | AWS | Google Cloud | Azure | OVHcloud | Self-hosted |
|---|---|---|---|---|---|---|
| Kubernetes | Talos on Instances (this repo) or Kapsule | EKS | GKE | AKS | Managed Kubernetes | Talos, k3s, RKE2 |
| PostgreSQL | Managed Database | RDS | Cloud SQL | Azure Database for PostgreSQL | Public Cloud Databases | chart `bundled` mode, CloudNativePG |
| S3 | Object Storage | S3 | Cloud Storage (HMAC keys) | none native: run SeaweedFS or Garage | Object Storage | SeaweedFS, Garage, Ceph RGW |
| Keycloak | VM or pod | pod or EC2 | pod | pod | pod | Keycloak operator, Compose file here |
| SFU autoscaling | worker VMs on demand (`sfu.mode=scaleway`) | worker pods, HPA on CPU (`sfu.mode=kubernetes`, nodes with public IPs) | same | same | same | worker pods, HPA on CPU (`sfu.mode=kubernetes`, [`infra/onprem/`](../infra/onprem/)) |
| DNS | Domains and DNS | Route 53 | Cloud DNS | Azure DNS | OVHcloud DNS | any |
| Job queue | Queues (SQS API, `infra/scaleway/queues`) | SQS | none with the SQS API: bundled ElasticMQ | none: bundled ElasticMQ | none: bundled ElasticMQ | bundled ElasticMQ |
| Subtitles | worker pod (CPU), or a GPU pool | pod, GPU node group | pod, GPU node pool | pod, GPU node pool | pod | pod (CPU) |
| Registry | Container Registry | ECR | Artifact Registry | ACR | Managed Private Registry | Harbor, ghcr.io |

WebRTC needs public IPs and open UDP ports on the SFU workers: an HTTP load balancer is not enough.

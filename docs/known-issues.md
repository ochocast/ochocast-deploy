# Known issues

What still limits this template, as of chart 0.6 (infrastructure contract 1, the application's
`main` of 2026-12-09).
Items marked **app** need a change in the application repository. Fixed in 0.3: the SFU's open
internal API, the single backend replica, the missing health endpoint, hard-coded CORS origins,
lives cut by scale-down, a chat that trusted whatever identity its messages claimed, root
containers, Keycloak sharing the application's database user, no backups of the bundled database, and the reference platform's retired ingress-nginx and missing
StorageClass ([`CHANGELOG.md`](../CHANGELOG.md)).

## Application

| Issue | Effect | Status |
|---|---|---|
| **app** The migration history cannot build an empty database: `AddChatMessageEditsAndReactions1733676000000` alters `chat_messages`, created by the later `CreateChatMessagesTable1760381861504`; `AlterVideoDurationToFloat1738191953000` alters a column added by `AddDurationToVideo1762900000000`. | A plain `migration:run` on an empty database fails at its first migration. | Worked around: on an empty database, `db-replay.js` (run by `db-bootstrap.sh`, chart and Compose) runs the migrations in timestamp order except these two, which run right after the migration they depend on (`RUN_AFTER`), and records them as TypeORM does. A fresh install gets the schema production has. Fix in the app: make migrations replayable in timestamp order, then empty `RUN_AFTER`. |
| **app** No migration creates the join table of video tags (`video_entity_tags_tag_entity`), which every video page queries: migrations alone do not build a working database. | A database built by the migrations only fails on videos. | Worked around: after the migrations, `db-replay.js` creates the tables and columns the entities use that no migration creates (the additive part of `schema:sync`, logged), and leaves every other difference as the migrations made it. Fix in the app: a migration for each of them. |
| **app** The SFU autoscaler only has a Scaleway provider (`sfuServer/cmd/controlplane/main.go` calls `scaleway.New` directly, issue #152). | Elsewhere, no worker VMs on demand. | The chart's `sfu.mode=kubernetes` scales worker pods on CPU instead; workers drain before they stop. |
| Installs made from an empty database by chart 0.4 or an earlier Compose file built the schema from the entities and marked every migration as applied, so what only migrations create is missing: the content search tables, `transcription_runtime` and its row, some indexes. | Search fails; the nightly subtitles and their recovery job fail on `transcription_runtime`. | Fixed for new installs (migrations replayed). Existing ones are repaired at their next start: `db-search-schema.js` (the application's own `ensureSearchSchema`) and `db-repair.js`, each object only when its migration is recorded and the object is missing (chart and Compose). |
| **app** The application only pushes jobs to a queue and expects something to call its workers over HTTP (Scaleway serverless triggers). | Without a relay, queued jobs are never run. | The chart runs a relay next to each worker (`files/queue-relay.py`): it reads the queue (any SQS API), posts the job to the worker, deletes it on 2xx/4xx and retries on 5xx. Fix in the app: a pull mode in the worker. |
| Compose runs transcoding, merging and subtitles only with the media add-on (`media.yml`), and the application then needs HTTPS for the whole site. | Without the add-on, videos play as uploaded (one quality, mp4, mov, m4v and webm only), segments are merged by hand, no subtitles. With it on a computer, the browser must trust Caddy's local CA once (`compose/README.md`); the Whisper worker stays on (about 2 GB of memory for `small`). | Add-on available (`compose/media.yml`, `tests/media-compose.sh`). The chart (`transcoding`, `transcription`) and `infra/onprem` run them too. |
| **app** The merge worker normalises each segment with `-vsync cfr` (`ffmpegServer/src/services/merge.service.ts`); FFmpeg 9 removed that option, and `ffmpegServer/Dockerfile` installs Alpine's current FFmpeg (9.1 in images built on 2026-12-09). | Every merge fails (`Unrecognized option 'vsync'`), is retried, then marked failed; the organizer cannot merge segments. Seen by `tests/media.sh`. | Open: fixed in ochocast/ochocast#214 (`-fps_mode cfr`), not merged yet. Until then `contract-1` does not move: the media test of `images.yml` fails on merges. |
| **app** The recorder keeps a recording on its local disk until the backend accepts it, and a file left by a restart is not uploaded when it comes back. | A recorder restart during a live leaves the file on its volume (`recorder.persistence`, on by default) for 24 hours, to recover by hand. | Open. |
| **app** The backend's HTTP server keeps Node's default limit of 5 minutes to receive a request, and sets no other. | A segment has to arrive in 5 minutes: 8 GB needs about 27 MB/s, usually fine inside the cluster, less so from a Scaleway worker VM. The upload is retried, and the file stays with the recorder until it succeeds or the worker goes away. | Open, not measured here. |
| **app** On first login the home page sometimes calls `/api/events` before the token is attached; after creating an event, the page calls `/api/events/undefined`. | One 401 or 400 in the console; a reload fixes it. | Open, cosmetic. |
| **app** `dev-tools` in the app repository pins `minio/minio@sha256:14ce…`; that Docker Hub repository no longer exists. | The app's local dev setup cannot pull its storage image. | This template uses SeaweedFS instead. |
| The frontend image's nginx starts as root (port 80, it writes its settings at start). | It keeps four capabilities (`CHOWN`, `SETUID`, `SETGID`, `NET_BIND_SERVICE`); Pod Security "restricted" is not possible for that pod. | Open. Fix in the app: an unprivileged nginx image on port 8080. |

## Platform

| Issue | Effect |
|---|---|
| Talos's default CNI (Flannel) ignores NetworkPolicy, and the reference Traefik runs with `hostNetwork` (no cloud load balancer in front of Talos). | On the reference cluster, `networkPolicy.enabled` does nothing. With an enforcing CNI, a `hostNetwork` controller is seen as node traffic, not as a pod of its namespace, so the policies would block the site: put the controller behind a Service or load balancer first. Policies are tested on k3s (`tests/k3d.sh`). |
| The Talos API endpoint is the first control plane node's address. | With three control plane nodes the cluster survives a node loss, but `kubectl` and Talos need another address if that node is the one lost: put a load balancer or DNS name in front of the API for production. |
| The bundled PostgreSQL is a single pod. | Fine for small sites with the nightly dump; for production, use a managed or replicated PostgreSQL (`postgresql.mode=external`). |
| The SFU control plane is a single pod (its room state is one file on a volume). | New lives wait while it restarts; running lives continue on their workers. |
| MinIO stopped publishing community images. | The Compose file uses SeaweedFS; any S3 service works. |
| The bundled queue (ElasticMQ, `transcoding.queue.mode=bundled`) keeps its messages in memory. | Jobs waiting when it restarts are lost; the backend sends a job nobody claimed again after `transcoding.jobs.redispatchAfterSeconds` (6.5 h by default), so they are late, not lost. Use an external SQS queue (`mode=external`) for durable jobs. |
| The public URLs (site, API, Keycloak, SFU) take their scheme from `ingress.tls.enabled`: TLS ended by a load balancer in front of a plain-HTTP ingress is not supported. | The browser would be sent http URLs, and with transcoding the backend refuses to start (its `PUBLIC_API_URL` must be https), so the chart refuses `transcoding.enabled` without `ingress.tls.enabled`. Let the ingress terminate TLS (a TCP or pass-through load balancer in front of it). |
| The internal certificate (bundled queue, transcription worker) is generated by the chart and kept with `lookup`. | `helm template` and Argo CD cannot read the cluster: each render makes a new one. With them, give `internalTLS.existingSecret` (cert-manager, [`operations.md`](operations.md#internal-tls)). |
| Only the CPU image of the transcription worker is built (`Dockerfile.transcript`, target `cpu`). | Whisper `small` on CPU takes about real time per video; larger models need a GPU image built yourself and `transcription.worker.nodeSelector`/`tolerations`. |
| The template runs no TURN server. | Streamers and viewers whose network blocks the workers' UDP range cannot exchange media. Run coturn (`infra/scaleway/sfu-support` has one) and give it to the workers: `sfu.turn` (chart, `sfu.mode` kubernetes or scaleway), `TURN_SERVER`/`TURN_USERNAME`/`TURN_PASSWORD` in `.env` (Compose). OBS receives the relay from the SFU; browsers only use the relay candidates of the SFU side (**app**: the frontend hard-codes a STUN server and no TURN). |

- **Staging and production share storage access.** Scaleway IAM scopes Object Storage to a project,
  not to a bucket. The per-environment storage keys are separate credentials (revocable and
  auditable separately) but each can read and write every bucket of the project, the other
  environment's included (confirmed on a real account, 2026-10-12). For real isolation, deploy
  one Scaleway project per environment. The same holds for the shared database instance: one
  instance per environment isolates them fully. The same again for Queues: a Queues key
  (`infra/scaleway/queues`) reaches every queue of its project, so staging's backend key could
  send to production's queues.

## Not tested

- Merging recorded segments end to end: `tests/media.sh` requests it and the merge worker fails
  (application issue above), so the transcoding of a merge is not shown. Transcoding, subtitles
  and the search run end to end on k3d (`tests/media.sh`, with and without network policies), on
  one node, with Whisper `tiny` on CPU. Scaleway Queues as the external queue is rendered, not run
  from the cluster (production on Scaleway runs it through serverless triggers today).

- Merging recorded segments on Compose: `media.yml` runs the merge worker and its relay, and
  `tests/media-compose.sh` checks they start, but no test records a live with it yet (`tests/live.sh`
  runs without the add-on).
- WebRTC media and recording through on-demand Scaleway workers (`sfu.mode=scaleway`): its settings,
  routes and firewall rule are rendered and checked, not run. Live streaming and recording are tested
  on Compose (`tests/live.sh`) and on k3s (`tests/k3d.sh`, worker pods, one node). Live streaming
  was also tested on one real machine (`infra/onprem`, OBS over a VPN), before this recording flow.
- `cluster/`, `queues/` and `sfu-support/` against a real Scaleway account (`queues/` is checked by
  `tofu test` with a mocked provider). The relay's receive-only key must also delete messages and
  change their visibility: the team's serverless triggers delete with such a key, the visibility
  change is not verified. The worker sizing of `cluster/` is computed from the chart's requests
  (`infra/scaleway/README.md`, "Sizing"), not measured. `datastores/` was applied on 2026-10-12
  before 0.3 added the Keycloak databases. `cluster/` stopped at the quota of a
  brand-new account (`DEV1-M` at 0): new accounts may need a quota increase first.
- The 0.3 platform (`infra/scaleway/platform/install.sh`: Traefik, metrics-server, Scaleway CSI,
  kube-prometheus-stack) has been rendered with each chart's pinned version, not installed on a
  Talos cluster on Scaleway.
- The alert rules are rendered and checked by `tests/chart.sh`; they have not fired on a real
  Prometheus.

## Pitfalls to avoid in your copy

Mistakes that are easy to make when running this kind of setup. The template is built to avoid
them; keep them out of your copy:

- Cluster credentials (`kubeconfig`, `talosconfig`) or Terraform plans committed to Git. They
  give full control of the cluster to anyone who can read the history. Here they are outputs you
  write outside the repository, and `.gitignore` blocks them.
- Kubernetes and Talos APIs, or NodePorts, open to the whole Internet. Here `admin_cidrs` is
  required and refuses `0.0.0.0/0`; NodePorts are closed.
- A database with a public endpoint, or an application user with admin rights. Here it is on the
  private network only, with one non-admin user per environment.
- Keycloak in development mode (`start-dev`), with its database on temporary storage or its
  admin password in Git.
- Passwords set as plain environment variables of a managed container service, instead of
  secrets.
- Terraform state kept on one laptop. Configure a remote backend (`backend "s3"`) for each module.

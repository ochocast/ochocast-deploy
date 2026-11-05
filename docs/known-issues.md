# Known issues

What still limits this template, as of chart 0.4 and `ochocast/ochocast@5f0f36c` (2026-11-05).
Items marked **app** need a change in the application repository. Fixed in 0.3: the SFU's open
internal API, the single backend replica, the missing health endpoint, hard-coded CORS origins,
lives cut by scale-down, a chat that trusted whatever identity its messages claimed, root
containers, Keycloak sharing the application's database user, no backups of the bundled database, and the reference platform's retired ingress-nginx and missing
StorageClass ([`CHANGELOG.md`](../CHANGELOG.md)).

## Application

| Issue | Effect | Status |
|---|---|---|
| **app** The migration history cannot build an empty database: `AddChatMessageEditsAndReactions1733676000000` alters `chat_messages`, created by the later `CreateChatMessagesTable1760381861504`; `AlterVideoDurationToFloat1738191953000` alters a column added by `AddDurationToVideo1762900000000`. | A fresh install would crash at its first migration. | Worked around by `db-bootstrap.sh` (schema from the entities, then migrations marked as applied), run by `db-migrate`. Fix in the app: make migrations replayable in timestamp order. |
| **app** At `5f0f36c` the backend's production build includes `tests/auth/oidc.fixture.ts`, which moves its output to `dist/src/`. | The backend image has no `dist/main.js` or `dist/config/typeorm.config.js`: `db-migrate`, `db-bootstrap` and the image's own command cannot start. | Blocks this version. The fix belongs in ochocast/ochocast#179: add `tests` to `exclude` in `backend/tsconfig.build.json`. Chart 0.4 was tested with that one line added. |
| **app** The SFU autoscaler only has a Scaleway provider (`sfuServer/cmd/controlplane/main.go` calls `scaleway.New` directly, issue #152). | Elsewhere, no worker VMs on demand. | The chart's `sfu.mode=kubernetes` scales worker pods on CPU instead; workers drain before they stop. |
| **No transcoding.** The app transcodes through Scaleway Queues and serverless ffmpeg jobs, or not at all; this template runs it with transcoding off (`TRANSCODING_QUEUE_PROVIDER` unset). | Videos play as uploaded: one quality, no adaptive streaming, and only mp4, mov, m4v and webm files are accepted. Recorded segments are mp4. | By choice. The app's serverless transcoding is Scaleway-only, like the SFU autoscaler. |
| **app** The recorder keeps a recording on its local disk until the backend accepts it, and a file left by a restart is not uploaded when it comes back. | A recorder restart during a live leaves the file on its volume (`recorder.persistence`, on by default) for 24 hours, to recover by hand. | Open. |
| **app** Merging recording segments needs a queue and an ffmpeg worker (`RECORDING_MERGE_QUEUE_URL`) this template does not run. | The API answers 503 for a merge; segments can still be listed, played and published one by one. | By choice, like transcoding. |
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

- **Staging and production share storage access.** Scaleway IAM scopes Object Storage to a project,
  not to a bucket. The per-environment storage keys are separate credentials (revocable and
  auditable separately) but each can read and write every bucket of the project, the other
  environment's included (confirmed on a real account, 2026-10-12). For real isolation, deploy
  one Scaleway project per environment. The same holds for the shared database instance: one
  instance per environment isolates them fully.

## Not tested

- WebRTC media and recording through on-demand Scaleway workers (`sfu.mode=scaleway`): its settings,
  routes and firewall rule are rendered and checked, not run. Live streaming and recording are tested
  on Compose (`tests/live.sh`) and on k3s (`tests/k3d.sh`, worker pods, one node). Live streaming
  was also tested on one real machine (`infra/onprem`, OBS over a VPN), before this recording flow.
- `cluster/` and `sfu-support/` against a real Scaleway account. `datastores/` was applied on
  2026-10-12 before 0.3 added the Keycloak databases. `cluster/` stopped at the quota of a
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

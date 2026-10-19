# Known issues

Found while building and testing this template in September 2026, against
`ochocast/ochocast@3ba7fcd`; the template now runs `@88af2ed` (2026-10-16), where its workarounds
still apply (the database bootstrap, a single backend replica). Items marked **app** need a change
in the application repository.

## Application

| Issue | Effect | Status |
|---|---|---|
| **app** The migration history cannot build an empty database: `AddChatMessageEditsAndReactions1733676000000` alters `chat_messages`, created by the later `CreateChatMessagesTable1760381861504`; `AlterVideoDurationToFloat1738191953000` alters a column added by `AddDurationToVideo1762900000000`. | Every fresh install crashes at startup. | Worked around by `db-bootstrap.sh` (schema from the entities, then migrations marked as applied). Fix in the app: make migrations replayable in timestamp order. |
| **app** The backend cannot run more than one replica: every start runs `migration:run` without a lock, and socket.io has no adapter (Redis or similar) to share chat rooms between replicas. | One backend pod; the chart refuses `backend.replicas` above 1. | Open. Fix in the app: run migrations as a separate step, add a socket.io adapter. |
| **app** No health endpoint in the backend. | Probes can only check the port. | Open. |
| **app** CORS origins are hard-coded in `backend/src/main.ts` and `backend/src/chat/chat.gateway.ts`; `CORS_ALLOWED_ORIGINS` is ignored. | Only same-origin setups work (frontend and API on one host), which is what this template does. | Open. |
| **app** The SFU autoscaler only has a Scaleway provider (`sfuServer/cmd/controlplane/main.go` calls `scaleway.New` directly, issue #152). | Elsewhere, no worker VMs on demand. | Open. The chart's `sfu.mode=kubernetes` scales worker pods on CPU instead (the control plane spreads lives over the workers that register); removing a worker ends its lives, so scale-down waits 10 minutes. |
| **app** On first login the home page sometimes calls `/api/events` before the token is attached. | One 401 in the console; a reload fixes it. | Open, cosmetic. |
| **app** `dev-tools` in the app repository pins `minio/minio@sha256:14ce…`; that Docker Hub repository no longer exists. | The app's local dev setup cannot pull its storage image. | This template uses SeaweedFS instead. |
| **No transcoding.** The app (since `@88af2ed`) transcodes through Scaleway Queues and serverless ffmpeg jobs, or not at all; this template runs it with transcoding off (`TRANSCODING_QUEUE_PROVIDER` unset). | Videos play as uploaded: one quality, no adaptive streaming, and only mp4, mov, m4v and webm files are accepted. Lives recorded by the recorder are mp4. | By choice. The app's serverless transcoding is Scaleway-only, like the SFU autoscaler. |
| **app** The backend image runs as root and listens on the port given by `PORT`. | Pod security "restricted" is not possible yet. | Open. |

## Platform

| Issue | Effect |
|---|---|
| ingress-nginx is no longer maintained upstream (retirement announced by Kubernetes SIG Network, best-effort support ended in March 2026). The reference cluster still runs it. | The chart works with any ingress controller (`ingress.className`); it was tested with Traefik. Plan a move to another controller or to the Gateway API. |
| Talos's default CNI (Flannel) ignores NetworkPolicy. | `networkPolicy.enabled` does nothing there. Use `cni = "none"` in `infra/scaleway/cluster` and install Cilium or Calico. |
| The reference ingress-nginx runs with `hostNetwork`. | With an enforcing CNI, `networkPolicy.enabled` blocks all site traffic: the controller is seen as the node, not as a pod of its namespace. Use a controller behind a Service before turning policies on. |
| The reference cluster has one control plane node and no StorageClass. | No HA; the SFU control plane loses its state on restart (`persistence.enabled: false`). |
| The bundled Keycloak uses the application's database user (its own schema). | One backup covers both, but a compromised Keycloak could read application data. For separate credentials, run Keycloak yourself (`oidc.mode: external`). |
| **app** The live recorder keeps a recording on its local disk until it publishes it. | A restart during a live loses that recording. The chart gives it a volume (`recorder.persistence`); the reference cluster has no StorageClass, so there it does not survive a restart. |
| MinIO stopped publishing community images. | The Compose file uses SeaweedFS; any S3 service works. |

- **Staging and production share storage access.** Scaleway IAM scopes Object Storage to a project,
  not to a bucket. The per-environment storage keys are separate credentials (revocable and
  auditable separately) but each can read and write every bucket of the project, the other
  environment's included (confirmed on a real account, 2026-10-12). For real isolation, deploy
  one Scaleway project per environment.

## Not tested

- WebRTC media through on-demand Scaleway workers (`sfu.mode=scaleway`). Streaming was tested
  with Compose on one machine (ffmpeg WHIP publisher, browser viewer, 2026-10-12), not with OBS.
- `cluster/` and `sfu-support/` against a real Scaleway account. `datastores/` was applied on
  2026-10-12 (database, 8 buckets, IAM keys, idempotent second plan). `cluster/` stopped at the
  quota of a brand-new account (`DEV1-M` at 0): new accounts may need a quota increase first.
- A full recording on Kubernetes: `tests/live.sh` covers it on Compose; on the chart, the recorder's
  sign-in and video processing are tested separately (k3d has no SFU worker).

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

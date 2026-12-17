# Operations

## Images

This repository publishes seven images, built for amd64 and arm64 (each on a runner of that
architecture, no emulation) from the application's `main` (`.github/workflows/images.yml`,
[`versions.md`](versions.md)):
`ghcr.io/ochocast/ochocast-deploy/{ochocast-frontend,ochocast-backend,sfu-controlplane,sfu,live-recorder,ffmpeg-worker,transcript}`.
Each commit is tagged `sha-<12 characters>`; `contract-<N>`, the chart's default, is the newest one that
fits this template and passed its end-to-end test: an image whose scan fails still leaves the
others published under `sha-`, but `contract-<N>` waits until all seven pass. The vulnerability
database is downloaded once per run, from `mirror.gcr.io` or `ghcr.io`, retried, so a registry
hiccup does not fail the scans. They are the chart's defaults, so a plain install
needs no build, no registry of your own and no pull credentials, for the chart's pods as for the SFU
worker VMs of `sfu.mode=scaleway`. Check with `tests/images.sh`: it fails when an image is private or
missing for the chart's tag. A release tag is refused while it fails.

A newly published package is private. Once, an admin of the package (an organisation owner, or an
admin of this repository when the package inherits its access) makes each of the seven public: on
GitHub, organisation > Packages > `ochocast-deploy/<name>` > Package settings > Change visibility >
Public. Visibility is per package, and the organisation must allow public packages (organisation
settings > Packages). The last job of `images.yml`, "public", fails until then. A visibility change
applies to every published tag.

### Building your own

To run a modified application, or to keep images in a registry you control, build them and push them
there; set `image.registry` and `image.tag`, and `image.pullSecrets` (plus `SFU_REGISTRY_USERNAME` and
`SFU_REGISTRY_PASSWORD` in the `sfu-controlplane` Secret, for worker VMs) if the registry is private.
The chart expects `<registry>/<name>:<tag>` with these names:

```bash
REGISTRY=ghcr.io/your-org TAG=sha-$(git -C ochocast rev-parse --short=12 HEAD)
python3 ochocast-deploy/contract/check.py ochocast   # the commit fits this template
docker build -t $REGISTRY/ochocast-frontend:$TAG ochocast/frontend
docker build -t $REGISTRY/ochocast-backend:$TAG  ochocast/backend
docker build -t $REGISTRY/sfu-controlplane:$TAG  -f ochocast/sfuServer/Dockerfile.controlplane ochocast/sfuServer
docker build -t $REGISTRY/sfu:$TAG               -f ochocast/sfuServer/Dockerfile.sfu ochocast/sfuServer
docker build -t $REGISTRY/live-recorder:$TAG     ochocast/liveRecoder
docker build -t $REGISTRY/ffmpeg-worker:$TAG     -f ochocast/ffmpegServer/Dockerfile ochocast/ffmpegServer
docker build -t $REGISTRY/transcript:$TAG        -f ochocast/ffmpegServer/Dockerfile.transcript --target cpu ochocast/ffmpegServer
for i in ochocast-frontend ochocast-backend sfu-controlplane sfu live-recorder ffmpeg-worker transcript; do docker push $REGISTRY/$i:$TAG; done
```

The SFU worker image must be named `sfu`: worker VMs pull `<registry>/sfu:<tag>` at boot.

The application's own CI (`.github/workflows/main.yml` in the Ochocast repository) does not fit
as is. It pushes to three registry namespaces with other names (`backend-images/octocast-backend`,
without the "h", and `sfu-server/controlplane`), and it opens its promotion pull requests on
`ochocast/ops-architecture-lab`, not on your copy of this repository. If you reuse its images,
map them in the chart values:

```yaml
image:
  registry: rg.fr-par.scw.cloud
frontend:
  image: { repository: frontend-images/ochocast-frontend }
backend:
  image: { repository: backend-images/octocast-backend }
sfu:
  scaleway:
    image: { repository: sfu-server/controlplane }
    workerImage: { registry: rg.fr-par.scw.cloud/sfu-server }   # workers pull <registry>/sfu
```

## Secrets

The chart reads these Kubernetes Secrets. Those marked "generated" are created by the chart when
you leave their `existingSecret` empty; set them yourself under Argo CD or `helm template`.

| Secret (default name in examples) | Keys | Content |
|---|---|---|
| `ochocast-db` (external PostgreSQL only) | `password` | database user password |
| `<release>-postgresql` (bundled PostgreSQL, generated) | `password`, `postgresPassword`, `keycloakPassword` | application user, `postgres` superuser (backups), Keycloak's user (`postgresql.bundled.existingSecret`) |
| `ochocast-s3` | `accessKey`, `secretKey` | S3 key pair (also writes the database dumps) |
| `ochocast-oidc` (generated with the bundled Keycloak) | `clientSecret` | secret of the backend Keycloak client (`oidc.existingSecret`) |
| `ochocast-keycloak` (bundled Keycloak, generated) | `adminPassword` | user `admin` (`oidc.bundled.existingSecret`) |
| `ochocast-keycloak-db` (Keycloak in an external database) | `password` | Keycloak's database user (`oidc.bundled.database.existingSecret`) |
| `ochocast-smtp` (optional) | `user`, `password` | SMTP login for Keycloak's e-mails (`oidc.bundled.smtp.existingSecret`) |
| `sfu-control-token` (generated unless `sfu.mode=external`) | `token` | `SFU_CONTROL_TOKEN`, shared by the control plane, its workers, the backend and the recorder (`sfu.controlToken.existingSecret`) |
| `recording-shared-secret` (recording on; generated unless you run the recorder yourself) | `secret` | `RECORDING_SHARED_SECRET`, shared by the backend and the recorder, copied to each worker VM with `sfu.mode=scaleway` (`recorder.sharedSecret.existingSecret`) |
| `sfu-webhook-secret` (recording on; generated unless `sfu.mode=external`) | `secret` | `SFU_WEBHOOK_SECRET`, shared by the backend and the SFU workers, copied to each worker VM with `sfu.mode=scaleway` (`sfu.webhookSecret.existingSecret`) |
| TURN credentials (`sfu.turn.urls` set) | `username`, `password` | the TURN relay's user and password, given to the SFU workers (`sfu.turn.existingSecret`, keys `usernameKey`, `passwordKey`) |
| redis URL (`redis.mode=external` only) | `url` | `redis://[:password@]host:6379` (`redis.external.existingSecret`) |
| `<release>-transcoding` (transcoding on, generated) | `dispatchSecret`, `callbackSecret`, `accessKey`, `secretKey` | the two job secrets (32+ characters) shared by the backend and the FFmpeg workers, and the bundled queue's key pair: with an external queue, only the two job secrets (`transcoding.existingSecret`) |
| `ochocast-queue` (`transcoding.queue.mode=external` only) | `accessKey`, `secretKey` | key pair the backend sends jobs with, to both queues; also the relays' when `ochocast-queue-relay` is not given (`transcoding.queue.external.existingSecret`; `infra/scaleway/queues` output `backend_keys`: send only) |
| `ochocast-queue-relay` (external queue, optional) | `accessKey`, `secretKey` | key pair the relays next to the FFmpeg workers receive and delete jobs with (`transcoding.queue.external.relayExistingSecret`; `infra/scaleway/queues` output `relay_keys`: receive only) |
| `<release>-transcription` (subtitles on, generated) | `apiKey`, `controlToken` | `TRANSCRIPT_API_KEY` (backend to Whisper worker) and `WORKER_CONTROL_TOKEN` (backend to its controller), 32+ characters (`transcription.existingSecret`) |
| `<release>-internal-tls` (bundled queue or subtitles on, generated) | `tls.crt`, `tls.key`, `ca.crt` | the internal HTTPS certificate (`internalTLS.existingSecret`, below; `infra/scaleway` has cert-manager write `ochocast-internal-tls`) |
| `sfu-controlplane` (`sfu.mode=scaleway` only) | `SCW_ACCESS_KEY`, `SCW_SECRET_KEY`, `SCW_DEFAULT_PROJECT_ID`, `TURN_SERVER`, `TURN_USERNAME`, `TURN_PASSWORD`, optional `SFU_REGISTRY_USERNAME`, `SFU_REGISTRY_PASSWORD` | all but the registry pair are outputs of `infra/scaleway/sfu-support`: a key limited to Instances in the SFU project |

Create them however you like: `kubectl create secret`, Sealed Secrets (used by
`infra/scaleway/gitops`: [its README](../infra/scaleway/README.md), step 8, seals every one from the
Terraform outputs), SOPS, External Secrets. With Sealed Secrets:

```bash
kubectl create secret generic ochocast-s3 -n production \
  --from-literal=accessKey=... --from-literal=secretKey=... --dry-run=client -o yaml \
  | kubeseal --format yaml > infra/scaleway/gitops/environments/production/sealed/ochocast-s3.yaml
```

Sealed Secrets only decrypt in the cluster whose key sealed them: back that key up
(`infra/scaleway/platform/install.sh` prints the command) or you cannot restore the cluster.

## Internal TLS

The application refuses plain HTTP for its queue and its transcription worker in production. The
chart puts them behind HTTPS (a ghostunnel sidecar) with a private CA it generates and keeps across
upgrades; the backend, the relays and the recovery job trust that CA. Under Argo CD or
`helm template` the chart cannot keep it: give your own, for example with cert-manager:

```yaml
apiVersion: cert-manager.io/v1
kind: Issuer
metadata: { name: ochocast-internal-selfsigned, namespace: production }
spec: { selfSigned: {} }
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: { name: ochocast-internal-ca, namespace: production }
spec:
  isCA: true
  commonName: ochocast-internal-ca
  secretName: ochocast-internal-ca
  privateKey: { algorithm: ECDSA, size: 256 }
  issuerRef: { name: ochocast-internal-selfsigned, kind: Issuer }
---
apiVersion: cert-manager.io/v1
kind: Issuer
metadata: { name: ochocast-internal, namespace: production }
spec: { ca: { secretName: ochocast-internal-ca } }
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: { name: ochocast-internal-tls, namespace: production }
spec:
  secretName: ochocast-internal-tls     # internalTLS.existingSecret
  issuerRef: { name: ochocast-internal, kind: Issuer }
  dnsNames:                             # names of the Services helm template prints
    - <release>-queue
    - <release>-transcript
    - <release>-transcript-control
```

cert-manager writes `ca.crt` next to `tls.crt` and `tls.key`, as the chart expects. `infra/scaleway`
does the same with one CA for the cluster (a `ClusterIssuer` named `ochocast-internal`,
`platform/internal-ca.yaml`) and a Certificate per environment (`gitops/environments/<env>/sealed/internal-tls.yaml`).
Give the certificate a long life (the chart's own lasts ten years): the TLS sidecars read it when
they start. Use the service
names `helm template` prints (`kind: Service`); the release's namespace forms
(`<name>.<namespace>.svc`) are not needed, the pods call the short names.

## Transcoding and subtitles

- Jobs waiting in a queue: `kubectl logs deploy/<release>-ffmpeg-transcode -c relay` (and
  `-ffmpeg-merge`, `-ffmpeg-render`). A job that keeps failing ends in the dead-letter queue
  (`transcode-dead`, `merge-dead`, `render-dead`; with `infra/scaleway/queues`,
  `ochocast-<env>-<transcode|merge|render>-dead`), which
  the alert `OchocastJobsDeadLettered` reports (Monitoring, below).
- Job pacing (`transcoding.jobs`) is checked against the queue: a claimed job is its worker's for
  `leaseSeconds` (3600), the queue hides a delivered message for `queue.visibilityTimeoutSeconds`
  (3900, at least the lease + 60), and the backend sends again a job nobody claimed only after
  `redispatchAfterSeconds`, above `maxReceiveCount` x the visibility timeout (by default
  (5 + 1) x 3900 = 23400 s). Sooner, a job merely late in the queue would be sent twice. With an
  external queue, set `transcoding.queue.external.maxReceiveCount` to its redrive policy's. A
  backlog longer than that delay still gets one extra message per job: the worker that receives
  the second one finds the job done or running and drops it.
- Run a subtitle batch now instead of waiting for the night: the backend only runs it on
  `transcription.schedule`, so set a schedule a few minutes ahead (`tests/media.sh` uses every
  minute, `--set-string transcription.schedule='* * * * *'`), then set it back. The backend starts
  the worker, stops it after the batch, and the recovery job stops it if the backend died
  meanwhile. Scaling the worker by hand (`kubectl scale`) runs no batch, and nothing stops it
  afterwards: they only stop a worker the backend started.
- With Argo CD, the worker's replica count changes between 0 and 1 outside Git: add
  `ignoreDifferences` for it (`infra/scaleway/gitops/applications.yaml` does).
- Scale-to-zero of the FFmpeg workers (`transcoding.scaleToZero.enabled`, off by default, on in
  the reference GitOps environments). The controller `<release>-ffmpeg-scaler`
  (`files/ffmpeg-scaler.py`) reads each queue's depth every `pollSeconds` (15). A job waiting or
  in flight starts its worker at `transcoding.<worker|merge|render>.replicas`. A queue empty for
  `cooldownSeconds` in a row (600) stops it. A failed reading changes nothing. What to know:
  - The first job after an idle period waits for a worker to start. Measured on Scaleway
    (2026-12-17, Scaleway Queues, image already on the node): a 30 s upload was playable 42.9 s
    after it finished, against 15 to 23 s with a worker running. About 12 s to notice the job
    (`pollSeconds`), 3 s to start the pod, 9 s for the relay to start, then the job. A node
    without the image adds its pull (136 MB). Lower `pollSeconds` for a quicker start.
  - The chart no longer renders the workers' replicas: `helm upgrade` and Argo CD leave the
    controller's count (Argo CD needs the `ignoreDifferences` of
    `infra/scaleway/gitops/applications.yaml`). The first upgrade that turns it on sets each worker
    to 1, and the controller stops the idle ones after the cooldown.
  - Remaining race: if a relay takes a message between the controller's last reading and the
    scale-down, its pod stops after 60 s and the job comes back after
    `queue.visibilityTimeoutSeconds` (65 min), counting one attempt. The cooldown, which counts
    jobs in flight, makes it rare. Not yet handled: a relay that gives its message back on SIGTERM.
  - It uses the relays' queue key (`GetQueueAttributes`, allowed with Scaleway's receive
    permission). It serves the queue depth metrics while no relay runs, so `OchocastJobsDeadLettered`
    keeps working; `OchocastScalerCannotScale` reports a controller that cannot change the scale.
    Scale a worker by hand meanwhile: `kubectl scale deploy/<release>-ffmpeg-transcode --replicas=1`
    (the controller stops it again once its queue has been empty for the cooldown).
- After restoring a database or moving data, rebuild the search index:
  `kubectl exec deploy/<release>-backend -- node dist/search/reindex.cli.js`.

## First start and upgrades

- On an **empty database**, the backend's `db-migrate` step runs the application's migrations, each
  in its own transaction and recorded as TypeORM records them, so the schema is the one production
  has. Two migrations run right after the one they depend on instead of in timestamp order (known
  issues; the list is `RUN_AFTER` in `files/db-replay.js`). Then it creates the tables and columns
  the entities use that no migration creates (known issues), and logs the other differences with the
  entities without changing them. If a migration fails, or a listed one no longer exists, the start
  stops with its name: nothing else builds the schema. It skips that step afterwards.
- A database first started by an older version of this template (schema built from the entities,
  migrations marked as applied) gets what only migrations create, once, at its next start:
  `db-search-schema.js` and `db-repair.js` log each object they add. Rows that break a unique index
  it adds are kept and reported (`db-repair: WARNING`), and the index is not created.
- Content search needs the PostgreSQL extension `unaccent`. The application's user creates it when it
  owns the database, or has `CREATE` on it (PostgreSQL 13 or later, with the contrib modules). If not,
  the first start stops with `permission denied to create extension "unaccent"` (from
  `db-replay: migration AddContentSearch... failed` on an empty database, from `db-search-schema` on one
  an older version built): run `CREATE EXTENSION unaccent` as an administrator **in the application's
  database**, and the next start finishes (Kubernetes retries by itself). Compose is not concerned: its
  user is a superuser.
- On **every rollout**, `db-migrate` applies pending migrations before the new backend pods start,
  under a PostgreSQL advisory lock: with several replicas, one migrates and the others wait.
- Upgrade with `helm upgrade --reset-then-reuse-values` ([upgrading](upgrading.md)).
- Existing databases (for example the original Ochocast production) are untouched by the bootstrap:
  it only builds a schema when the database has no table at all. With any recorded migration it does
  nothing.
- A database holding tables but **no recorded migration is refused**: the backend does not start and
  `db-migrate` logs `db-bootstrap: refusing to initialise this database`. Building the schema over
  existing tables could destroy data. Restore the `migrations` table from a backup, or use an empty
  database. Any error while checking stops the same way, and the next start tries again.
- A first start killed halfway leaves the table `ochocast_bootstrap`: the next start runs the
  migrations not recorded yet, in the same order, and removes it. If no migration is recorded and any
  other table holds rows by then (a restore, for example), or cannot be read, it is refused the same
  way.

## Administrators

The application's administrators (site configuration, deleting any video, search over every
video) are the users whose row in `user_entity` has `role = 'admin'`; the backend creates every
user as `user` at the first sign-in. List their e-mail addresses in `admins` (Compose:
`ADMIN_EMAILS`): a CronJob of the release (`<release>-admins`, every 5 minutes, Compose: the
`admins` service) runs `files/admins.sql` as the application's database user and promotes those
that have signed in. It compares the addresses without case, only promotes, and touches no other
row: to remove an administrator, take the address out of the list, then
`UPDATE user_entity SET role = 'user' WHERE email = '...'`.

## Moving existing data

The databases are small: almost all the volume is video in the media bucket. Copy the buckets
first, since that is the long part.

```bash
pg_dump --no-owner --no-acl "$OLD_DSN" | psql "$NEW_DSN"      # restore into the new empty database
rclone sync old-s3:prod-media new-s3:example-production-media  # once per bucket
```

Restore the dump before the first backend start, so the bootstrap sees an initialised database.
Keycloak users live in Keycloak's database: with the bundled Keycloak, the database `keycloak` of the
bundled server (chart 0.3 and later: dump it too, or use `pg_dumpall`) or the schema `keycloak` of
the application database (chart 0.2, carried by the dump above). From a separate Keycloak, export the realm with users
(`kc.sh export --file realm.json --realm <realm> --users realm_file`) on the old server and import it on the new one.

## Rotating secrets

Change the value in the Secret (or its sealed version), then restart what reads it:

| Secret | Restart |
|---|---|
| SFU control token | `kubectl rollout restart deploy/<release>-sfu-controlplane deploy/<release>-backend deploy/<release>-recorder statefulset/<release>-sfu-worker` (workers drain first; with `sfu.mode=scaleway`, new worker VMs get the new token, running ones keep the old one until they are replaced) |
| Recording secret | `kubectl rollout restart deploy/<release>-backend deploy/<release>-recorder`, between lives: a recording in progress cannot upload with the old value. With `sfu.mode=scaleway`, also `deploy/<release>-sfu-controlplane`; running worker VMs keep the old value until they are replaced |
| SFU webhook secret | `kubectl rollout restart deploy/<release>-backend statefulset/<release>-sfu-worker` (workers drain first; with `sfu.mode=scaleway`, `deploy/<release>-sfu-controlplane`, and running worker VMs keep the old value) |
| S3 key | backend (the next backup job reads it by itself) |
| Keycloak client secret | change it in the admin console first (client `nest-back` > Credentials), then the Secret, then restart the backend |
| Database passwords | `ALTER ROLE ... PASSWORD` first, then the Secret, then restart backend (application user) or Keycloak (its user) |

## Disk for recordings

The recorder writes each live to `recorder.persistence` (20 GiB by default; about 2 GB per hour of
live at 4.5 Mbit/s), and keeps a file until the backend accepts it. Files whose upload failed are
deleted after 24 hours.

Each backend pod receives a segment on a scratch disk, then streams it to S3 and deletes it. It is an
`emptyDir` on the node, limited by `backend.recordingUploadSizeLimit` (20 GiB), because the root
filesystem is read-only and `/tmp` is not the place for 8 GB. A segment can reach 8 GB, and Kubernetes
evicts a pod past its limit: raise it if many long lives end at the same time, and check that the
nodes have that much free disk. To have the scheduler count it, add an `ephemeral-storage` request to
`backend.resources`.

## Backups

| What | How |
|---|---|
| PostgreSQL, bundled | every night (`postgresql.bundled.backup.schedule`), `pg_dumpall` of the server (application, Keycloak, roles) gzipped to `s3://<backups bucket>/postgresql/`, kept `retentionDays`. Alerts `OchocastBackupFailed` and `OchocastBackupLate`. |
| PostgreSQL, external | your database service's backups (the Scaleway module keeps 14 daily backups). |
| S3 | bucket versioning, or `rclone sync` to a second provider |
| Keycloak | bundled: inside the PostgreSQL backup (its own database); otherwise its database, or a realm export |
| Sealed Secrets key, Terraform state | encrypted, outside Git |

A dump that fails or comes out empty publishes nothing and keeps the older backups. In the chart the
Job fails before its upload and clean-up start (alert `OchocastBackupFailed`). Compose logs
`backup FAILED`, removes old dumps only after a successful one, and tries again a day later.

Both write the dump and its compressed copy in a private folder of the backup volume first, so allow
space for both at once. If you override `podSecurityContext.fsGroup` in the chart, keep a group shared
by the dump and upload containers: the finished file is only readable by its owner and that group.
A dump killed outright (SIGKILL, out of memory, or `docker compose stop` during a dump) leaves that
private folder, `.dump.*`, with a plain-text dump in it: the next dump removes it first.

Take one now (before an upgrade, for example):

```bash
kubectl -n ochocast create job --from=cronjob/ochocast-postgresql-backup backup-$(date +%s)
```

### Restoring the bundled database

```bash
# 1. Stop what writes to the database.
kubectl -n ochocast scale deploy/ochocast-backend deploy/ochocast-keycloak --replicas=0
# 2. Fetch the dump (any S3 client; here rclone with the release's key).
rclone copy s3:<backups bucket>/postgresql/ochocast-<date>.sql.gz .
# 3. Load it: the dump drops and recreates every database and role it contains.
gunzip -c ochocast-<date>.sql.gz | kubectl -n ochocast exec -i statefulset/ochocast-postgresql -- psql -U postgres
# 4. Start again (your replica counts).
kubectl -n ochocast scale deploy/ochocast-backend deploy/ochocast-keycloak --replicas=2
```

`tests/k3d.sh` restores the night's dump on an empty server and counts the videos and Keycloak
users, on every CI run. Do the same on your own instance once, then after each major upgrade.
`tests/backup.sh` injects dump, compression and publishing failures into the rendered chart and
Compose commands, with synthetic data.

## Monitoring

With the Prometheus Operator (kube-prometheus-stack), `metrics.serviceMonitor.enabled` scrapes
Keycloak and, in `scaleway` mode, the SFU control plane's autoscaler; `metrics.prometheusRule.enabled`
adds these alerts:

| Alert | Fires when |
|---|---|
| `OchocastComponentDown` (critical) | a Deployment or StatefulSet of the release that should run (desired replicas above 0) has no ready pod for 5 minutes; the transcription server, at 0 between batches, does not count |
| `OchocastPodRestarting` | a pod restarts more than 3 times in 30 minutes |
| `OchocastVolumeFilling` | a volume of the release is more than 85% full |
| `OchocastBackupFailed` | a database backup job failed |
| `OchocastBackupLate` (critical) | no successful backup for 26 hours |
| `OchocastSFUAtCapacity` | the SFU workers stayed at `maxReplicas` for 15 minutes |
| `OchocastJobsDeadLettered` | transcoding on: a transcode, merge or montage job reached its dead-letter queue (it failed `maxReceiveCount` times) |
| `OchocastQueueRelayErrors` | transcoding on: a queue relay failed more than 3 receive or acknowledge calls in 15 minutes |
| `OchocastQueueDepthUnknown` | transcoding on: the relays could not read the queue depths for 30 minutes |
| `OchocastMetricsMissing` | with `metrics.serviceMonitor.enabled`: Prometheus collected nothing for 15 minutes from one of the chart's monitors (label `source`: `keycloak`, `sfu-controlplane` or `queue-relay`). Usually Prometheus does not select it, and the alerts built on it cannot fire |

With transcoding, `metrics.serviceMonitor.enabled` also adds a PodMonitor for the queue relays
(port `relay-metrics`, 9100): `ochocast_relay_messages_total{result=done|refused|retried}`,
`ochocast_relay_errors_total{stage}`, and `ochocast_queue_messages` /
`ochocast_queue_messages_in_flight` with `kind="main"` or `kind="dead_letter"`, read with
`GetQueueAttributes` at most every 30 seconds. The bundled queue's dead-letter queues are watched
by default; for an external queue give `transcoding.queue.external.transcodeDeadLetterQueueUrl`,
`mergeDeadLetterQueueUrl` and `renderDeadLetterQueueUrl` (its key then needs `GetQueueAttributes` on
them). After fixing the cause of an alert on dead-lettered jobs, empty the dead-letter queue: the
backend sends the transcoding jobs again by itself (`transcoding.jobs`), organizers restart failed
merges, and creators save a failed montage again.

Prometheus must select the chart's ServiceMonitors, PodMonitor and PrometheusRule. The platform's
`infra/scaleway/platform/monitoring-values.yaml` makes it select every one, whatever its labels;
with another kube-prometheus-stack, set the same `*SelectorNilUsesHelmValues: false` or give the
labels your Prometheus selects in `metrics.serviceMonitor.labels`. `OchocastMetricsMissing` fires
when a monitor yields nothing.

Alerts must reach a person. `infra/scaleway/platform/install.sh` with `MONITORING=1` asks for
`ALERT_SLACK_WEBHOOK_URL` (an incoming webhook in the Slack format: Slack, Mattermost, Rocket.Chat,
Discord's `.../slack` URL), and refuses to install without it unless `ALERT_ROUTING=none`. Every
alert goes there, then its resolution. Set `ALERT_HEARTBEAT_URL` too: a dead man's switch
(Healthchecks.io, Cronitor...) that Alertmanager calls every 5 minutes with the always-firing
`Watchdog` alert, and that warns you on its own when the calls stop, so a dead Prometheus or
Alertmanager does not go unnoticed. Configure that check for a ping every 5 minutes with 10 minutes
of grace. Both URLs live in the Secret `monitoring/alertmanager-receivers` (keys `slack-webhook-url`,
`heartbeat-url`), which Alertmanager reads at each send: to change one, run `install.sh` again or
edit the Secret. For e-mail, PagerDuty or another receiver, add it to the values that
`platform/alerting-values.sh` prints. Check delivery after any change with the test alert that
`install.sh` prints at the end.

Each pod also logs to stdout: ship them with your cluster's log collector (Loki, Elastic, your
cloud's).

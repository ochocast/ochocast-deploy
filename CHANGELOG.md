# Changelog

Chart versions (`charts/ochocast/Chart.yaml`). Upgrade notes: [`docs/upgrading.md`](docs/upgrading.md).

## Unreleased

- `infra/scaleway`, first run on real Scaleway (Talos v1.11.5, Kubernetes 1.34.0). Fixed:
  - **Flannel used the nodes' public IPs for VXLAN**, which the security groups drop: pods on
    different nodes could not reach each other, DNS included, so the CSI driver could not reach the
    Scaleway API and no volume was created. `cluster/` now passes Flannel
    `--iface-can-reach=<first address of private_network_cidr>`, so the overlay uses the private
    network. **Existing clusters**: re-applying the Talos config does not update Flannel's manifest;
    add the same argument to the `kube-flannel` DaemonSet in `kube-system`.
  - Talos enforces Pod Security "baseline": Traefik (`hostNetwork`) was refused. `platform/install.sh`
    labels `traefik`, `scaleway-csi` and `monitoring` privileged before installing; other namespaces
    stay at baseline.
  - The Sealed Secrets Helm repository moved to `https://bitnami.github.io/sealed-secrets` (the old
    URL returns 404). Same chart version.
  - node-exporter and Traefik's metrics both bound port 9100 on the host: node-exporter now listens on
    9101.
  - Grafana's volume attaches to one node at a time, so a rolling update waited forever:
    `deploymentStrategy: Recreate`. On an existing install, Helm's server-side apply refuses that
    change; patch the Deployment once with
    `{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null}}}`.
  - **etcd advertised the nodes' public IPs for peer traffic**, which the security groups drop: the
    second control plane stayed a learner, the third never joined, and **etcd ran on a single member**
    (losing that node lost the cluster). `cluster/` now sets `cluster.etcd.advertisedSubnets` to
    `private_network_cidr`. **Existing clusters**: the setting applies without a reboot, but members
    that already joined keep their old peer URL; reset each control plane's EPHEMERAL one at a time
    (`talosctl reset --system-labels-to-wipe EPHEMERAL --reboot`), the bootstrap node last and only
    once etcd has three voters.
  - **The extra block volumes were never used**: Talos kept EPHEMERAL (`/var`: images, pod data,
    etcd) on the 10 GB system disk, about 5 GB usable per node, and pods were evicted under disk
    pressure. `cluster/` adds a `VolumeConfig` per node that puts EPHEMERAL on its extra volume,
    selected by its Scaleway volume ID (`/dev/disk/by-id/scsi-0SCW_sbs_volume-<id>`) so it cannot
    pick a volume the CSI driver attached. **Existing clusters**: takes effect when EPHEMERAL is
    reset (same procedure as above, workers included).
  - Servers ignore changes to `additional_volume_ids`: the CSI driver attaches PersistentVolumes to
    them, and the next apply would have detached Prometheus' and Grafana's volumes.
  - `sfu-support`: the TURN server defaults to `DEV1-S`. `STARDUST1-S` is often out of stock in
    fr-par-1 and limited to one per project by default, so staging and production could not both apply.

- The `images` workflow's `e2e` job pulls each image's linux/amd64 manifest by digest. Pulled by
  its tag (a two-platform index with attestations), the image never reached the k3d nodes with
  Docker's containerd image store: `k3d image import` reported success and the pods stayed in
  `ImagePullBackOff` until the install timed out. `tests/k3d.sh` and `tests/media.sh` now check that
  the node holds every imported image, and stop with k3d's output when it does not.

## 0.7.0

- `ingress.tls.terminatedUpstream`: TLS ended by a load balancer, CDN or tunnel in front of the
  ingress (AWS ALB, Google Cloud load balancer, Cloudflare...). Public URLs stay https and every
  feature works, transcoding and Scaleway recording included; the Ingresses get no certificate.
  Before, such a setup sent http URLs to browsers and the backend refused to start with transcoding.
- `sfu.turn.bundled`: a coturn relay in the cluster for `sfu.mode=kubernetes`, on the node's
  network like the workers, user and password generated, relaying only to public addresses unless
  `allowedPeerIPs` opens a private range. `tests/k3d.sh` allocates relays through it and checks it
  refuses to relay into the cluster network.
- `media-e2e` runs twice: TLS ended by the ingress, and by a proxy in front of it.
- Video montages (the application's video editor): a third FFmpeg worker in `render` mode
  (`transcoding.render`, on by default with transcoding) behind its own queue, so a long render never
  delays uploads or merges. It renders montages (cuts, texts) to HLS and runs the silence analysis
  that proposes cuts. The bundled queue, Compose (`media.yml`), on-premises and `infra/scaleway/queues`
  get a `render` queue with its dead-letter queue; the backend gets `VIDEO_EDIT_RENDER_*`, paced on
  the queue like merges (`transcoding.jobs.renderMaxAttempts`). **External queues**: set
  `transcoding.queue.external.renderQueueUrl` (or `transcoding.render.enabled=false`), see
  [`docs/upgrading.md`](docs/upgrading.md#from-chart-06-to-07). `tests/media.sh` analyses a video,
  renders a montage of it and plays the result.
- `contract/check.py` finds settings read through a helper defined in the same file
  (`const seconds = (name) => Number(process.env[name])`), whatever its name: four render settings
  were missed before.
- `contract/check.py` also reads the frontend's code (`frontend/src`, `getEnv('REACT_APP_...')`),
  not only `frontend/env.sh`: a setting the code reads but `env.sh` does not pass was not seen
  (`REACT_APP_WS_URL`, which falls back to the API URL).
- `contract/ochocast-app-workflow.yml`: both checkouts with `persist-credentials: false` (no token
  left where the template's script runs), `actions/checkout` on Node 24.

## 0.6.0

Every feature of the application works from an empty database, on every path: the chart, Compose,
on-premises and the Scaleway reference. `appVersion` stays `contract-1`. Upgrade notes:
[`docs/upgrading.md`](docs/upgrading.md#from-chart-05-to-06).

Fresh installs
- An empty database is built by replaying the application's migrations (`files/db-replay.js`), each
  recorded as `migration:run` records it, two known out-of-order ones moved after the migration they
  depend on (`RUN_AFTER`). Before, the schema came from the entities and every object only a migration
  creates was missing: nightly subtitles crashed on the missing `transcription_runtime` table, and
  some indexes were absent. Tables and columns the entities declare but no migration creates (the
  video tags join table) are added after the replay; other differences are logged.
- Installs made the old way are repaired at the next rollout (`files/db-repair.js`), data untouched.
- `tests/bootstrap.sh` checks every object any migration creates (read from the image) exists.

Every feature everywhere
- Compose: `media.yml` add-on with the queue, transcoding and merge workers, relays and the Whisper
  worker, over HTTPS (Caddy's internal CA on localhost, Let's Encrypt on a server).
- Scaleway reference: `infra/scaleway/queues` (Scaleway Queues with dead-letter queues, send-only and
  receive-only keys); both GitOps environments run transcoding, merges and subtitles with an internal
  certificate from cert-manager; worker nodes sized for the media workers (`DEV1-XL`, 100 GB);
  optional DNS records.
- `sfu.turn`: a TURN relay for the SFU in both modes, and in Compose.
- `admins`: e-mail addresses promoted to administrator after their first sign-in (chart, Compose,
  on-premises).

Jobs
- The backend's job pacing is set by the chart and checked against the queue: a job still waiting in
  the queue is no longer sent twice (the application's default re-sent it after 2 h, the queue keeps
  a message up to 5 x 65 min).
- The relays expose queue and dead-letter queue depths for Prometheus; alerts on failed jobs.
- `transcoding.enabled` without ingress TLS is refused (the backend crashed at start).
- The bundled queue becomes ready: its probe goes through its TLS sidecar (ElasticMQ listens only
  inside its pod, so the relays found no endpoint).
- The subtitle worker is a StatefulSet that creates its model volume with its first pod: with the
  worker at 0 pods, `helm install --wait` never finished on storage that binds at first use (k3s,
  most CSI drivers). Its controller scales `statefulsets/scale`.

Tests
- `tests/media.sh` (CI `media-e2e`, and `images.yml` before promotion): transcoding, merges,
  subtitles and search over HTTPS from an empty database, with and without network policies.

Images and contract
- `images.yml` builds each platform on its own runner (no emulation), downloads the vulnerability
  database once with fallbacks, and publishes each image that passes its scan; `contract-1` still
  moves only when all seven pass and the end-to-end test does.
- `contract/check.py` finds settings read through any helper call or `ConfigService`.

## 0.5.0

Follows the application instead of pinning it, and runs every feature of the application on any
cluster. `appVersion` is `contract-1`. Upgrade notes: [`docs/upgrading.md`](docs/upgrading.md).

Data safety
- The empty-database bootstrap now reads the database itself. Before, any failure of its check (a
  connection error, a change in TypeORM's output) ran `schema:sync` on the database and marked pending
  migrations as applied, even with data in it. A database holding tables but no recorded migration is
  now refused, with a message saying why, and so is an interrupted first start whose tables hold rows
  ([operations](docs/operations.md#first-start-and-upgrades)).
- A dump that fails or comes out empty no longer counts as a backup: nothing is published and older
  backups are kept, in the chart and in Compose. Before, a failed `pg_dumpall` could be uploaded as a
  success while older backups kept expiring. The backup job needs room for the dump and its compressed
  copy at once. What a killed dump leaves behind is removed before the next one.

Versions
- Infrastructure contract (`contract/ochocast.toml`, `contract/check.py`): every setting, image and
  PostgreSQL extension of the application, and what provides it. The application is checked against
  it on each of its pull requests (`contract/ochocast-app-workflow.yml`) and here in CI.
- `.github/workflows/images.yml` builds each commit of the application's `main` as `sha-<commit>`,
  runs the k3d test with it, and moves `contract-1` (the chart's default) to it. Seven images:
  `ffmpeg-worker` and `transcript` are new.
- CI, `infra/onprem/deploy.sh` and the GitOps staging environment follow the application's `main`;
  `deploy.sh` stops when the application does not fit the contract.

Features
- Transcoding and recording merges (`transcoding.enabled`): FFmpeg workers fed by a queue, through
  a relay sidecar. The queue is bundled (ElasticMQ) or yours (Scaleway Queues, AWS SQS).
- Nightly subtitles (`transcription.enabled`): a Whisper worker scaled from 0 to 1 for the batch by
  a controller limited to that Deployment, and a recovery CronJob.
- Internal HTTPS for the queue and the transcription worker, with a generated CA
  (`internalTLS.existingSecret` for your own); the pods that call them trust it, next to `trustedCA`.

Fixes
- Installs from an empty database have the content search tables (`db-search-schema.js`, chart and
  Compose): the bootstrap marked `AddContentSearch` as applied without creating them. They are
  created all at once: a start killed halfway no longer leaves them without their index.

## 0.4.0

Follows the application's new recording flow. Needs `ochocast/ochocast@fd9edca` (ochocast/ochocast#179)
or later; `appVersion` is `1c9aeec`, the application's `main` on 2026-11-23.
Upgrade notes: [`docs/upgrading.md`](docs/upgrading.md).

Recording
- Armed tracks record by themselves: SFU workers tell the backend when a live starts and stops
  (`BACKEND_URL`, `SFU_WEBHOOK_SECRET`). Recordings become segments for the organizer.
- The backend signs its calls to the recorder, and the recorder authenticates its uploads, with
  `RECORDING_SHARED_SECRET`. The recorder no longer signs in to Keycloak: no `recorder` user and no
  password grant in new realms.
- Both secrets are generated, or given by `recorder.sharedSecret.existingSecret` and
  `sfu.webhookSecret.existingSecret`.
- `sfu.mode=kubernetes` keeps one shared recorder. `sfu.mode=scaleway` runs a recorder on each worker
  VM: no recorder pod, and the control plane gets `SFU_RECORDER_IMAGE_TAG`. `infra/scaleway/sfu-support`
  opens the recorder port to the cluster nodes, and network policies allow it.
- Worker VMs upload segments through a route of their own, taking 8 GB on ingress-nginx.

Fixes
- Recordings are written on the recorder's volume (`TMPDIR`): they were going to an `emptyDir`, and
  the volume was unused. The recorder gets the time to finish its uploads when it stops.
- Segments reach each backend pod on a scratch disk with a size limit
  (`backend.recordingUploadSizeLimit`), instead of an unlimited `/tmp`.
- Compose gives OBS a public WHIP URL when a live room is reopened (`SFU_CONTROL_PLANE_URL`).

Install
- The install steps check out the application commit the template is tested with (`appVersion`),
  and `compose/gen-secrets.sh` warns when the checkout is at another commit. They cloned the
  application's latest commit, which could need settings the template does not give.
- `tests/images.sh` checks anyone can pull the five default images for `appVersion` (amd64 and arm64).
  `images.yml` ends with it, so a private package fails the run, and a release tag is refused until
  it passes. The packages were private: an admin makes them public once (`docs/operations.md`).

Tests
- `tests/live.sh` and `tests/k3d.sh` arm a track and check the segment reaches the organizer and
  plays; `tests/k3d.sh` also with network policies on. `tests/chart.sh` covers the settings of both
  modes and the refused combinations.

## 0.3.0

Production hardening. Needs the application at `ochocast/ochocast@65eddd5` or later.

Security
- The SFU control plane's internal API is closed: worker registration, room creation, room keys,
  recorder discovery and metrics require `SFU_CONTROL_TOKEN` (generated by the chart), and the SFU
  host only routes what streamers and viewers use. Before, anyone could register a worker (and
  receive or redirect lives), or read the stream key of any track.
- Speakers get their stream key from the backend, which checks they are a speaker of the track or
  the event's creator.
- The chat takes each author from the Keycloak token of the connection; deleting a message or
  running a poll is checked on the server.
- Every pod runs as a non-root user (except the frontend's nginx, with four capabilities), with no
  privilege escalation, all other capabilities dropped, RuntimeDefault seccomp, read-only root
  filesystems where the image allows it, and no Kubernetes API token.
- Self sign-up is off by default; password policy; SMTP settings for password reset.
- The bundled PostgreSQL has a superuser apart from the application's user, and the bundled
  Keycloak its own database and user.
- Network policies only let the components that call outside services leave the cluster.
- Images are signed (Sigstore), carry an SBOM and build provenance, and are scanned by Trivy.

Reliability
- Several backend replicas (chat shared through Redis, `redis.mode`), migrations run once per
  rollout under a database lock, `/api/health` probes, rolling updates without a gap.
- A Keycloak cluster (`oidc.bundled.replicas`), PodDisruptionBudgets and topology spread for every
  replicated component.
- SFU workers drain: a worker being removed takes no new lives and waits for its current ones.
- Nightly dumps of the bundled PostgreSQL to S3, restored on every CI run.
- ServiceMonitors and alert rules (`metrics.*`).

Reference infrastructure
- Traefik replaces the retired ingress-nginx; metrics-server, the Scaleway CSI driver (persistent
  volumes) and kube-prometheus-stack join the platform.
- Terraform state in S3, three control plane nodes, two workers and a highly available database by
  default; a Keycloak database per environment.
- Production follows its own branch in Argo CD: it changes only when staging's version is promoted.

## 0.2.0

On-premises deployment (`infra/onprem/`): k3s, private CA, SeaweedFS, SFU workers in the cluster
autoscaled on CPU (`sfu.mode=kubernetes`), frontend autoscaling, public port, trusted CA.

## 0.1.0

First version: Docker Compose, the Helm chart (bundled or external PostgreSQL and Keycloak, S3,
SFU on Scaleway, live recorder), the Scaleway reference infrastructure and its tests.

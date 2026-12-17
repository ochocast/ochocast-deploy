# ochocast-deploy

Everything needed to run [Ochocast](https://github.com/ochocast/ochocast), the live-streaming and
video platform (React frontend, NestJS API, Keycloak login, S3 storage, WebRTC SFU), on your own
infrastructure.

Three ways to use it:

| You want to... | Use | Time |
|---|---|---|
| **Try it or run a small instance** on one machine | [`compose/`](compose/), steps below | 20 min |
| **Run it on your own Kubernetes**: PostgreSQL and Keycloak included or yours, your S3 storage | [`charts/ochocast/`](charts/ochocast/) | 1 h |
| **Run it on your own Linux machine**, live streaming that scales, no cloud | [`infra/onprem/`](infra/onprem/) | 30 min |
| **Copy the reference setup** (Scaleway + Talos + Argo CD) as is | [`infra/scaleway/`](infra/scaleway/) | half a day |

Deploying with an AI agent: point it at [`AGENTS.md`](AGENTS.md). Running it for a company: [`docs/production.md`](docs/production.md) gives a production values
file, the checklist before go-live and what availability to expect. Moving to production on
Scaleway: [`docs/deployment-guide.md`](docs/deployment-guide.md) lists what to merge, set up,
install, prove and run, in order.

Each folder stands alone, so you can also take only one part, for example the Talos cluster
module or the coturn relay. [`docs/architecture.md`](docs/architecture.md) describes every building
block, what it needs, and which service replaces it at another provider.

## Try it on your computer

About 20 minutes, most of it waiting for the first build. No account or cloud needed.

### Before you start

- **Docker**: Docker Desktop on macOS or Windows, Docker Engine with the Compose plugin on Linux.
  Check with `docker compose version` (v2 or later; tested with v5.5). Give Docker at least 4 GB of memory
  (Docker Desktop: Settings > Resources) and keep 10 GB of free disk.
- **git** and **openssl** (already there on macOS, Linux, WSL and Git Bash).
- Ports **80**, **443** and **8081** free on your machine (no other web server running).
- On Windows, type the commands in a WSL terminal or Git Bash.

### Steps

1. Put both repositories side by side in an empty folder:

   ```bash
   mkdir ochocast-test && cd ochocast-test
   git clone https://github.com/ochocast/ochocast-deploy
   git clone https://github.com/ochocast/ochocast
   python3 ochocast-deploy/contract/check.py ochocast
   ```

   The Compose file builds the application from `../../ochocast`, so the folder names matter. The
   last line checks the application fits this template ([`docs/versions.md`](docs/versions.md)): it
   prints "ok" or what the application needs that the template does not give yet.
   `./gen-secrets.sh` runs the same check.

2. Create the settings file with random passwords:

   ```bash
   cd ochocast-deploy/compose
   ./gen-secrets.sh
   ```

3. Build and start everything (5 to 15 minutes the first time):

   ```bash
   docker compose up -d --build
   ```

4. Wait until the backend has started. This command returns once it is ready:

   ```bash
   until docker compose logs backend | grep -q "successfully started"; do sleep 5; done; echo ready
   ```

5. Open **http://ochocast.localhost** in Chrome, Firefox or Edge. You land on the "Sign in to
   ochocast" page. Click **Register**, fill in the form (any e-mail works, nothing is sent), and
   submit.

**It worked** when you are back on the Ochocast home page, signed in, with the "Events" and
"Videos" sections and a **Create Event** button.

### If something goes wrong

| What you see | What to do |
|---|---|
| `ports are not available` or `address already in use` | Another program uses port 80, 443 or 8081. Stop it, then run step 3 again. |
| The browser cannot open `ochocast.localhost` | Add this line to your hosts file (`/etc/hosts`, or `C:\Windows\System32\drivers\etc\hosts`): `127.0.0.1 ochocast.localhost s3.ochocast.localhost` |
| `unable to prepare context: path ".../ochocast/frontend" not found` | The two repositories are not side by side in the same folder, see step 1. |
| The page loads but stays blank or shows an error | Wait one more minute (the backend creates the database on first start), then reload. Still broken: `docker compose logs backend`. |
| "HTTPS required" on the sign-in page | You changed `KEYCLOAK_SSL_REQUIRED` in `.env`. Put back `none`, then start over (below). |
| The build stops with an out-of-memory or `killed` error | Give Docker more memory (step "Before you start"). |

### Stop, restart, start over

```bash
docker compose down        # stop, keep your data
docker compose up -d       # start again
docker compose down -v     # delete everything (accounts, videos) to start from zero
```

Live streaming is an add-on: `docker compose -f docker-compose.yml -f sfu.yml up -d --build`.
Transcoding, merges of recorded lives, video montages and subtitles are another, over HTTPS even on your computer
(Caddy's own CA, which you trust once): `docker compose -f docker-compose.yml -f media.yml up -d --build`
([`compose/README.md`](compose/README.md#transcoding-merges-montages-and-subtitles)). Both can be combined.
To run on a real server with HTTPS, see [`compose/README.md`](compose/README.md).
The steps above were last followed word for word on 2026-09-24 (first start: about 4 minutes).
`tests/compose.sh` and the CI run them against the application's `main`, which is checked against
this template on each of its pull requests ([`docs/versions.md`](docs/versions.md)). To check your
checkout fits: `python3 contract/check.py ../../ochocast` from this repository.

## Quick start (Kubernetes)

The chart uses the images this repository publishes
([`docs/operations.md`](docs/operations.md#images)) and runs PostgreSQL and Keycloak in the release.
`tests/images.sh` checks you can pull them without credentials.
Create the namespace and the Secret for your S3 storage, then install:

```bash
kubectl create namespace ochocast
kubectl -n ochocast create secret generic ochocast-s3 --from-literal=accessKey=... --from-literal=secretKey=...
helm install ochocast charts/ochocast -n ochocast \
  -f charts/ochocast/examples/values-minimal.yaml \
  --set host=live.example.org
helm test ochocast -n ochocast
```

The chart refuses to render with a clear message when something required is missing. Self
sign-up is off: create the first accounts in the Keycloak admin console (`helm status` prints how
to reach it). The application's administrators (site configuration, deleting any video) are the
e-mail addresses in `admins` (`--set 'admins={you@example.org}'`; Compose: `ADMIN_EMAILS`): each
gets the role within 5 minutes of its first sign-in. Upgrades: [`docs/upgrading.md`](docs/upgrading.md).

## Quick start (on-premises, with autoscaling)

One Linux machine you own becomes a k3s cluster running the whole platform. Live streaming scales
from 1 to 4 SFU worker pods on CPU, videos upload to a SeaweedFS S3 in the cluster and are
transcoded, subtitles are made every night, and HTTPS comes from a private CA. No cloud account needed. Put `ochocast` next to this repository (as in "Try it on
your computer"), then:

```bash
sudo infra/onprem/install-k3s.sh   # once, as root: k3s, Traefik on port 8443, local image registry
infra/onprem/deploy.sh             # as your user: checks and builds the application's main, installs CA, S3 and the chart
infra/onprem/smoke.sh              # checks sign-up, upload, a WHIP live and the autoscalers
infra/onprem/load.sh 4 60 300      # optional: 4 lives x 60 viewers, watch the SFU scale out
```

`deploy.sh` prints the site address (`https://ochocast.<ip>.nip.io:8443`) and how to trust the CA on
the computers that open it. Streaming from OBS, how the autoscaling works, and what to do when
something fails: [`infra/onprem/README.md`](infra/onprem/README.md).

## What has been tested

On 2026-09-23/24, against `ochocast/ochocast@3ba7fcd` and `@88cb96d`, with images built from source:

- **Compose, from an empty machine:** sign-up and login through Keycloak, authenticated API
  calls, chat connection, S3 pre-signed downloads, and the SFU add-on (worker registration and
  room creation). Media streaming was added on 2026-10-12, below.
- **Chart, scripted on a throwaway k3d cluster:** `tests/k3d.sh` (last run 2026-10-15 against
  `@1af6a8d`, again 2026-10-16 against `@88af2ed`) installs from an empty database with the chart's own Keycloak and the
  recorder, next to a test S3: `helm test`, sign-up, API call, admin console not public, a video uploaded in parts
  straight to S3 and played back unchanged, upgrade and restart (database password kept, bootstrap
  skipped), then network policies, which k3s enforces: every pod still works, a second upload works,
  `helm test` passes, and a pod outside the release is refused. Wired into CI (`chart-e2e`).
- **Compose, scripted:** `tests/compose.sh` repeats the sign-up, token and authenticated API check
  without a browser, checks the password grant is off, uploads a video in parts straight to S3
  and plays it back, and checks S3 allows the site's browser uploads (CORS) (last run 2026-10-16
  against `@88af2ed`). Wired into CI (`compose-e2e`).
- **A live, recorded, scripted:** `tests/live.sh` runs Compose with the live add-on, creates an event
  and an armed track, publishes a live over WHIP (ffmpeg), checks the worker's notification started
  the recorder, ends the live, and checks the segment reaches the organizer and plays. Secrets and
  the public WHIP URL are checked too (2026-11-05, `@2ecbcba`; again 2026-11-27, `@1c9aeec`). Wired into CI (`live-e2e`).
- **On-premises, on 2026-10-19** (`infra/onprem/`, `@88af2ed`, native amd64 on Ubuntu 26.04, k3s
  v1.33.4): `smoke.sh` 15/15 (sign-up, API, browser CORS on S3, a video uploaded in parts and played
  back unchanged, a WHIP live over the public HTTPS URL, both autoscalers reading CPU); a real
  Chromium uploading through the site's "Publish video" page; OBS on a Mac publishing over NetBird
  (H264 and Opus received by a worker, a browser viewer on the live); `load.sh 4 60 300` scaling
  the SFU from 1 to 4 workers in about 75 seconds with 240 viewers connected.
- **Production hardening (0.3), on 2026-10-20** (`tests/k3d.sh` against `@65eddd5`, images built
  from source): two backend replicas sharing the chat through Redis, a two-pod Keycloak cluster,
  the SFU control plane and a worker in the cluster, every pod non-root with all capabilities
  dropped. The SFU's internal API is not routed from the Internet and refuses calls without the
  token even inside the cluster; a speaker gets the stream key from the backend, anonymous users
  do not; a live published over WHIP is recorded and published as a video; a worker being deleted
  keeps its live until it ends, then stops; the nightly dump lands in S3 and restores on an empty
  server (videos and Keycloak users counted); upgrade, restart and network policies as before.
  The chat's authorisation is covered by the backend's unit tests.
- **Recording flow (0.4), on 2026-11-05** (`tests/k3d.sh` against `@2ecbcba`, images built from source;
  all suites again on 2026-11-27 against `@1c9aeec`, the application's `main` with #179 merged):
  a track armed before its live starts recording through the worker's notification, on the recorder's
  volume; ending the live delivers a segment that plays, with video and audio; the live-event, segment
  and recorder routes refuse calls without their secrets; generated secrets survive an upgrade; the
  same recording works with network policies on, the worker coming in through the ingress. One node:
  policies between nodes, and `sfu.mode=scaleway`, are rendered and checked, not run.
- **Chart contract:** `tests/chart.sh` renders every example and both GitOps environments, checks
  the on-premises mode, the hardening (closed SFU routes, token everywhere, no capability, no
  privileged pod, backups, separate database users, sign-up off, health probes, disruption budgets,
  monitoring objects), transcoding and subtitles, and checks that 39 broken configurations are refused.
- **Live streaming, on 2026-10-12:** a WHIP publisher (ffmpeg) into the SFU, a browser viewer decoding
  the stream (640x360, ~30 fps, audio and video), with `SFU_PUBLIC_IP=127.0.0.1` on Docker Desktop.
- **linux/amd64, on 2026-10-12:** `tests/compose.sh` passes with all images built and run as amd64
  (emulated on Apple silicon). Native amd64 on Linux was run on 2026-10-19 (on-premises, above).
- **Published images:** `.github/workflows/images.yml` (contract check, build, SBOM, provenance,
  signature, Trivy, k3d test, promotion to `contract-1`) runs on each merge of the application's
  `main`. Until it has run once, build the images yourself (`docs/operations.md`).
- **Transcoding, merges and subtitles (0.5), on 2026-12-03:** rendered and checked by
  `tests/chart.sh` (settings, internal HTTPS, the controller's narrow role, 8 refused
  configurations); `tests/scripts.sh` runs the queue relay against a fake SQS over the chart's
  generated TLS (delete on 2xx/4xx, retry on 5xx, SigV4) and the worker controller against a fake
  Kubernetes API.
- **Transcoding, merges and subtitles end to end, on 2026-12-09** (`tests/media.sh` against
  `@f8f7efd`, images built from source, wired into CI as `media-e2e`): a k3d cluster from an empty
  database, served over HTTPS by a test CA (site, SFU, and SeaweedFS behind the ingress), the
  bundled queue, Whisper `tiny`. A video with French speech uploaded in parts is transcoded (HLS
  master playlist, 3 renditions and their segments served by the API, thumbnail by a pre-signed
  URL, FLAC audio stored); the subtitle batch starts the worker through the controller, stores a
  WebVTT whose cues hold the spoken word, stops the worker, and the search finds the video by its
  transcript. Two lives on an armed track are recorded and their merge requested by the organizer:
  the merge worker fails on the application's `main` (known issues). The same again with network
  policies on. Found and fixed on the way: the Whisper model's volume blocked `helm install --wait`
  on WaitForFirstConsumer storage, and the bundled queue never became ready.
- **Transcoding and subtitles on Compose, on 2026-12-09** (`tests/media-compose.sh`, `media.yml`,
  against the application's `main`, in CI `media-compose-e2e`): over HTTPS with Caddy's internal
  CA, a French speech video uploaded in 3 parts is transcoded (3 HLS renditions served through the
  API), the subtitle batch runs Whisper `tiny` and the WebVTT is served with its cues; internal
  services only over HTTPS on unpublished ports, every media container non-root, read-only, without
  capabilities. Merging is not run (no live recorded with the add-on).
- **Infrastructure contract (0.5), on 2026-12-03:** `contract/check.py` passes against the
  application's `main`; it fails on an unknown setting, image or extension.
- **Terraform:** `tofu validate` on every module, and `tofu test` with mocked providers for the
  rules that matter (SFU worker firewall, control plane key scope, name and length checks of
  `datastores/`). `datastores/` was applied on a real Scaleway
  account on 2026-10-12 (two bugs found and fixed, second plan without changes). `cluster/` and
  `sfu-support/` have not created real resources yet.

## Known issues

Read [`docs/known-issues.md`](docs/known-issues.md) before going to production. In short: the
app's migration history cannot build an empty database (the template works around it), transcoding
and subtitles run end to end on Compose (`media.yml`) and in a test cluster (merging recorded
segments waits for an application fix, known issues), the on-demand SFU worker VMs only exist for Scaleway (the chart scales SFU worker
pods elsewhere, `sfu.mode=kubernetes`), and the Scaleway cluster and platform modules have not been
applied on a real account since 0.3.

## Repository map

```
AGENTS.md            For an AI agent deploying Ochocast: inputs, decisions, human steps, checks
contract/            Infrastructure contract with the application, its checker, the app-side workflow
charts/ochocast/     Helm chart: frontend, backend, optional PostgreSQL, SFU, transcoding, subtitles
compose/             Docker Compose: the whole platform on one machine, TLS by Caddy
infra/onprem/        One Linux machine: k3s, private CA, SeaweedFS, SFU workers autoscaled
infra/scaleway/      Reference infrastructure: Talos cluster, managed DB + buckets, coturn,
                     platform install, Argo CD applications
docs/                Architecture and building blocks, production guide, Scaleway deployment guide,
                     operations, upgrading, known issues
CHANGELOG.md         What changed in each chart version
SECURITY.md          Reporting a vulnerability, verifying images
tests/chart.sh       Chart contract tests (needs helm)
tests/scripts.sh     The chart's queue relay and worker controller against fake services (needs helm, Python 3.11)
tests/compose.sh     End-to-end test: Compose from empty, register, token, API call (needs docker)
tests/k3d.sh         End-to-end test of the chart on a throwaway k3d cluster (needs k3d, helm)
tests/images.sh      Anyone can pull the seven default images for appVersion (needs curl, jq)
tests/media.sh       Transcoding, merges, montages, subtitles and search over HTTPS on a throwaway k3d cluster (needs k3d, helm, espeak-ng)
tests/live.sh        A live on an armed track, recorded, and its segment played back, on Compose (needs docker, jq)
tests/media-compose.sh  Compose with media.yml over HTTPS: upload in parts, HLS renditions played, subtitles made (needs docker, jq)
tests/bootstrap.sh   Empty-database bootstrap on a real PostgreSQL: a used database is never synchronised (needs docker)
tests/backup.sh      Failures injected into the backup commands of the chart and Compose (needs helm, docker, python3)
infra/**/tests/      Terraform tests with mocked providers (OpenTofu 1.8+): `tofu init && tofu test` in the module
```

## Licence

Apache-2.0, see [LICENSE](LICENSE). The Ochocast application has its own licence in its repository.

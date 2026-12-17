# Deploying Ochocast on Scaleway: the full guide

Last checked: 2026-12-17.

Ochocast can run in production from this template on Scaleway, but not yet. Five pull requests
must merge first, two fixes are still unwritten, and the organisation and Scaleway settings below
must be in place. This guide lists everything to decide, set up, install, prove and run, in that
order. For the chart's own production values and go-live checklist, see
[`production.md`](production.md); for the commands of each install step,
[`infra/scaleway/README.md`](../infra/scaleway/README.md).

State on 2026-12-17: a demo cluster built from this template on 2026-12-15 passes every user
journey. It was installed by hand, not through Argo CD, so the GitOps path is still unproven on
Scaleway.

## Contents

- [Summary](#summary)
- [Architecture](#architecture)
- [Roles and rules](#roles-and-rules)
- [Prerequisites](#prerequisites)
- [Install](#install)
- [Verify before users](#verify-before-users-blocking)
- [Releases](#releases)
- [Operations](#operations)
- [Troubleshooting](#troubleshooting)
- [Migration from the current production](#migration-from-the-current-production-p6)
- [Open items](#open-items)

## Summary

### Priority labels

Every item in this guide carries one of three labels.

| Label | Meaning |
| --- | --- |
| Blocking | Do not deploy production without it. |
| Strongly recommended | Do it before real users arrive. |
| Later | Improves the setup; not needed to start. |

### Minimum path to a first production deploy

1. Merge the template pull requests and write the two missing fixes
   ([Prerequisites: template](#template-merge-and-release-blocking)).
2. Apply the GitHub organisation settings ([Prerequisites: GitHub](#github-organisation-blocking-org-admin)).
3. Prepare the Scaleway account ([Prerequisites: Scaleway](#scaleway-account-blocking)).
4. Install the 10 steps, with Argo CD as the deployment path ([Install](#install)).
5. Run every proof ([Verify before users](#verify-before-users-blocking)).
6. Move the current production onto the new setup ([Migration](#migration-from-the-current-production-p6)).

Admin access hardening and most of [Operations](#operations) can follow in the first weeks.

### How to read this guide

- Sections refer to each other by name and link, never by number.
- Review codes in brackets, such as (S1) or (O4), point to the findings of the template review.
  The [Glossary](#glossary) decodes them.
- Pull requests are linked in full. Dates are absolute, in YYYY-MM-DD.

## Architecture

Ochocast runs on one Talos Linux Kubernetes cluster on Scaleway Instances, with staging and
production as two namespaces deployed by Argo CD. Data lives in Scaleway managed services on the
private network; live video runs on SFU worker VMs created on demand.

```mermaid
flowchart TB
  users["Viewers and streamers"] -->|HTTPS| traefik["Traefik"]
  traefik --> app["Web app and Keycloak"]
  app -->|data, files| data[("Scaleway: PostgreSQL, Object Storage")]
  app -->|media jobs| queues[["Scaleway: Queues"]]
  queues -->|pull jobs| media["FFmpeg and Whisper workers"]
  sfucp["sfu-controlplane"] -->|creates VMs| vms["Scaleway: SFU worker VMs, coturn"]
  repo["Deploy repository (Git)"] -->|syncs| argocd["Argo CD"]
```

Boxes marked "Scaleway" are managed services or VMs outside the cluster; every other box except
the users and the deploy repository runs in the cluster.

Traefik serves the site and API. The backend keeps its data in PostgreSQL and Object Storage and
sends media jobs to Queues, which the FFmpeg and Whisper workers pull. Live video runs on the SFU
worker VMs that `sfu-controlplane` creates, with coturn as the TURN relay. Argo CD deploys from
the deploy repository. The cluster nodes pull five of the images; the SFU worker VMs pull `sfu`
and `live-recorder`.

### Cluster

| Part | Size or detail |
| --- | --- |
| Control planes | 3 × `DEV1-M` (3 vCPU, 4 GB), 40 GB working disk each. They also run workloads. |
| Workers | 2 × `DEV1-XL` (4 vCPU, 12 GB), 100 GB working disk each, labelled `ochocast.io/media=true` for the media workers. |
| Operating system | Talos Linux v1.11.5 with Kubernetes 1.34.0 (the tested versions). |
| Platform | Traefik (ingress), cert-manager (Let's Encrypt and the internal CA), Sealed Secrets, metrics-server, Scaleway CSI driver, Argo CD, kube-prometheus-stack when `MONITORING=1`. |

### Application images

Seven images, built from the application's `main` branch by this repository's
[`images.yml`](../.github/workflows/images.yml) and published to GitHub Packages.

| Image | Runs as |
| --- | --- |
| `ochocast-frontend` | Pods in the cluster |
| `ochocast-backend` | Pods in the cluster; runs database migrations at start-up |
| `sfu-controlplane` | Pod in the cluster; creates and deletes SFU worker VMs |
| `sfu` | On the SFU worker VMs (live video, WHIP ingest) |
| `live-recorder` | On the SFU worker VMs (records lives) |
| `ffmpeg-worker` | Pods on the workers; transcoding to HLS, merge of recordings. Scales to zero once [PR #30](https://github.com/ochocast/ochocast-deploy/pull/30) merges. |
| `transcript` | Pod on the workers; Whisper subtitles in a nightly batch, scales 0↔1 |

### Scaleway services

| Service | Terraform folder | Holds |
| --- | --- | --- |
| Managed PostgreSQL | `datastores/` | Application and Keycloak databases per environment; high availability and 14 daily backups. |
| Object Storage | `datastores/` | 4 buckets per environment, one storage key per environment. |
| Queues (SQS) | `queues/` | Transcode, merge and montage queues per environment, each with a dead-letter queue. |
| Instances | `cluster/`, `sfu-support/` | Cluster nodes; SFU worker VMs and a coturn (TURN) relay. |

Keycloak runs inside the cluster, one per environment. The worker sizing fits both environments:
3 CPU and 4 GiB requested always, 6 CPU and 8 GiB at most during batches
([`infra/scaleway/README.md`, "Sizing"](../infra/scaleway/README.md#sizing)).

## Roles and rules

Five roles take part, and two rules hold throughout: nobody approves their own change, and a
person, never an AI agent, runs the sensitive steps.

| Role | Responsible for |
| --- | --- |
| Org admin (GitHub) | Settings only an admin can change: branch protection, runners, package visibility, environments, the release GitHub App. |
| Second reviewer | Reviews every template pull request and every production release pull request. Nobody approves their own. |
| Operator | Runs Terraform, the platform install and the checks. Holds the admin credentials. |
| A person, never an AI agent | Seals secrets (install step 8), approves Terraform plans, runs destructive steps: node resets, etcd member removal. These are rules 2–4 of [`AGENTS.md`](../AGENTS.md#rules). |
| App developers | Fix the application issues listed under [Open items](#open-items), raised to them as issues. |

Who fills the second reviewer and on-call roles is still to be agreed with the client
([Open items](#decisions-to-agree-with-the-client)).

## Prerequisites

Three things must be ready before the first install: the template fixes merged and released, the
GitHub organisation locked down, and the Scaleway account prepared. All three are Blocking.

### Template: merge and release (Blocking)

On 2026-12-17 none of the fixes found on the demo cluster is on `main`. Merge in this order, each
with a review by the second reviewer.

1. [PR #26](https://github.com/ochocast/ochocast-deploy/pull/26), Scaleway first-run fixes.
   Without it, `platform/install.sh` fails on a fresh cluster. It fixes faults found on the real
   cluster:
    - Flannel used the public IPs;
    - Pod Security blocked Traefik;
    - the Sealed Secrets chart had moved;
    - a node-exporter port clash;
    - Grafana's rollout got stuck.
2. [PR #25](https://github.com/ochocast/ochocast-deploy/pull/25), caps the end-to-end test job
   timeouts.
3. [PR #29](https://github.com/ochocast/ochocast-deploy/pull/29), monitoring fixes (O1–O3): the
   queue relays get scraped, a false "component down" alert goes away, and alerts reach a person.
4. [PR #30](https://github.com/ochocast/ochocast-deploy/pull/30), FFmpeg workers scale to zero.
   Retarget it to `main` after PR #29 merges; expect conflicts with PR #31.
5. [PR #31](https://github.com/ochocast/ochocast-deploy/pull/31), release channels (S1):
   production runs pinned image digests, released by a reviewed pull request.
6. [PR #27](https://github.com/ochocast/ochocast-deploy/pull/27), faster Compose start, at any
   time. [PR #28](https://github.com/ochocast/ochocast-deploy/pull/28) is a prototype: do not
   merge it for production.

Two Blocking fixes are not in any pull request yet and must be written next.

- **Talos working disk placement.** After a node reset, `/var` lands back on the 10 GB system
  disk instead of the 40 GB volume. On the demo, two Keycloak pods were evicted for lack of disk.
  Until it is fixed, do not reset nodes in production.
- **etcd membership alert and repair procedure.** A control plane that joins on the wrong IP
  leaves a stale learner that blocks every later join; those nodes then reboot about every
  71 minutes. Add an alert on fewer than 3 members or a learner older than 10 minutes, and write
  the repair into [`operations.md`](operations.md).

Then cut a release: a git tag `v0.8.0` or later, so production installs a versioned chart, not a
branch.

### GitHub organisation (Blocking, org admin)

| Setting | Why |
| --- | --- |
| Protect `main` and `production` on the deploy repository: required review and required checks. | Every change to production is reviewed by a second person and passes the checks. |
| Protect `main` on the application repository. | `images.yml` builds it every hour, and production releases come from it. |
| Keep self-hosted runners off pull request jobs: none carries a GitHub-hosted label such as `ubuntu-latest`. | The repository is public: a pull request's code must never run on a self-hosted machine. |
| Make the 7 image packages public, or give the cluster a long-lived pull secret. | The demo's pull secret expires around 2026-12-22. |
| Create the environment `production` with required reviewers, before the first release. | `promote-stable.yml` (PR #31) runs in it. |
| Create a GitHub App with contents and pull-requests write; put its ID in the repository variable `RELEASE_APP_ID` and its private key in the secret `RELEASE_APP_PRIVATE_KEY`. | The repository does not let Actions open pull requests; the release workflow opens them as this App. |
| Enforce 2FA, organisation-level secrets and a runner policy (T5). | Applies the same rules to every repository of the organisation. Needs the `admin:org` permission. |

### Scaleway account (Blocking)

- **Separate projects.** Production in its own project, staging in another. The SFU worker key in
  its own project too: it can create and delete every Instance of its project, cluster nodes
  included. Queues keys reach every queue of their project, so one project per environment also
  isolates the queues.
- **Quotas.** A new account has no quota for `DEV1-M` and `DEV1-XL`. Ask for 3 and 2 per cluster
  (more for staging if it gets its own) before day one.
- **IAM.** One IAM application for Terraform, limited to its project; one for the CSI driver
  (Instances and Block Storage). No personal keys in CI.
- **Terraform state.** A private, versioned bucket created once, with `backend.hcl` and one key
  per module. The state holds the kubeconfig and database passwords: give access only to the
  people who apply.
- **Spending alerts** on each project. The demo costs about €5 a day. The reference sizing adds
  about €84 a month to the base cluster, plus Queues (Scaleway list prices of 2026-12-09,
  [`infra/scaleway/README.md`, "Sizing"](../infra/scaleway/README.md#sizing)).
- **Talos image.** Imported once per Talos version (install step 1). Keep the version noted; the
  tested one is v1.11.5 with Kubernetes 1.34.0.

### Tools on the operator's machine

OpenTofu 1.10 or later (`tofu`), `kubectl`, `helm`, `kubeseal`, `jq`, `openssl`, the Scaleway CLI
(`scw`) for the Talos image, and `talosctl` for the etcd checks.

## Install

The install is 10 steps, run in order from `infra/scaleway/`. The cluster takes about 5 minutes
(measured: 4 min 41 s); the whole chain is estimated at 25–35 minutes plus the time people take to
approve plans and seal secrets. The full chain has never been timed end to end.

Before step 1: export the Terraform IAM application's keys (`SCW_ACCESS_KEY`, `SCW_SECRET_KEY`),
copy `backend.hcl.example` to `backend.hcl`, and run every `tofu init` as
`tofu init -backend-config=../backend.hcl -backend-config="key=<module>.tfstate"`.

| Step | What to run | Recommendation |
| --- | --- | --- |
| 1. Talos image | Download the Scaleway image of the Talos version from the Talos Image Factory, convert it to QCOW2, upload it to a bucket, then `scw block snapshot import-from-object-storage` and `scw instance image create`. | Same Talos version as tested (v1.11.5). Note the image ID. |
| 2. Cluster | `cluster/`: fill `terraform.tfvars`, then `tofu apply`. Save the kubeconfig: `tofu output -raw kubeconfig > ~/.kube/ochocast.yaml && chmod 600 ~/.kube/ochocast.yaml`. | 3 control planes and 2 workers, the minimum for HA etcd. Apply from an address in `admin_cidrs`. Keep the kubeconfig outside the repository. Then check etcd: `talosctl etcd members` must show 3 voters and no learner. |
| 3. Data | `datastores/`: fill `project_id`, `private_network_id`, `bucket_prefix`, `public_urls`, then `tofu apply`. | `db_high_availability = true` in production. The bucket prefix must be globally unique. |
| 4. Queues | `queues/`: fill `project_id`, then `tofu apply`. | One Scaleway project per environment, so each key reaches only its own queues. |
| 5. SFU support | `sfu-support/`: one Terraform workspace per environment, `tofu apply -var environment=production …`. | One per environment, in its own project. Re-apply after adding or replacing nodes: its security group lists every node IP. |
| 6. Platform | From the repository root: `MONITORING=1 infra/scaleway/platform/install.sh`, with `ACME_EMAIL`, `KUBECONFIG` and the CSI driver's keys set. | Back up the Sealed Secrets key when it prints, outside the cluster: without it the sealed files cannot be decrypted after a rebuild. Back up the internal CA (`ochocast-internal`) too. Set the Alertmanager receiver in `platform/monitoring-values.yaml` (PR #29) and an external dead-man's switch. |
| 7. Keycloak | Nothing to install: the chart runs one Keycloak per environment on `<host>/auth`, realm imported. | Change the admin password after the first sign-in. Configure SMTP (sealed in step 8). |
| 8. Secrets | Seal each Secret into `gitops/environments/<env>/sealed/` with `kubeseal`, values straight from the Terraform outputs or `openssl`. Commands in the README, step 8. | A person runs this step, never an AI agent. Values never touch the disk; only the encrypted files are committed. |
| 9. Applications | Fill `gitops/environments/<env>/values.yaml` from the outputs, set `REPO_URL` in `gitops/applications.yaml`, commit, create the `production` branch from `main`, then `kubectl apply -f infra/scaleway/gitops/applications.yaml`. | Use a private copy of the repository, started without the history of any repository that ever held credentials. Give Argo CD a read-only deploy key. Protect `main` and `production`. Production runs the build in `environments/production/release.yaml` (added by PR #31). Do not install with `helm` by hand as the demo did: Argo CD is the deployment path, and it has not run on Scaleway yet. |
| 10. DNS | With `dns_zone` and `dns_names` in `cluster/`, the records exist. Otherwise point `<host>` and the SFU host at every address of the `ingress_ips` output. | Let's Encrypt issues the certificates once the names resolve. |

Full commands and variables: [`infra/scaleway/README.md`, "Order"](../infra/scaleway/README.md#order).

## Verify before users (Blocking)

Seven proofs must pass on the new production setup before any real user arrives. Only the first
has passed so far, on the demo cluster on 2026-12-17.

| Proof | How to run it | Passes when |
| --- | --- | --- |
| 1. User journeys | The feature checks of [`AGENTS.md`, section 6](../AGENTS.md#6-prove-it-works), against the real host. | Sign-in, upload to HLS, live over WHIP, recording and merge all succeed. A scripted version of these checks passed on the demo on 2026-12-17. |
| 2. Argo CD on a fresh cluster (T4) | Refresh the applications twice in a row; restart a pod. | No diff on either refresh, especially no Secret diff. The restarted pod pulls the same digest. |
| 3. Alerts reach a person | Scale a component to 0. | The alert is received, then the resolved message too. The Watchdog alert feeds the external dead-man's switch. |
| 4. Restore drill, timed | Restore the database from a managed backup into a scratch instance; restore an object from the bucket; rebuild a cluster from Git plus the Sealed Secrets key. | Each restore works. Write down the RPO and RTO measured: these are the numbers to agree with the client. |
| 5. Node loss | Drain a worker; reboot one control plane. | The site stays up (2 replicas and PodDisruptionBudgets); etcd keeps quorum. |
| 6. Load | Several lives at once, with viewers. | Holds about 50 sessions per SFU worker (the B6 limit). An SFU worker's cold start is 172 s, so start one before a scheduled live. |
| 7. Release path | Dispatch `promote-stable.yml` with a build staging runs, merge its pull request, merge `main` into `production`, let Argo CD sync. Then roll back by reverting. | Production runs the new digests after the sync, and the old ones after the revert. |

The transcoding workers' logs are in
`kubectl -n <env> logs deploy/ochocast-<env>-ffmpeg-transcode -c relay`. A subtitle batch runs only
on `transcription.schedule`: to test one now, set the schedule a few minutes ahead, then set it
back.

## Releases

Production changes only through a reviewed release pull request, and rolls back by reverting it.
Staging follows the newest tested build. This is the release-channel design of
[PR #31](https://github.com/ochocast/ochocast-deploy/pull/31) (S1); on 2026-12-17 it is not merged
yet, and its workflow has never run. Details: [`versions.md`](versions.md).

### Image tags

| Tag | Points to | Moves? |
| --- | --- | --- |
| `sha-<commit>` | One build of the application's `main`, published by `images.yml`. | Never. |
| `contract-<N>` | The newest build that passed the template's tests for chart contract N. The chart's default. | Yes, on every passing build. |
| Digest `sha256:…` | The exact image content. | Never. |

### Channels

The chart value `release.channel` names the channel; the chart checks it at render time.

| Channel | Runs | Rule enforced by the chart |
| --- | --- | --- |
| `dev` | Whatever tag the values set. | None. |
| `staging` | `contract-<N>`, so the newest tested build. Restart its Deployments to take a new build. | None. |
| `production` | The build and the 7 image digests in `environments/production/release.yaml`. | Refuses to render unless `image.tag` is set and is not a `contract-*` tag, all 7 digests are set, and no component overrides its tag with a `contract-*` tag. |

The SFU worker VMs still pull by tag: their boot script builds `<registry>/sfu:<tag>`, which is why
production also needs `image.tag`. Accepting a digest there is an application change
([Open items](#application-issues-for-the-app-developers)).

### Releasing a build to production

1. Check the build on staging.
2. Dispatch `.github/workflows/promote-stable.yml` with that build's tag
   (`sha-<12 hex characters>`). It runs in the `production` environment, so a required reviewer
   approves the run.
3. The workflow resolves the 7 digests, verifies each image's signature with `cosign` (signed by
   `images.yml` on `main`), renders the production chart, and opens a pull request to `main` that
   writes `release.yaml`. It changes nothing in the registry.
4. The second reviewer reviews and merges it.
5. Open a pull request from `main` to `production` and merge it. Argo CD deploys the `production`
   branch.

```mermaid
flowchart LR
  staging["Staging checked<br/>runs contract-N"] --> dispatch["Dispatch promote-stable<br/>a required reviewer approves"]
  dispatch --> pr["Release PR to main<br/>writes tag and 7 digests"]
  pr --> merge["Merge the release PR<br/>after the second review"]
  merge --> prod["Merge main into production"]
  prod --> argo["Argo CD deploys<br/>runs the pinned digests"]
  rollback["Roll back<br/>revert the release PR on main"] -.-> prod
```

A rollback takes the same last two steps as a release: the revert lands on `main`, then `main` is
merged into `production`. Chart changes take the same path, so production never runs a chart
staging has not run.

Before the first run, the org admin creates the `production` environment and the release GitHub App
([Prerequisites: GitHub](#github-organisation-blocking-org-admin)). On 2026-12-17, `release.yaml`
names build `sha-f6989edac61e`, the one `contract-1` pointed to on 2026-12-15.

### Database migrations

Migrations still run at backend start-up. With pinned digests they run only on a release. Until they
move to a pre-sync Job (P3.1, Later), every release must keep the database schema backward
compatible with the previous one.

## Operations

Day-two work covers admin access, monitoring, backups, cost and upgrades. Admin access is Strongly
recommended; the rest is marked per item.

### Admin access (Strongly recommended)

The cluster's admin ports are open to a fixed list of addresses: `admin_cidrs` opens the Kubernetes
API (port 6443) and the Talos API (port 50000) to the listed addresses only. Work from any other
network is refused. The module refuses `0.0.0.0/0` and `::/0`.

Decided on 2026-12-17, to do after the demo:

1. Tailscale on the nodes (a Talos system extension); the admin ports closed to the internet; only
   the admin group allowed through.
2. `kubectl` single sign-on through an identity provider outside the cluster.
3. The admin kubeconfig and talosconfig kept offline as emergency keys, in a password manager.
4. Limited-role Talos access files that expire after a day.

Until then, run Terraform and `kubectl` from an address listed in `admin_cidrs`. Tailscale's hosted
service or a self-hosted Headscale is still to choose ([Open items](#decisions-to-agree-with-the-client)).

### Monitoring

With `MONITORING=1` and PR #29, Prometheus scrapes the components, including the queue relays, and
Alertmanager sends alerts to the configured receiver. To add next (Later):

- etcd and control-plane alerts (O4, O5), including the etcd membership alert
  ([Prerequisites: template](#template-merge-and-release-blocking));
- an alert when a Deployment runs fewer replicas than desired (O6);
- API golden signals (request rate, errors, latency) from Traefik's metrics, since the backend has
  no `/metrics`;
- logs in Loki or Scaleway Cockpit, kept 7–14 days;
- dashboards.

### Backups

| What | How | Check |
| --- | --- | --- |
| Database | 14 daily managed backups, plus the chart's backup CronJob. | That both run; restore drill every quarter. |
| Buckets | Object Storage. | Restore an object during the drill. |
| Sealed Secrets key | Copied outside the cluster at install step 6. | Kept in the backup scope; without it a rebuilt cluster cannot read the sealed files. |
| Internal CA (`ochocast-internal`) | Copied outside the cluster at install step 6. | Kept in the backup scope. |
| Cluster configuration | Git (the private repository). | A rebuild from Git is part of the restore drill. |

### Scaling and cost

- The FFmpeg workers scale to zero with PR #30. Their cold start is about 43 s, against 15–23 s
  when warm.
- The Whisper subtitle worker already scales between 0 and 1.
- SFU workers are VMs created on demand; a cold start takes 172 s, so start one before a scheduled
  live.
- Destroy throwaway clusters. The demo cluster is to be destroyed right after the demo of
  2026-12-18.
- A staging-only cluster (`worker_count = 1`) fits on one `DEV1-XL`. For larger videos, raise
  `transcoding.worker.replicas` and add workers, or choose a bigger `worker_type`.

### Upgrades

Upgrade Talos and Kubernetes one node at a time, control planes last, after checking that etcd has
3 voters and no learner. Upgrade staging first. Do not reset nodes in production until the working
disk fix is merged ([Prerequisites: template](#template-merge-and-release-blocking)).

## Troubleshooting

Most problems below were met on the demo cluster between 2026-12-15 and 2026-12-17; the others are
expected from it or come from [`infra/scaleway/README.md`](../infra/scaleway/README.md). Steps
marked destructive are run by a person, never an AI agent.

| Symptom | Cause | Fix |
| --- | --- | --- |
| A new control plane never joins; control planes reboot about every 71 minutes. | A control plane joined etcd on the wrong IP and left a stale learner member, which blocks every later join. | Check with `talosctl etcd members`. On the demo, a person removed the stale member (`talosctl etcd remove-member`), drained the node, then wiped its EPHEMERAL partition with a reset that skips the graceful etcd leave (the node never joined etcd, so a graceful leave waits forever). Destructive: one node at a time, never the last voting member. The reviewed procedure is not written yet. Afterwards: 3 voters, no learner. |
| Pods evicted for lack of disk after a node reset (two Keycloak pods on the demo). | After the reset, Talos placed `/var` on the 10 GB system disk instead of the 40 GB volume. | Do not reset nodes in production until the working disk fix is merged. `talosctl get volumestatus` shows where the volume sits. |
| `kubectl` or `talosctl` times out from a new network or behind a VPN. | `admin_cidrs` allows only listed addresses on ports 6443 and 50000. | Work from a listed address. Adding an address is a security group change that needs the owner's approval; remove it afterwards. Tailscale replaces this ([Operations: admin access](#admin-access-strongly-recommended)). |
| `platform/install.sh` fails on a fresh cluster. | The Scaleway first-run faults fixed by PR #26. | Merge PR #26 first. |
| `tofu apply` on `cluster/` fails on a new account. | No quota for `DEV1-M` or `DEV1-XL`. | Ask Scaleway for 3 and 2 before the install. |
| Pods stuck in `ImagePullBackOff`. | The cluster's pull secret for the private image packages expired (the demo's expires around 2026-12-22). | Make the 7 packages public, or install a long-lived pull secret. |
| A live takes about 3 minutes to start. | No SFU worker VM was running: a cold start takes 172 s. | Start a worker before a scheduled live. |
| The first transcoding after a quiet period starts late. | The FFmpeg workers scaled to zero (PR #30): cold start about 43 s. | Expected: it is the price of scaling to zero. |
| A larger worker volume keeps its old size. | Talos keeps the old EPHEMERAL partition size until the node is reinstalled. | Check with `talosctl get volumestatus`; replace nodes one at a time, after draining them. |

## Migration from the current production (P6)

The current production moves to the template in four steps, and the first is blocked: the inventory
needs read-only access to the current database and buckets.

1. **Inventory (T3, blocked).** List the database contents, buckets, users and Keycloak realm of
   the current production. Needs read-only database and S3 access.
2. **Runbook, rehearsed on staging.** Database dump and restore, bucket copy, Keycloak realm
   import, DNS switch, and a rollback plan ([`operations.md`](operations.md#moving-existing-data)).
3. **Cut-over.** Freeze changes, switch over, keep the old setup read-only for 7 days, and watch
   the dashboards and alerts.
4. **Retire the old setup.** First rotate the legacy cluster's credentials (needs a cluster admin).

## Open items

Five application issues and four client decisions remain open. None of the target figures is
agreed yet.

### Application issues (for the app developers)

These are application changes, not template work; raise each as an issue in the application
repository.

- The backend exposes no `/metrics`: no request rate, errors or latency from the app itself.
- Migrations run in the backend's start-up. A separate migration command with a `--check` mode is
  needed to run them as a Job (P3.1).
- The SFU's UDP session cap, about 50 sessions per worker, and a load test that proves media flows
  (B6).
- The SFU workers' boot script pulls by tag. Accepting a digest would complete the pinning of
  PR #31.
- Application repository hygiene: branch protection, PR checks on GitHub-hosted runners, and
  dependency updates handled (C1–C4).

### Decisions to agree with the client

- **Target figures:** time from an empty account to a working site, monthly cost, concurrent
  viewers, availability, RPO and RTO. None is recorded yet; the restore drill measures the last
  two.
- **People:** who is the second reviewer, and who is on call for alerts.
- **Isolation:** staging and production in one cluster (the reference, two namespaces) or one
  cluster each (stronger isolation, about twice the cost; an estimate, not priced).
- **Admin access:** a Tailscale account, or self-hosted Headscale.

### Glossary

| Term | Meaning |
| --- | --- |
| S1 | Release channels: production runs pinned digests, released by a reviewed pull request (PR #31). |
| O1–O3 | Monitoring fixes of PR #29: relay scraping, a false component-down alert, alert delivery. |
| O4, O5 | etcd and control-plane alerts, to add. |
| O6 | Alert when a Deployment runs fewer replicas than desired, to add. |
| T3 | Inventory of the current production, blocked on read-only access. |
| T4 | Proof that Argo CD shows no diff on a fresh cluster. |
| T5 | Organisation-level 2FA, secrets and runner policy; needs `admin:org`. |
| P3.1 | Database migrations run as a Job instead of at backend start-up. |
| P6 | The move of the current production onto the template. |
| B6 | The SFU's UDP session cap and media load test. |
| C1–C4 | Application repository hygiene: branch protection, PR checks on GitHub-hosted runners, dependency updates (Renovate, Dependabot alerts). |
| RPO | Recovery point objective: how much recent data a restore may lose. |
| RTO | Recovery time objective: how long a restore may take. |
| SFU | Selective forwarding unit, the live video server (WHIP ingest, viewer fan-out). |
| HLS | HTTP Live Streaming, the format uploads are transcoded to. |
| Learner | An etcd member that receives data but does not vote; a stale one blocks joins. |
| Digest | The `sha256:` hash of an image's content; unlike a tag, it never moves. |

### Sources

- [`infra/scaleway/README.md`](../infra/scaleway/README.md): install order, sizing, cost.
- [`operations.md`](operations.md): secrets, images, transcoding, moving existing data.
- [`versions.md`](versions.md): tags and release channels (after PR #31).
- Pull requests [#25](https://github.com/ochocast/ochocast-deploy/pull/25),
  [#26](https://github.com/ochocast/ochocast-deploy/pull/26),
  [#27](https://github.com/ochocast/ochocast-deploy/pull/27),
  [#28](https://github.com/ochocast/ochocast-deploy/pull/28),
  [#29](https://github.com/ochocast/ochocast-deploy/pull/29),
  [#30](https://github.com/ochocast/ochocast-deploy/pull/30),
  [#31](https://github.com/ochocast/ochocast-deploy/pull/31).
- The demo cluster, built 2026-12-15 and repaired 2026-12-17, and the template review of
  2026-12-16.

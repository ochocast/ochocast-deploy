# Deploying Ochocast: instructions for an AI agent

You are asked to deploy Ochocast with this repository. Everything you need is here and in the
application repository ([ochocast/ochocast](https://github.com/ochocast/ochocast)); this file says
in which order to use it, what to ask the person you work for, what only they can do, and when to
stop. Read [`docs/architecture.md`](docs/architecture.md) once before starting.

## Rules

- **Never weaken the template to get past an error.** Do not turn off TLS, network policies, the
  hardened `securityContext`, secret checks or the chart's refusals. When the chart refuses to
  render, its message says which value is missing: fix the values, not the templates.
- **Secrets never go into Git or into chat.** Let the chart generate them (`helm install`), or have
  the person create them (`kubectl create secret`, Sealed Secrets, SOPS). Never print a Secret's
  content. Under Argo CD or `helm template`, every Secret is given by `existingSecret`
  ([`docs/operations.md`](docs/operations.md#secrets)).
- **Do not edit this repository to fit one site.** Site-specific settings go in a values file the
  person keeps (or their private copy of `infra/scaleway/gitops`). If the template itself is wrong,
  say so and propose a change to it separately.
- **The application version is not yours to pin by commit.** Use the chart's default tag
  (`contract-<N>`), or a `sha-<commit>` tag the person chose ([`docs/versions.md`](docs/versions.md)).
- Upgrades use `helm upgrade --reset-then-reuse-values`, never `--reuse-values`.
- Anything that spends money, creates accounts, changes DNS at a registrar or exposes a service to
  the Internet: ask first, and say what it costs or exposes.

## 1. Ask the person

Ask these at once, with the defaults in brackets, and write the answers down (a values file):

1. **Where**: their laptop to try it [Compose]; one Linux machine they own [`infra/onprem`]; an
   existing Kubernetes cluster [chart]; the reference Scaleway setup [`infra/scaleway`].
2. **Site name**: the hostname users open, and who controls its DNS. For SFU live streaming, a
   second name (`sfu.<host>`). On one machine without DNS, `<ip>.nip.io` works.
3. **HTTPS**: Let's Encrypt (needs the names public and port 80 or DNS-01), their own CA, or a
   certificate they give.
4. **Database**: bundled PostgreSQL [small sites], or a managed/existing PostgreSQL 15 (host, port,
   database, user; the user must be able to create the `uuid-ossp` and `unaccent` extensions).
5. **Storage**: an S3-compatible service (endpoint, region, access key in a Secret, 4 or 5 bucket
   names), or SeaweedFS in the cluster [`infra/onprem` does it].
6. **Login**: bundled Keycloak [default], or their identity provider (OIDC issuer URL, two clients).
   The e-mail addresses of the application's administrators (`admins`, Compose `ADMIN_EMAILS`).
7. **Live streaming**: none; worker pods in the cluster [`sfu.mode=kubernetes`, nodes with public
   IPs and an open UDP range]; worker VMs on Scaleway [`sfu.mode=scaleway`]; their own SFU.
   Recording lives [yes with live streaming]. A TURN relay if viewers sit behind strict firewalls.
8. **Transcoding and subtitles** [yes on `infra/onprem` and Scaleway, whose values turn them on; the
   chart alone has both off; Compose has neither]: on the chart set `transcoding.enabled: true` and
   `transcription.enabled: true` (both need `ingress.tls.enabled: true`). Then the bundled queue
   [default], or their SQS queues (Scaleway Queues, AWS SQS) for durable jobs. Subtitles need 2 to
   4 GB of memory during the nightly batch. Without them, videos play as uploaded.
9. **How changes are applied**: `helm` by hand [default], or GitOps (Argo CD, `infra/scaleway/gitops`).
10. **Images**: the public ones this repository publishes [default], or their own registry (then
    they build, [`docs/operations.md`](docs/operations.md#building-your-own)).

## 2. Choose the path

| Answer to 1 | Follow | Values to start from |
|---|---|---|
| laptop | [`README.md`](README.md#try-it-on-your-computer) | `compose/env.example` (`gen-secrets.sh`) |
| one Linux machine | [`infra/onprem/README.md`](infra/onprem/README.md) | `charts/ochocast/examples/values-onprem.yaml` (filled by `deploy.sh`) |
| existing Kubernetes | [`README.md`](README.md#quick-start-kubernetes), then [`docs/production.md`](docs/production.md) | `values-minimal.yaml`, `values-external.yaml`, the production file in `docs/production.md` |
| Scaleway reference | [`infra/scaleway/README.md`](infra/scaleway/README.md) | `values-scaleway.yaml`, `infra/scaleway/gitops/environments/*` |

Another cloud: the chart path, with that cloud's managed PostgreSQL and S3
([`docs/architecture.md`](docs/architecture.md#equivalent-services)). Only `sfu.mode=scaleway` and the
Terraform in `infra/scaleway` are provider-specific; everything else runs on any Kubernetes.

## 3. Check before installing

```bash
python3 contract/check.py ../ochocast      # only if you build images yourself: the checkout fits this template
kubectl version && kubectl get nodes        # reachable cluster, nodes Ready
kubectl get storageclass                    # a default one (bundled PostgreSQL, SFU state, recorder, Whisper model)
kubectl get ingressclass                    # the className for ingress.className
helm version                                # Helm 3.14+ (or 4)
helm template t charts/ochocast -f <values> >/dev/null   # renders: every required value is there
```

DNS: the site name (and `sfu.<host>`, the S3 name if in the cluster) must resolve to the ingress
before cert-manager can issue certificates. With transcoding, pods must reach the site's public
HTTPS URL (the workers report there): check from a pod when the cluster sits behind NAT.

## 4. Things only the person can do

Ask for them when you reach them, with the exact command or page:

- Create cloud accounts, accept terms, add a payment method, raise quotas (new Scaleway accounts
  have 0 `DEV1-M`).
- Create DNS records at their registrar, unless you were given an API token for it.
- Create the credentials the chart reads (S3 keys, database password, SMTP, queue keys) and the
  Secrets holding them, or give them to you through a channel they choose.
- Trust a private CA on the computers that open the site (`infra/onprem` prints how).
- Make the published image packages public once, if they run their own copy of this repository.
- Approve pull requests on their ops repository (GitOps), and the production promotion.

## 5. Install

Follow the chosen path's README. For the chart, the values file carries the answers of section 1;
the chart's defaults leave transcoding and subtitles off, so if the person said yes to item 8 it
must contain:

```yaml
ingress:
  tls:
    enabled: true
transcoding:
  enabled: true      # bundled queue unless transcoding.queue.mode=external
transcription:
  enabled: true      # nightly subtitles; needs transcoding and an https objectStorage.endpoint
```

Then:

```bash
kubectl create namespace ochocast
helm install ochocast charts/ochocast -n ochocast -f <values> --wait --timeout 15m
helm test ochocast -n ochocast
```

When a step fails, read the pod's events and logs (`kubectl -n ochocast describe pod`, `logs`), then
[`docs/known-issues.md`](docs/known-issues.md). The first start of an empty database takes a few
minutes (`db-migrate` builds the schema).

## 6. Prove it works

Report each item as passed or failed, with what you saw:

1. `helm test` passes (or `infra/onprem/smoke.sh`, or `tests/compose.sh` for Compose).
2. A user signs in (create one in the Keycloak admin console; `helm status` says how to reach it).
   Ask the person for the administrators' e-mail addresses and set `admins` (Compose:
   `ADMIN_EMAILS`, on-premises: `ADMIN_EMAILS=... infra/onprem/deploy.sh`): within 5 minutes of
   signing in, that user also sees the site's administration (the last job of the CronJob
   `<release>-admins` logs `<e-mail> is now an administrator`).
3. A video uploaded from the site plays back. With transcoding: its status reaches `ready` and it
   has renditions (`kubectl logs deploy/ochocast-ffmpeg-transcode -c worker`).
4. Live streaming: a WHIP publish (OBS or `ffmpeg`, the URL is on the track's settings page) is
   seen by a browser viewer. With recording: the armed track's segment appears after the live.
5. Subtitles: start the batch once (`kubectl -n ochocast scale deploy/ochocast-transcript --replicas=1`
   then wait, or wait for the night), and check the video's subtitles; the worker is back to 0 after.
6. `networkPolicy.enabled: true` (with an enforcing CNI) and every check above still passes.

## 7. Stop and ask when

- `contract/check.py` fails: the application needs something this template does not provide yet.
  Do not work around it; report the items ([`docs/versions.md`](docs/versions.md)).
- The chart refuses a configuration and the fix needs a decision (a cost, a public exposure, a
  weaker setting).
- An item of section 6 fails after you checked the known issues.
- A step needs something from section 4.
- Data already exists (a database, buckets, a previous release): read
  [`docs/upgrading.md`](docs/upgrading.md) and [`docs/operations.md`](docs/operations.md#moving-existing-data)
  and confirm before touching it. Take a backup first.

## After the deployment

Tell the person what runs, where, which Secrets they now own, how to upgrade
([`docs/upgrading.md`](docs/upgrading.md)), how versions move ([`docs/versions.md`](docs/versions.md)),
and the go-live checklist in [`docs/production.md`](docs/production.md) if it is for real use.

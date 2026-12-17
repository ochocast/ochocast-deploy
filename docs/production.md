# Running Ochocast in production

What to set and check before a company relies on an Ochocast instance. The chart's defaults are
safe (hardened pods, sign-up closed, backups on, the SFU's internal API closed); the choices
below are the ones only you can make.

## A production values file

Start from this and fill the blanks. It keeps every component replicated except the ones that
cannot be (the SFU control plane and the recorder hold their state in one pod; PostgreSQL is
yours or a managed service).

```yaml
host: live.example.com

image:
  tag: sha-0123456789ab          # the build staging checked (docs/versions.md); empty follows contract-<N>

postgresql:
  mode: external                 # a managed, highly available PostgreSQL 15 with its own backups,
                                 # extensions uuid-ossp and unaccent allowed, no transaction pooler
  external: { host: ..., database: ochocast, username: ochocast, existingSecret: ochocast-db }

objectStorage:
  endpoint: https://s3.example.com
  region: ...
  existingSecret: ochocast-s3
  buckets: { media: ..., miniature: ..., profilePicture: ..., branding: ..., backups: ... }

oidc:
  existingSecret: ochocast-oidc
  bundled:
    existingSecret: ochocast-keycloak
    replicas: 2
    registrationAllowed: false   # accounts from an administrator or your identity provider
    smtp: { host: smtp.example.com, from: no-reply@example.com, existingSecret: ochocast-smtp }
    database: { host: ..., name: keycloak, username: keycloak, existingSecret: ochocast-keycloak-db }

admins: [you@example.com]       # the application's administrators, by e-mail

frontend: { replicas: 2 }
backend: { replicas: 2 }         # or autoscaling.enabled
redis: { mode: bundled }         # or external, for the chat between backend replicas

recorder:                        # needs a StorageClass (its volume keeps lives being recorded)
  enabled: true
  sharedSecret: { existingSecret: recording-shared-secret }

sfu:
  mode: kubernetes               # or scaleway; see "Live streaming capacity"
  controlToken: { existingSecret: sfu-control-token }
  webhookSecret: { existingSecret: sfu-webhook-secret }
  kubernetes:
    host: sfu.live.example.com
    autoscaling: { minReplicas: 2, maxReplicas: 6 }

transcoding:                     # renditions, thumbnails, merged recordings, montages
  enabled: true
  existingSecret: ochocast-transcoding  # dispatchSecret, callbackSecret, accessKey, secretKey
  queue:
    mode: external               # durable jobs: Scaleway Queues or AWS SQS (bundled: in memory)
    external: { endpoint: https://..., region: ..., transcodeQueueUrl: ..., mergeQueueUrl: ..., renderQueueUrl: ..., existingSecret: ochocast-queue }

transcription:                   # nightly subtitles, worker stopped between batches
  enabled: true
  existingSecret: ochocast-transcription  # apiKey, controlToken

internalTLS: { existingSecret: ochocast-internal-tls }  # with Argo CD (operations, "Internal TLS")

ingress:
  className: ...
  tls: { clusterIssuer: letsencrypt }   # or, TLS ended by a load balancer in front: { enabled: false, terminatedUpstream: true }

networkPolicy: { enabled: true } # with a CNI that enforces them, and an ingress controller behind a Service

metrics:
  serviceMonitor: { enabled: true, labels: { release: kube-prometheus-stack } }
  prometheusRule: { enabled: true }
```

Every Secret named there is described in [operations](operations.md#secrets). Keep them in a
secret manager or sealed in Git (Sealed Secrets, SOPS, External Secrets), never in plain values.

## Checklist before go-live

| Area | Check | How |
|---|---|---|
| Identity | Users sign in with the company's accounts | Keycloak admin console > realm `ochocast` > Identity providers (OIDC/SAML: Entra ID, Google Workspace, Okta...). Keep sign-up off. |
| Identity | Password reset and e-mail checks work | `oidc.bundled.smtp`; send a test e-mail from the admin console (Realm settings > Email) |
| Identity | Admins use their own accounts, the bootstrap `admin` is kept in a vault | create admin users in the `master` realm, then rotate the `admin` password |
| Data | A backup was restored, not only taken | operations, "Backups": restore last night's dump on a scratch server and count rows |
| Data | Videos survive a bucket mistake | turn on bucket versioning, or replicate the media bucket to a second provider |
| Data | Backups leave the cluster's failure domain | managed database backups, or the dump bucket on another provider or region |
| Network | Only 443 (and the SFU's UDP range) reach the cluster | firewall or security groups; Kubernetes API restricted to admin addresses |
| Network | Network policies enforced | an enforcing CNI (Cilium, Calico); `networkPolicy.enabled: true`; check a pod outside the release cannot reach the backend |
| Live | Streamers behind company firewalls can publish | a TURN relay: `sfu.turn.bundled` (worker pods), `infra/scaleway/sfu-support` (Scaleway) or your coturn in `sfu.turn`, and OBS tested from such a network |
| Live | Enough SFU capacity for the largest event | load test with `infra/onprem/load.sh`; see below |
| Operations | Alerts reach a person | `ALERT_SLACK_WEBHOOK_URL` and `ALERT_HEARTBEAT_URL` given to `install.sh` (or your own Alertmanager receivers), and the test alert it prints received by the people on call |
| Operations | Upgrades rehearsed | the next chart version applied on staging first (docs/upgrading.md) |
| Operations | Someone owns security updates | watch this repository's releases and its image workflow; move `image.tag` to a newer `sha-` build when the images report fixable critical CVEs |
| Media | Uploads are transcoded, subtitles appear the next morning | upload a short video, check its renditions; after 02:00, check its subtitles (operations, "Transcoding and subtitles") |
| Data | The database user can create the two extensions | `CREATE EXTENSION IF NOT EXISTS unaccent;` as that user, or created beforehand by an administrator |

## Live streaming capacity

WebRTC media does not go through the ingress: browsers and OBS reach the SFU workers directly over
UDP. With `sfu.mode: kubernetes`, workers use their node's network, so:

- open `iceUdpPortMin` to `iceUdpPortMin + maxReplicas * udpPortsPerWorker - 1` (UDP) on the nodes,
  from the Internet or from the company network;
- nodes need addresses viewers can reach (public IPs, or a 1:1 NAT with `publicIP`);
- measured on one 8-core machine (2026-10-19): 4 lives x 60 viewers made the autoscaler go from 1
  to 4 workers in about 75 seconds. Size `maxReplicas` and the nodes from your own load test.

`sfu.mode: scaleway` creates a VM per worker on demand instead (Scaleway only).

A worker being removed (scale-down, upgrade, node drain) stops taking new lives and waits up to
`drainTimeoutSeconds` (2 hours by default) for its current lives to end. Set it above your longest
event. The worker PodDisruptionBudget lets node drains take one worker at a time.

## Availability you can expect

| Component | Survives the loss of a pod or node | Notes |
|---|---|---|
| Site, API, chat | yes with 2+ replicas | the chat reconnects to another backend |
| Sign-in | yes with `oidc.bundled.replicas: 2` | sessions are shared by the Keycloak cluster |
| Database | as your database service | the bundled PostgreSQL is one pod: use a managed or replicated service for production |
| Video upload and playback | as your S3 service | browsers talk to S3 directly |
| Lives on a lost worker | no | its lives stop and their streamers must publish again |
| Recording of a live | no | the shared recorder is one pod (with `sfu.mode=scaleway`, one per worker VM); its volume keeps the file, a restart mid-live ends that segment |
| SFU control plane | briefly | one pod; its state is on a volume, new lives wait for it to restart |

## Not provided

- GPU subtitles: the published transcription image is CPU only (see known issues).
- Several regions or clusters: one instance runs in one cluster.
- Any SLA: this repository is a template. The commitments are yours, with your hosting.

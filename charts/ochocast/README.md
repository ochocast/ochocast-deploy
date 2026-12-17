# Ochocast Helm chart

Deploys the frontend, the backend, Keycloak (or points to yours) and, if you want, a PostgreSQL
server, a Redis for the chat, the SFU control plane with its workers, and the live recorder. The S3
storage is yours: browsers upload videos to it directly, so its CORS must allow `PUT` from the site
and expose `ETag`.

## Install

```bash
kubectl create namespace ochocast
kubectl -n ochocast create secret generic ochocast-s3 --from-literal=accessKey=... --from-literal=secretKey=...
helm install ochocast . -n ochocast -f examples/values-minimal.yaml \
  --set host=live.example.org
helm test ochocast -n ochocast
```

Self sign-up is off: create the first accounts in the Keycloak admin console (`helm status`
prints how to reach it), or connect your company's identity provider. List the application's
administrators in `admins` (e-mail addresses): each gets the role within 5 minutes of its first
sign-in, and nobody is ever demoted by the chart. For a production install,
follow [`docs/production.md`](../../docs/production.md). Upgrading: [`docs/upgrading.md`](../../docs/upgrading.md)
(always `helm upgrade --reset-then-reuse-values`, never `--reuse-values`).

## Examples

| File | Setup |
|---|---|
| `examples/values-minimal.yaml` | PostgreSQL and Keycloak in the release, your S3, no live streaming |
| `examples/values-external.yaml` | managed PostgreSQL, S3, Keycloak and an SFU running on a VM; network policies on |
| `examples/values-scaleway.yaml` | the reference instance: managed PostgreSQL, Keycloak in the release, SFU worker VMs created on Scaleway, lives recorded |
| `examples/values-onprem.yaml` | one machine or a bare-metal cluster: SFU workers in the cluster, autoscaled, private CA |

## Main settings

| Key | Meaning |
|---|---|
| `host` | public hostname: `/` frontend, `/api` and `/socket.io` backend |
| `image.registry`, `image.tag` | the published images and the tested app version by default; set them for your own builds (component `*.image.repository` / `*.image.tag` override) |
| `release.channel`, `image.digests` | `dev` by default; `production` refuses to render without a pinned build and the seven image digests, which it then pulls by digest (`docs/versions.md`, "Release channels") |
| `postgresql.mode` | `bundled` (StatefulSet, one pod, daily dumps to S3) or `external` (`postgresql.external.*`) |
| `postgresql.bundled.backup.*` | schedule and retention of the dumps, in the bucket `objectStorage.buckets.backups` |
| `objectStorage.*` | S3 endpoint, region, Secret with `accessKey`/`secretKey`, bucket names |
| `objectStorage.partChecksum` | `sha256` (default: Scaleway, AWS) or `etag` (S3 services that do not return per-part SHA-256, such as SeaweedFS or MinIO) |
| `oidc.mode` | `bundled` (Keycloak in the release on `<host>/auth`, default) or `external` (`oidc.serverUrl`, `realm`, `existingSecret`) |
| `oidc.bundled.*` | `replicas` (a cluster above 1), `registrationAllowed`, `smtp`, its own `database` |
| `backend.replicas`, `backend.autoscaling` | above 1 needs `redis.mode` (`bundled` or `external`): the chat shares its rooms through Redis |
| `recorder.enabled` | records the lives of armed tracks as segments for the organizer (needs `sfu.mode` other than `none`): one shared pod, or one on each worker VM with `sfu.mode=scaleway` |
| `recorder.sharedSecret.existingSecret` | `RECORDING_SHARED_SECRET`, between the backend and the recorder (generated when empty) |
| `backend.recordingUploadSizeLimit` | node disk each backend pod may use for segments on their way to S3 (20Gi, at least 8Gi) |
| `sfu.mode` | `none`, `external` (`sfu.external.url`), `scaleway` (worker VMs on demand) or `kubernetes` (worker pods, autoscaled) |
| `sfu.controlToken.existingSecret` | the token the SFU's internal API requires (generated when empty) |
| `sfu.webhookSecret.existingSecret` | `SFU_WEBHOOK_SECRET`, for the workers' "live started/stopped" notifications (generated when empty) |
| `ingress.*` | class, annotations, TLS Secret or cert-manager `clusterIssuer` |
| `networkPolicy.enabled` | default-deny policies, only if your CNI enforces them |
| `securityContext.enabled` | non-root, read-only, capability-free containers (on by default) |
| `metrics.*` | ServiceMonitors and alert rules for the Prometheus Operator |

Every key is documented in `values.yaml`; `values.schema.json` and `templates/_checkConfig.tpl`
reject wrong types and missing combinations before anything is applied.

## Notes

- Migrations run in the backend's `db-migrate` init container, once per rollout, under a database
  lock (`files/db-migrate.js`). On an empty database it first runs the migration history in an
  order that works from zero (`files/db-bootstrap.sh`, `files/db-replay.js`).
- Generated secrets (database passwords, Keycloak's client secret and admin password, the SFU control
  token, the recording and webhook secrets) are created once and kept (`helm.sh/resource-policy: keep`). Under Argo CD
  or `helm template`, set the matching `existingSecret`: a generated value would change on every render.
- The bundled Keycloak imports `files/ochocast-realm.json` on its first start (same file as
  Compose). Its admin console is not routed: `helm status` prints the port-forward command and how
  to read the admin password.
- The SFU host only routes what streamers and viewers use (`/whip`, `/viewer`, `/stream-status`,
  `/room/viewers`, `/health`); room creation and room keys go through the backend, which checks the
  user may stream on the track.
- SFU workers drain before they stop: no new lives, then they wait up to
  `sfu.kubernetes.drainTimeoutSeconds` for their current lives to end.

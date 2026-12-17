# Upgrading

## Every upgrade

```bash
helm upgrade ochocast charts/ochocast -n ochocast --reset-then-reuse-values [-f your-values.yaml]
```

Use `--reset-then-reuse-values` (Helm 3.14 or later), never `--reuse-values`: the latter keeps the
previous release's values *and drops the defaults of keys a new chart version adds*, so new
templates render with empty settings and the upgrade fails (or worse, applies). With Argo CD
nothing changes: it renders your values file against the new chart.

Before upgrading:

1. Read the version's entry in [`CHANGELOG.md`](../CHANGELOG.md).
2. Take a fresh database backup (`kubectl -n ochocast create job --from=cronjob/ochocast-postgresql-backup before-upgrade`,
   or a manual snapshot of your managed database): migrations change the schema and are not rolled back.
3. Upgrade staging first, then production with the same chart version and `image.tag`.

During the upgrade, a new backend pod applies the pending migrations (`db-migrate`, under a lock)
and serves before an old one stops. SFU workers being replaced drain: they finish their lives first.

Rolling back: `helm rollback` restores the previous manifests but not the database. If the new
version migrated the schema, restore the backup taken in step 2 instead (operations, "Backups").

## From chart 0.6 to 0.7

Video montages need a third queue. With the bundled queue (on-premises, `transcoding.queue.mode=bundled`)
and Compose nothing is to do: the queue gets it at the upgrade. With an external queue the chart
refuses to render until you either:

- create a `render` queue with its dead-letter queue, like the merge queue (visibility timeout 3900 s,
  the same `maxReceiveCount`), allowed to the backend's key (send) and the relays' key (receive), and
  set `transcoding.queue.external.renderQueueUrl` (and `renderDeadLetterQueueUrl` for the alert).
  With `infra/scaleway/queues`: `tofu apply` adds `ochocast-<env>-render` and its dead-letter queue,
  then output `chart_values` gives the URL. Scaleway keys reach every queue of their project: no new key;
- or set `transcoding.render.enabled=false`: saving a montage then answers 503.

The render worker needs disk for about three times the largest original
(`transcoding.render.workDirSizeLimit`, 20 GiB for the default `maxSourceBytes` of 5 GiB).

## From chart 0.5 to 0.6

0.6 makes every feature work from an empty database and on every path (chart, Compose, on-premises,
the Scaleway reference). The default image tag stays `contract-1`.

| Your release | Add to its values |
|---|---|
| `transcoding.queue.mode: external` | `transcoding.queue.external.maxReceiveCount` = your queues' redrive policy (5 if made by `infra/scaleway/queues`). The chart now sets the backend's job pacing (`transcoding.jobs`) and refuses values that would send a job twice |
| `transcoding.enabled` with `ingress.tls.enabled: false` | refused now, even with an https `transcoding.backendUrl`: the backend's public URL must be https (known issues) |
| live viewers behind strict firewalls | `sfu.turn` (URLs and a Secret), in both SFU modes |
| first administrator | `admins: [e-mail, ...]`: promoted within 5 minutes of their first sign-in, never demoted |
| `metrics.serviceMonitor` / `prometheusRule` with transcoding | nothing: the relays expose queue depths on port 9100 and three alerts watch them. External queues: give the dead-letter queue URLs to be alerted on failed jobs |

Other changes you will see:

- An empty database is now built by the application's own migrations, as production was, instead of
  from the entities with every migration marked as applied. Installs made from an empty database
  with an older chart miss what only migrations create: the content search tables, the
  `transcription_runtime` table (nightly subtitles) and some indexes. `db-migrate` creates them at
  the next rollout (`db-search-schema.js`, `db-repair.js`), and logs each one; nothing else changes.
  Then rebuild the search index once (operations, "Transcoding and subtitles").
- With `transcription.enabled`, the subtitle worker becomes a StatefulSet: the upgrade removes the
  old Deployment and its model volume claim, and the model downloads once more at the next batch.
  Under Argo CD, `ignoreDifferences` on the worker now names `kind: StatefulSet`
  (`infra/scaleway/gitops/applications.yaml`).
- The Scaleway reference (`infra/scaleway`): worker nodes become `DEV1-XL` with 100 GB volumes, and a
  `queues/` module creates the Scaleway Queues. On a cluster already applied, the new worker type and
  volume size **replace the worker nodes**: drain and replace them one at a time, or keep your
  current values in `terraform.tfvars` and add a node pool for the media workers.

## From chart 0.4 to 0.5

0.5 stops pinning an application commit. The default image tag is `contract-1`, the newest build of
the application's `main` that fits this template and passed its tests ([`versions.md`](versions.md)),
pulled `Always`. Builds are tagged `sha-<12 characters>`; tags published before (the full commit) are
not removed.

| Your release | Add to its values |
|---|---|
| sets `image.tag` to a commit | nothing required: it keeps that build. To follow the application, remove it (or set `contract-1`); to pin, use a `sha-` tag |
| Argo CD, production | pin `image.tag: sha-<commit>` checked on staging: an unpinned release takes a new build at its next pod restart. Better, `release.channel: production` with the build in `release.yaml` written by `promote-stable.yml`, as `infra/scaleway/gitops` does (`docs/versions.md`, "Release channels") |
| `postgresql.mode: external` | nothing, if the database user can create extensions. Otherwise create `unaccent` (needed by search) as an administrator before upgrading |
| turns on `transcoding.enabled` (new) | `ingress.tls.enabled` (an https `transcoding.backendUrl` alone is not enough: the backend's public URL must be https). Under Argo CD: `transcoding.existingSecret` (keys `dispatchSecret`, `callbackSecret` of 32+ characters, `accessKey`, `secretKey`) and `internalTLS.existingSecret` |
| turns on `transcription.enabled` (new) | `transcoding.enabled` and an https `objectStorage.endpoint`. Under Argo CD: `transcription.existingSecret` (`apiKey`, `controlToken`, 32+ characters), and `ignoreDifferences` on the worker's replicas |

Other changes you will see:

- With `transcoding.enabled`, new uploads are transcoded; videos uploaded before stay as they were.
  Merging recording segments works.
- `image.pullPolicy` defaults to empty: `Always` for `contract-*` tags, `IfNotPresent` for the others.

## From chart 0.3 to 0.4

0.4 needs the application at `ochocast/ochocast@fd9edca` (#179) or later: recordings are now started by the
SFU for armed tracks and stored as segments, and the recorder uses a shared secret instead of Keycloak.
The old recording API is gone (`/recordings/start`, `/recordings/stop`), so older images do not work
with this chart, nor newer images with an older one.

| Your release | Add to its values |
|---|---|
| Argo CD or `helm template`, recording on | `recorder.sharedSecret.existingSecret` and `sfu.webhookSecret.existingSecret`: sealed Secrets with a random value under `secret` |
| `sfu.mode: external`, recording on | `sfu.webhookSecret.existingSecret` with the `SFU_WEBHOOK_SECRET` of your workers. Set their `BACKEND_URL` to your site's public URL |
| `backend.recordingUrl` (a recorder of your own) | `recorder.sharedSecret.existingSecret` with its `RECORDING_SHARED_SECRET` |
| `sfu.mode: scaleway`, recording on | re-apply `infra/scaleway/sfu-support` first: it opens the recorder port (8083) of the workers to the cluster nodes. Without it, recordings of lives on new workers cannot start |

Other changes you will see:

- With `sfu.mode: scaleway` each worker VM runs its own recorder: the upgrade removes the recorder pod
  and deletes its volume. Before upgrading, check that no live is being recorded and that the volume
  holds nothing you need.
- Worker pods call the backend on the site's public URL: nodes must resolve and trust it. If they
  cannot, and network policies are off, set `sfu.kubernetes.backendUrl`.
- `recorder.existingSecret` and the `recorderPassword` key of `oidc.bundled.existingSecret` are no
  longer read: remove them.
- New realms have no `recorder` user, and `nest-back` no longer allows the password grant. Existing
  realms keep both, since the realm file is only read on Keycloak's first start. Nothing uses them
  now: in the admin console, delete the user and turn off "Direct access grants" on `nest-back`.
- Each backend pod can use up to 20 GiB of node disk for segments (`backend.recordingUploadSizeLimit`).
- Tracks are not armed by the upgrade: an organizer arms each track to record its lives.

## From chart 0.2 to 0.3

0.3 changes how a *new* bundled database is laid out; it does not touch an existing one, so an
existing release must say which layout it has:

| Your release | Add to its values |
|---|---|
| `postgresql.mode: bundled`, installed with chart 0.2 or older | `postgresql.bundled.superuser: ochocast` and `oidc.bundled.database.dedicated: false` |
| `postgresql.mode: external` with the bundled Keycloak | nothing required. To move Keycloak to its own database later, export the realm (operations, "Moving existing data") and set `oidc.bundled.database.*` |
| anything with `sfu.mode: external` | `sfu.controlToken.existingSecret`: a Secret with the `SFU_CONTROL_TOKEN` your control plane now uses |
| Argo CD or `helm template` with `sfu.mode` `scaleway` or `kubernetes` | `sfu.controlToken.existingSecret` (sealed), as for the other generated Secrets |

`infra/onprem/deploy.sh` detects a 0.2 database and sets the first row by itself.

Other changes you will see:

- The application images are those of `ochocast/ochocast@65eddd5` or later: the SFU's internal API
  now requires `SFU_CONTROL_TOKEN`, and speakers get the stream key from the backend. Older
  application images do not work with this chart's SFU routes.
- Self sign-up is off for new installs (`oidc.bundled.registrationAllowed`). Existing realms keep
  their setting: the realm file is only read on Keycloak's first start.
- The backend no longer migrates at startup: the `db-bootstrap` init container is now `db-migrate`.
- Every pod runs with the hardened `securityContext`. On a platform that assigns user IDs itself
  (OpenShift), set `securityContext.enabled: false`.
- Bundled PostgreSQL is dumped to `objectStorage.buckets.backups` every night. The release's S3 key
  must be allowed to create or write that bucket, or set `postgresql.bundled.backup.enabled: false`.

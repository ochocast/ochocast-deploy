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

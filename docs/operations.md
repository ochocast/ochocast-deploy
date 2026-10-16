# Operations

## Images

This repository publishes the five images, built for amd64 and arm64 from the application
commit in `charts/ochocast/Chart.yaml` (`appVersion`):
`ghcr.io/ochocast/ochocast-deploy/{ochocast-frontend,ochocast-backend,sfu-controlplane,sfu,live-recorder}:<commit>`.
They are the chart's defaults, so a plain install needs no build and no registry of your own.

To move to another application version, change `appVersion` in a pull request: on merge,
`.github/workflows/images.yml` builds and publishes that commit, and CI tests Compose against it.
The first time a package is published it is private: an organisation admin makes each of the five
packages public once (package settings > visibility).

### Building your own

To run a modified application, build the images and push them to a registry you control. The chart
expects `<registry>/<name>:<tag>` with these names:

```bash
REGISTRY=ghcr.io/your-org TAG=$(git -C ochocast rev-parse --short=12 HEAD)
docker build -t $REGISTRY/ochocast-frontend:$TAG ochocast/frontend
docker build -t $REGISTRY/ochocast-backend:$TAG  ochocast/backend
docker build -t $REGISTRY/sfu-controlplane:$TAG  -f ochocast/sfuServer/Dockerfile.controlplane ochocast/sfuServer
docker build -t $REGISTRY/sfu:$TAG               -f ochocast/sfuServer/Dockerfile.sfu ochocast/sfuServer
docker build -t $REGISTRY/live-recorder:$TAG     ochocast/liveRecoder
for i in ochocast-frontend ochocast-backend sfu-controlplane sfu live-recorder; do docker push $REGISTRY/$i:$TAG; done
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
| `ochocast-s3` | `accessKey`, `secretKey` | S3 key pair |
| `ochocast-oidc` (generated with the bundled Keycloak) | `clientSecret` | secret of the backend Keycloak client (`oidc.existingSecret`) |
| `ochocast-keycloak` (bundled Keycloak, generated) | `adminPassword`, `recorderPassword` | users `admin` and `recorder` (`oidc.bundled.existingSecret`) |
| `sfu-controlplane` (`sfu.mode=scaleway` only) | `SCW_ACCESS_KEY`, `SCW_SECRET_KEY`, `SCW_DEFAULT_PROJECT_ID`, `TURN_SERVER`, `TURN_USERNAME`, `TURN_PASSWORD`, optional `SFU_REGISTRY_USERNAME`, `SFU_REGISTRY_PASSWORD` | all but the registry pair are outputs of `infra/scaleway/sfu-support`: a key limited to Instances in the SFU project |

Create them however you like: `kubectl create secret`, Sealed Secrets (used by
`infra/scaleway/gitops`), SOPS, External Secrets. With Sealed Secrets:

```bash
kubectl create secret generic ochocast-s3 -n production \
  --from-literal=accessKey=... --from-literal=secretKey=... --dry-run=client -o yaml \
  | kubeseal --format yaml > infra/scaleway/gitops/environments/production/sealed/ochocast-s3.yaml
```

Sealed Secrets only decrypt in the cluster whose key sealed them: back that key up
(`infra/scaleway/platform/install.sh` prints the command) or you cannot restore the cluster.

## First start and upgrades

- On an **empty database**, the backend's `db-bootstrap` step creates the schema from the code and
  marks every migration as applied (see known issues). It does nothing afterwards.
- On **every start**, the backend applies pending migrations, then listens. The chart runs a single
  backend replica, so two migrations never run at once.
- Existing databases (for example the original Ochocast production) are untouched by the bootstrap:
  it only acts when no migration has ever been recorded.

## Moving existing data

The databases are small: almost all the volume is video in the media bucket. Copy the buckets
first, since that is the long part.

```bash
pg_dump --no-owner --no-acl "$OLD_DSN" | psql "$NEW_DSN"      # restore into the new empty database
rclone sync old-s3:prod-media new-s3:example-production-media  # once per bucket
```

Restore the dump before the first backend start, so the bootstrap sees an initialised database.
Keycloak users live in Keycloak's database (with the bundled Keycloak: the schema `keycloak` of the
application database, so the dump above carries them). From a separate Keycloak, export the realm with users
(`kc.sh export --file realm.json --realm <realm> --users realm_file`) on the old server and import it on the new one.

## Backups

| What | How |
|---|---|
| PostgreSQL | managed service backups, or `pg_dump` on a schedule for the bundled mode. Test a restore. |
| S3 | bucket versioning or `rclone sync` to a second provider |
| Keycloak | bundled: inside the PostgreSQL backup (schema `keycloak`); otherwise its database, or a realm export |
| Sealed Secrets key, Terraform state | encrypted, outside Git |

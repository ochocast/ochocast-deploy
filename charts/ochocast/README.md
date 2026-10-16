# Ochocast Helm chart

Deploys the frontend, the backend, Keycloak (or points to yours) and, if you want, a single-pod
PostgreSQL, the SFU control plane and the live recorder. The S3 storage is yours: browsers upload
videos to it directly, so its CORS must allow `PUT` from the site and expose `ETag`.

## Install

```bash
kubectl create namespace ochocast
kubectl -n ochocast create secret generic ochocast-s3 --from-literal=accessKey=... --from-literal=secretKey=...
helm install ochocast . -n ochocast -f examples/values-minimal.yaml \
  --set host=live.example.org
helm test ochocast -n ochocast
```

## Examples

| File | Setup |
|---|---|
| `examples/values-minimal.yaml` | PostgreSQL and Keycloak in the release, your S3, no live streaming |
| `examples/values-external.yaml` | managed PostgreSQL, S3, Keycloak and an SFU running on a VM; network policies on |
| `examples/values-scaleway.yaml` | the reference instance: managed PostgreSQL, Keycloak in the release, SFU worker VMs created on Scaleway, lives recorded |

## Main settings

| Key | Meaning |
|---|---|
| `host` | public hostname: `/` frontend, `/api` and `/socket.io` backend |
| `image.registry`, `image.tag` | the published images and the tested app version by default; set them for your own builds (component `*.image.repository` / `*.image.tag` override) |
| `postgresql.mode` | `bundled` (StatefulSet, no HA) or `external` (`postgresql.external.*`) |
| `objectStorage.*` | S3 endpoint, region, Secret with `accessKey`/`secretKey`, bucket names |
| `oidc.mode` | `bundled` (Keycloak in the release on `<host>/auth`, default) or `external` (`oidc.serverUrl`, `realm`, `existingSecret`) |
| `objectStorage.partChecksum` | `sha256` (default: Scaleway, AWS) or `etag` (S3 services that do not return per-part SHA-256, such as SeaweedFS or MinIO) |
| `recorder.enabled` | records lives and publishes them as videos (needs `sfu.mode` other than `none`) |
| `sfu.mode` | `none`, `external` (`sfu.external.url`) or `scaleway` (`sfu.scaleway.*`) |
| `ingress.*` | class, annotations, TLS Secret or cert-manager `clusterIssuer` |
| `networkPolicy.enabled` | default-deny policies, only if your CNI enforces them |

Every key is documented in `values.yaml`; `values.schema.json` and `templates/_checkConfig.tpl`
reject wrong types and missing combinations before anything is applied.

## Notes

- The backend's `db-bootstrap` init container builds the schema of an empty database, then does
  nothing on later starts (`files/db-bootstrap.sh`).
- Generated secrets (bundled PostgreSQL password, bundled Keycloak's client secret, admin and
  recorder passwords) are created once and kept (`helm.sh/resource-policy: keep`). Under Argo CD or
  `helm template`, set the matching `existingSecret`: a generated value would change on every render.
- The bundled Keycloak keeps its data in the schema `keycloak` of the application database and
  imports `files/ochocast-realm.json` on its first start (same file as Compose). Its admin console
  is not routed: `helm status` prints the port-forward command and how to read the admin password.
- `backend.replicas` is 0 or 1: each replica runs the migrations at startup, and the chat only
  works within one replica (see `docs/known-issues.md`).

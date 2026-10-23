# Architecture and building blocks

## Components

| Component | What it does | Image (built from github.com/ochocast/ochocast) | Needs |
|---|---|---|---|
| frontend | React single-page app served by nginx. Reads its settings at container start (`frontend/env.sh` writes `window._env_`), so one image fits every deployment. | `frontend/Dockerfile` | nothing at runtime |
| backend | NestJS REST API under `/api` and the chat (socket.io on `/socket.io`). Runs pending database migrations at startup. | `backend/Dockerfile` | PostgreSQL, S3, Keycloak |
| PostgreSQL | Application data. Version 15. | `postgres:15` | a volume |
| S3 storage | Videos, thumbnails, profile pictures, branding (4 buckets). Browsers upload videos in parts and download files through pre-signed URLs. | any S3-compatible service | public URL reachable by browsers |
| Keycloak | Login (OIDC). A public client for the browser, a confidential client for the backend and the recorder. Bundled by Compose and by the chart (`oidc.mode: bundled`), or yours. | `quay.io/keycloak/keycloak` | a database (bundled: a schema of the application database) |
| SFU control plane | Creates rooms, routes streamers (WHIP) and viewers to a worker. On Scaleway it can also create and delete worker VMs on demand. | `sfuServer/Dockerfile.controlplane` | workers |
| SFU worker | Relays WebRTC media (Pion). Registers itself with the control plane. | `sfuServer/Dockerfile.sfu` | public IP, open UDP range |
| coturn | Relays media for viewers behind restrictive networks. Optional. | Ubuntu package | public IP, UDP 3478 and a relay range |
| live recorder | Records a live to MP4 and publishes it as a video through the API. Optional: `compose/sfu.yml`, chart `recorder.enabled`. | `liveRecoder/Dockerfile` | the SFU (WebRTC viewer), Keycloak (user `recorder`), a disk |

## Traffic

| From | To | Port / path | Purpose |
|---|---|---|---|
| Browser | ingress or proxy | 443 `/` | frontend |
| Browser | ingress or proxy | 443 `/api` | REST API |
| Browser | ingress or proxy | 443 `/socket.io` | chat (websocket) |
| Browser | Keycloak | 443 | login pages, tokens |
| Browser | S3 | 443 | pre-signed downloads |
| Browser, OBS | SFU control plane | 443 `/whip`, `/viewer`, `/stream-status`, `/room/viewers` | WHIP, viewer signalling, live status (the only public SFU routes) |
| Browser | ingress or proxy | 443 `/api/tracks/<id>/live-room` | a speaker's room key, through the backend |
| Browser, OBS | SFU worker | UDP range | media |
| Backend | PostgreSQL | 5432 | SQL |
| Backend | S3 | 443 | uploads |
| Backend | Keycloak | 443 | realm keys (token validation) |
| Backend | SFU control plane | internal (or 443 with an external SFU) | room creation, room keys, recorder discovery, with `SFU_CONTROL_TOKEN` |
| Backend | Redis | 6379 | chat between backend replicas (optional) |
| SFU worker | SFU control plane | internal, or 443 for Scaleway worker VMs | registration, heartbeat every 5 s, with `SFU_CONTROL_TOKEN` |
| SFU control plane | worker | signalling port | proxies WHIP and viewer requests |

## Settings each component reads

Frontend: `REACT_APP_API_URL`, `REACT_APP_API_PORT`, `REACT_APP_AUTHORIZATION_ENDPOINT`
(the realm issuer URL), `REACT_APP_CLIENT_ID`, `REACT_APP_REDIRECT_URI`,
`REACT_APP_SFU_CONTROL_PLANE_URL`.

Backend: `PORT`, `NODE_ENV`, `PUBLIC_API_URL`, `PG_HOST`, `PG_PORT`, `PG_DATABASE`,
`PG_USERNAME`, `PG_PASSWORD`, `AUTH_SERVER_URL`, `AUTH_REALM`, `AUTH_CLIENT_ID`, `AUTH_SECRET`,
`KEYCLOAK_TOKEN_VALIDATION`, `STOCK_SERVER_URL`, `STOCK_REGION`, `STOCK_CLIENT_ID`,
`STOCK_SECRET`, `STOCK_MEDIA_BUCKET`, `STOCK_MINIATURE_BUCKET`, `STOCK_PROFILE_PICTURE_BUCKET`,
`STOCK_BRANDING_BUCKET`, `CONTROL_PLANE_URL`, `SFU_CONTROL_TOKEN`, `CORS_ALLOWED_ORIGINS`, and
optionally `REDIS_URL`, `RECORDING_VM_URL`,
`UPLOAD_CHECKSUM_MODE`, and for transcoding (off here) `TRANSCODING_QUEUE_PROVIDER` and its settings.

The chart and the Compose file set all of them; you only give hostnames and Secrets.

## Contract of each building block

What you must provide if you bring your own instead of using the template's.

| Block | Must offer | Check |
|---|---|---|
| Kubernetes | A supported version, a default StorageClass (for bundled PostgreSQL and SFU state), an ingress controller. A CNI that enforces NetworkPolicy if you enable them. | `kubectl get nodes`, `kubectl get storageclass` |
| Ingress + TLS | Routes `/`, `/api`, `/socket.io` of one host, websockets allowed, large request bodies for video uploads. | `helm test` |
| PostgreSQL | Version 15, one database and one non-admin user owning it, reachable from the backend, backed up. | `psql -c 'select 1'` from the cluster |
| S3 | Path-style addressing, pre-signed URLs and multipart uploads, a public URL browsers can reach, CORS allowing `GET` and `PUT` from your site's origin and exposing `ETag`, 4 buckets. | upload and play a video |
| Keycloak | A realm with: public client (standard flow, PKCE S256, redirect `https://<host>/*`, web origin `https://<host>`), confidential client with a secret for the backend. Admin console not public. See `compose/keycloak/ochocast-realm.json`. | `/realms/<realm>/.well-known/openid-configuration` answers |
| SFU | A control plane URL the browser and backend reach, and at least one registered worker with a public IP and an open UDP range. | `POST /room/create` returns `ready` |
| TURN | Optional. coturn with long-term credentials, UDP/TCP 3478 and a relay range. | a Trickle ICE test lists a `relay` candidate |

## Equivalent services

| Block | Scaleway (reference) | AWS | Google Cloud | Azure | OVHcloud | Self-hosted |
|---|---|---|---|---|---|---|
| Kubernetes | Talos on Instances (this repo) or Kapsule | EKS | GKE | AKS | Managed Kubernetes | Talos, k3s, RKE2 |
| PostgreSQL | Managed Database | RDS | Cloud SQL | Azure Database for PostgreSQL | Public Cloud Databases | chart `bundled` mode, CloudNativePG |
| S3 | Object Storage | S3 | Cloud Storage (HMAC keys) | none native: run SeaweedFS or Garage | Object Storage | SeaweedFS, Garage, Ceph RGW |
| Keycloak | VM or pod | pod or EC2 | pod | pod | pod | Keycloak operator, Compose file here |
| SFU autoscaling | worker VMs on demand (`sfu.mode=scaleway`) | worker pods, HPA on CPU (`sfu.mode=kubernetes`, nodes with public IPs) | same | same | same | worker pods, HPA on CPU (`sfu.mode=kubernetes`, [`infra/onprem/`](../infra/onprem/)) |
| DNS | Domains and DNS | Route 53 | Cloud DNS | Azure DNS | OVHcloud DNS | any |
| Registry | Container Registry | ECR | Artifact Registry | ACR | Managed Private Registry | Harbor, ghcr.io |

WebRTC needs public IPs and open UDP ports on the SFU workers: an HTTP load balancer is not enough.

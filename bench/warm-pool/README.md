# Warm pool prototype: a whole platform in under a minute

A prototype, not part of the template's install path. It answers one question: how fast can a
complete Ochocast platform (its own Kubernetes API, Argo CD deploying it, every application up, the
autoscalers reading CPU) be handed out, when everything that does not belong to one tenant is done
ahead of time?

- **The pool** (`host-up.sh`, once): a host cluster with Traefik, metrics-server and local storage
  (k3d here, the Scaleway cluster in production), a registry with the chart, Argo CD at the version
  `infra/scaleway/platform/install.sh` pins, an ApplicationSet, and every image already on the
  nodes.
- **A claim** (`claim.sh <n>`, timed): a [vcluster](https://www.vcluster.com) (a Kubernetes API
  server of its own, its pods scheduled on the host's nodes), the tenant's Secrets and test S3, then
  one cluster Secret in Argo CD. The ApplicationSet turns that Secret into an Application, and Argo
  CD installs the chart into the tenant.

```bash
bench/warm-pool/host-up.sh            # the pool (k3d, Argo CD, images); then one warm-up claim:
bench/warm-pool/claim.sh 0 keep       # pulls the public images (vcluster, Postgres, Keycloak...) once
OUT=claims.csv bench/warm-pool/claim.sh 1   # timed, released after
OUT=claims.csv bench/warm-pool/run.sh 3     # alternates empty-pool and pre-started claims
k3d cluster delete ochocast-pool && docker rm -f ochocast-pool-registry   # remove the pool
```

On a GitHub runner (4 vCPU, 16 GB, free for this public repository), the workflow
`.github/workflows/warm-pool-bench.yml` runs `cold.sh` then `run.sh` and writes the results to the run's
summary: `gh workflow run warm-pool-bench.yml --ref perf/warm-pool-prototype -f rounds=3`.

Needs k3d, kubectl, helm, jq, openssl, python3 and the application's images built locally
(`docker compose -f docker-compose.yml -f sfu.yml build` in `compose/`, tagged as `tests/k3d.sh`
expects), host ports 80 and 5055 free. `POOL_DIR` (default `bench/warm-pool/.pool`) holds the
pool's kubeconfig, never your `~/.kube/config`.

## What a tenant runs

The shape of `tests/k3d.sh`: two backends sharing the chat through Redis, PostgreSQL, Keycloak with
the realm imported, the frontend, the SFU control plane and one SFU worker, the recorder, a
SeaweedFS S3 with its buckets. Autoscaling on: frontend (1 to 4), backend (2 to 6), SFU workers.
Left out: the TURN relay, a second Keycloak, transcoding and subtitles, TLS (no certificates).

**Ready** means all of: Argo CD reports the application Synced and Healthy; the site answers 200 on
its public name through the host's Traefik; Keycloak serves the ochocast realm with the public
issuer; every HPA of the tenant shows a current CPU value.

## Results

2026-12-15, Apple M1 Pro with 16 GB, Docker Desktop (10 CPUs, 8 GB), one k3d node, application images
`contract-1`. **The Mac was swapping hard (16 of 17 GB of swap in use, other apps open) and went to
sleep several times**, so these are upper bounds, not what the design can do. `claim.sh` now flags a
run during which the Mac slept and leaves it out of the CSV.

Pool warm-up (`host-up.sh`, once): k3d 26 s, image import 80 s, chart 4 s, Argo CD 59 s, then a
warm-up claim to pull the public images.

| Claim on an empty pool (vcluster started on the clock) | claim 1 | claim 10 | claim 20 |
|---|---|---|---|
| vcluster API answering | 101.9 | 78.4 | 152.3 |
| Secrets and test S3 created | 103.9 | 79.5 | 154.7 |
| Argo CD application created (ApplicationSet) | 105.7 | 80.7 | 156.4 |
| site 200 through the host's Traefik | 122.6 | 95.0 | 183.4 |
| Keycloak issuer served | 305.6 | 206.8 | 271.6 |
| every HPA reading CPU | 240.2 | 210.3 | 287.9 |
| Argo CD Synced and Healthy | 325.8 | 207.6 | 272.7 |
| **ready** | **325.8 s** | **210.3 s** | **287.9 s** |

Claim 20 ran with the pool's Keycloak image and a 2 CPU limit (below); claims 1 and 10 with the
chart's. On a pool whose vcluster was already started (`pool-fill.sh`, claims 11 and 21), the Argo
CD application existed **4.2 s and 6.3 s** after the claim started and the site answered at 21 s
in claim 11; both runs then crossed a sleep of the Mac and did not finish within 15 minutes, so
they have no ready time.

Where the time goes:

- **The vcluster's start, 78 to 152 s.** Mostly its init container copying the Kubernetes binaries
  out of their image (60 s in claim 1's events), then its API server and syncer. A deeper pool
  (`pool-fill.sh`) takes all of it off the claim.
- **Argo CD: about 2 s** from the cluster Secret to the Application, then the chart's objects.
- **Keycloak's first start, 115 to 200 s after the application exists**, against about 13 s with
  Compose on a quiet machine (`bench/README.md`): its schema on an empty database and the realm
  import, here on a swapping machine with a 1 CPU limit. The chart's stock image also rebuilds
  Keycloak at each start (about 10 s measured here); `keycloak/Dockerfile` bakes the chart's build
  options in, which `start` then reuses.
- **The HPAs read CPU** once metrics-server has scraped the new pods (15 to 60 s after they start).

What a claim cannot avoid, with the tenant's data created at claim time: Keycloak's schema and realm
import (about 13 s quiet) after PostgreSQL's init (about 3 s), so **about 20 to 30 s** with a
pre-started vcluster, on a machine with room (estimate, not measured here). Below that, the tenant
must be filled before it is claimed: the pool holds tenants already deployed, each with its own
Secrets made when it was filled, and a claim only hands one over (its name, DNS, its admin
password), seconds. The deploy then happens while the pool refills, at the speed measured above.

## What made it work

- The tenant's Ingresses are synced to the host, whose Traefik serves every tenant's site.
- The tenant's HPAs read pod CPU from the host's metrics-server (`integrations.metricsServer`).
- The tenant's pods reach its public names through the host's Traefik, replicated into the tenant
  as `default/host-traefik`, with a rewrite in the tenant's CoreDNS (as `tests/k3d.sh` does).
- Argo CD renders with `helm template`: every Secret the chart would generate is named in
  `tenant-values.yaml` and created by the claim. Here with random values made by the script and never
  printed, which is acceptable only because the tenant is thrown away; a real pool would generate
  them inside the cluster (AGENTS.md, rule 4).
- Teardown deletes the tenant's pods without a graceful stop: the backend's takes minutes, and its
  load slowed the next claim.
- The SeaweedFS Service exposes the master's and filer's gRPC ports (19333, 18888): `weed shell`
  needs them, and without them the bucket Job hangs.

## Limits

- Not shown: the 15 to 40 s target. Two things got in the way on this machine: memory (the Mac
  swapped through every run) and sleep. Run it again on a machine with 16 GB free for Docker, or on
  a cloud VM.
- In both pre-started claims the backend's HPA still showed `<unknown>` when the run stopped (one
  backend pod of the two it asks for). Not explained yet; the cold claims' HPAs all read CPU.
- One machine. The tenants share its nodes: a tenant is isolated by its own API server, namespaces
  and network policies on the host, not by its own machines. Its pods with `hostNetwork` (SFU
  workers) share the node's ports with other tenants.
- The pool costs what it holds while idle. On Scaleway that is the cluster and its nodes, plus a
  managed database per tenant if PostgreSQL moves out of the cluster.
- Not measured on Scaleway. The comparison with a deploy from an empty Scaleway project uses the
  25 to 35 min estimate, not a measurement.

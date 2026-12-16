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

### GitHub runner, 2026-12-16 (the reference numbers)

[Run 49834395879](https://github.com/ochocast/ochocast-deploy/actions/runs/49834395879): `ubuntu-latest`
(4 vCPU, 16 GB), one k3d node, images built from `ochocast/ochocast` `main`, load average below 2
before each claim. Seconds from the start of each step.

**From nothing** (`cold.sh`): host cluster and registry 22.6, images imported 66.0, chart 67.3,
Argo CD 94.1, then the first claim with every public image pulled: **263 s** in all
(94 s of pool, 169 s of claim).

| Claim | API | app created | site 200 | Keycloak issuer | Synced/Healthy | HPAs reading CPU | **ready** |
|---|---|---|---|---|---|---|---|
| 1, empty pool, images pulled | 40.8 | 42.5 | 48.9 | 81.4 | 112.4 | 165.6 | **165.6** |
| 10, empty pool | 24.0 | 25.0 | 31.0 | 74.4 | 95.5 | 147.9 | **147.9** |
| 12, empty pool | 26.1 | 27.2 | 33.5 | 76.0 | 96.7 | 149.8 | **149.8** |
| 14, empty pool | 26.8 | 27.8 | 34.2 | 66.5 | 102.3 | 150.9 | **150.9** |
| 11, vcluster pre-started | 0.3 | 1.2 | 8.5 | 40.6 | 70.2 | 123.7 | **123.7** |
| 13, vcluster pre-started | 0.4 | 1.3 | 7.6 | 55.3 | 75.5 | 123.8 | **123.8** |
| 15, vcluster pre-started | 0.4 | 1.3 | 6.3 | 39.6 | 70.4 | 124.2 | **124.2** |

Medians: **150 s** on an empty pool, **124 s** with the vcluster pre-started. Each claim ran alone,
after the previous tenant was gone.

Where the time goes, pre-started:

- **Argo CD: 1 s** from the cluster Secret to the Application; the chart's objects, Deployments and
  HPAs included, exist seconds later. The site answers through the host's Traefik at **6 to 9 s**.
- **Keycloak's first start: 40 to 55 s** (its schema on an empty database and the realm import, after
  PostgreSQL's init). It is the last pod to become ready, so Argo CD reports Healthy at 70 to 75 s.
- **The HPAs show a CPU value at 124 s**, about 122 s after the application exists, in every claim,
  pre-started or not. Not explained yet. One part is known: the backend's Deployment sets no
  `replicas`, so it starts with 1 pod and its HPA (minimum 2) adds the second, which must start and be
  sampled by metrics-server before the HPA shows a value. Per-HPA timestamps would tell the rest. The
  autoscalers exist from the first seconds; this is when they first have a number to act on.
- **The vcluster's start: 24 to 27 s** on an empty pool. A pool that keeps one started removes it.

Below that, the tenant must be filled before it is claimed: the pool holds tenants already
deployed, each with its own Secrets made when it was filled, and a claim only hands one over (its
name, DNS, its admin password), seconds. The deploy then happens while the pool refills, at the
times above. Not built here.

### The Mac, 2026-12-15 (upper bounds)

Apple M1 Pro with 16 GB, Docker Desktop (10 CPUs, 8 GB). The Mac swapped hard (16 of 17 GB of swap)
and slept several times: empty-pool claims took 326, 210 and 288 s, and both pre-started claims
crossed a sleep. `claim.sh` now flags a claim during which the Mac slept and leaves it out of the CSV.
The pool's Keycloak image (`keycloak/Dockerfile`) comes from that run: the chart's stock image
rebuilds Keycloak at each start, about 10 s.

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

- Not reached: 15 to 40 s to ready. With the tenant deployed at claim time, Keycloak's first start
  and the HPAs' first CPU value set the floor (about 70 s and 124 s on the runner).
- One machine. The tenants share its nodes: a tenant is isolated by its own API server, namespaces
  and network policies on the host, not by its own machines. Its pods with `hostNetwork` (SFU
  workers) share the node's ports with other tenants.
- The pool costs what it holds while idle. On Scaleway that is the cluster and its nodes, plus a
  managed database per tenant if PostgreSQL moves out of the cluster.
- Not measured on Scaleway. The comparison with a deploy from an empty Scaleway project uses the
  25 to 35 min estimate, not a measurement.

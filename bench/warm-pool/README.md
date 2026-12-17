# Warm pool prototype: a whole platform per claim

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
- **A filled tenant** (`tenant-fill.sh`, ahead of time) is a claim run before anyone asks; the
  **hand-over** (`handover.sh`, timed) gives it out: takes a free one (safe if two hand-overs race),
  creates the customer's account in its Keycloak, logs in with it, and checks every "ready" again.

```bash
bench/warm-pool/host-up.sh            # the pool (k3d, Argo CD, images); then one warm-up claim:
bench/warm-pool/claim.sh 0 keep       # pulls the public images (vcluster, Postgres, Keycloak...) once
OUT=claims.csv bench/warm-pool/claim.sh 1   # timed, released after
OUT=claims.csv bench/warm-pool/run.sh 3     # alternates empty-pool and pre-started claims
k3d cluster delete ochocast-pool && docker rm -f ochocast-pool-registry   # remove the pool
```

On a GitHub runner (4 vCPU, 16 GB, free for this public repository), the workflow
`.github/workflows/warm-pool-bench.yml` runs `cold.sh` then `run.sh` and writes the results to the run's
summary. A push to the branch runs it on three runners at once (one round each, their own pool
names, results merged in one summary); by hand:
`gh workflow run warm-pool-bench.yml --ref perf/warm-pool-handover -f runners=3 -f rounds=1`. Add
`-f trace=true` (or `TRACE=1` for `claim.sh`) to log when each pod, metric and HPA value first
appears; it adds API calls to every claim, so traced runs are not the reference numbers.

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

### Hand-over of a filled tenant, three runners, 2026-12-17

[Run 50085345254](https://github.com/ochocast/ochocast-deploy/actions/runs/50085345254): three
`ubuntu-latest` runners at once, one pool each, one round each; HPAs evaluated every 5 s,
metrics-server sampling every 10 s, the pool's parts set up in parallel.

| | runner 1 | runner 2 | runner 3 | median | before (run 50013390612) |
|---|---|---|---|---|---|
| pool (`host-up.sh`) | 84.0 | 89.3 | 73.9 | **84** | 87 |
| first claim, public images pulled (`cold.sh`) | 77.6 | 98.5 | 92.2 | 92 | 92 |
| **from nothing to a ready tenant** (`cold.sh`) | 161.6 | 187.8 | 166.1 | **166** | 179 |
| second claim, empty pool | 85.9 | 75.9 | 76.0 | **76** | 91 |
| claim, vcluster pre-started | 49.7 | 49.5 | 66.9 | **50** | 78 |
| fill (off the clock) | 70.6 | 77.7 | 79.0 | 78 | |
| **hand-over** | **3.5** | **3.4** | **4.2** | **3.5** | |

Hand-over in detail (runner 1): taken 0.1 s, tenant API 0.6, account created 2.6, login 2.7, Argo
CD Synced/Healthy, site, issuer 2.8, HPAs reading 3.4, **ready 3.5 s**. The account (`kcadm.sh`
starting a JVM in the Keycloak pod) is two thirds of it.

What the 3.5 s is, and is not: the tenant was deployed before the request, so a customer waits
3.5 s instead of 50 s for a pre-started claim, or about 166 s from nothing. That compares a
hand-over with a deploy; it is not a faster deploy. **From nothing to the first usable tenant is
about the same as before** (166 s median, 179 s in run 50013390612, within the runners' spread:
runner 2 took 188 s), plus 3.5 s to hand it over. A pool kept filled ahead of demand moves the
deploy off the customer's clock; it does not shorten it.

### GitHub runner, 2026-12-17 (the reference numbers)

[Run 50013390612](https://github.com/ochocast/ochocast-deploy/actions/runs/50013390612): `ubuntu-latest`
(4 vCPU, 16 GB), one k3d node, images built from `ochocast/ochocast` `main`, the tenant's HPAs
evaluated every 15 s. Seconds from the start of each claim.

**From nothing** (`cold.sh`): the pool in 87.3 s (cluster, registry, images, chart, Argo CD), then the
first claim with every public image pulled: **179 s** in all (87 s of pool, 92 s of claim).

| Claim | API | app created | site 200 | Keycloak issuer | Synced/Healthy | HPAs reading CPU | **ready** |
|---|---|---|---|---|---|---|---|
| 1, empty pool, images pulled | 39.9 | 41.5 | 46.4 | 74.9 | 74.7 | 88.8 | **88.8** |
| 10, empty pool | 27.2 | 28.0 | 32.0 | 66.8 | 66.6 | 91.0 | **91.0** |
| 12, empty pool | 24.9 | 26.4 | 30.0 | 59.5 | 59.3 | 88.7 | **88.7** |
| 14, empty pool | 28.7 | 29.5 | 43.6 | 63.0 | 62.9 | 92.1 | **92.1** |
| 11, vcluster pre-started | 0.3 | 1.1 | 5.4 | 39.1 | 49.6 | 78.8 | **78.8** |
| 13, vcluster pre-started | 0.4 | 2.1 | 5.0 | 44.5 | 44.3 | 63.6 | **63.6** |
| 15, vcluster pre-started | 0.7 | 1.4 | 5.8 | 34.0 | 34.8 | 78.4 | **78.4** |

Medians: **91 s** on an empty pool, **78 s** with the vcluster pre-started. Each claim ran alone,
after the previous tenant was gone.

Where the time goes, pre-started:

- **Argo CD: 1 to 2 s** from the cluster Secret to the Application; the chart's objects, Deployments
  and HPAs included, exist seconds later. The site answers through the host's Traefik at **5 to 6 s**.
- **Keycloak's first start: 34 to 45 s** (its schema on an empty database and the realm import, after
  PostgreSQL's init). It is the last pod to become ready, so Argo CD reports Healthy at 35 to 50 s.
- **The HPAs show a CPU value at 64 to 79 s**, 19 to 44 s after Healthy. They are the last step.
  Between a pod's first metrics and its HPA's value, a traced run measured 20 to 35 s. Likely causes,
  not measured one by one: metrics-server samples every 15 s, the HPA does not use CPU samples from
  around a pod's start, and it runs every 15 s. The spread between claims is about one such cycle.
- **The vcluster's start: 25 to 29 s** on an empty pool. A pool that keeps one started removes it,
  though the medians differ by only 13 s: the HPA step varies by more than that.

Below that, the tenant must be filled before it is claimed: the pool holds tenants already
deployed, each with its own Secrets made when it was filled, and a claim only hands one over (its
name, DNS, its admin password), seconds. The deploy then happens while the pool refills, at the
times above. Not built here.

### Before the HPA fix, 2026-12-16

[Run 49834395879](https://github.com/ochocast/ochocast-deploy/actions/runs/49834395879), the same runner,
three rounds: **263 s** from nothing, **150 s** on an empty pool (148, 150, 151), **124 s** pre-started
(124, 124, 124). Every claim's HPAs showed a CPU value about 122 s after the application existed.

The cause: vcluster starts its controller manager with
`--horizontal-pod-autoscaler-sync-period=60s` (`pkg/k8s/k8s.go` in vcluster); Kubernetes' default is
15 s. A traced run ([49842569962](https://github.com/ochocast/ochocast-deploy/actions/runs/49842569962))
showed each HPA's first evaluation about 60 s after it was created. The backend needs two: its
Deployment sets no `replicas`, so the first evaluation only raises it from 1 pod to its minimum of 2,
and the second, 60 s later, reads CPU. `vcluster-values.yaml` now passes `15s` through
`controlPlane.distro.k8s.controllerManager.extraArgs`.

### The Mac, 2026-12-15 (upper bounds)

Apple M1 Pro with 16 GB, Docker Desktop (10 CPUs, 8 GB). The Mac swapped hard (16 of 17 GB of swap)
and slept several times: empty-pool claims took 326, 210 and 288 s, and both pre-started claims
crossed a sleep. `claim.sh` now flags a claim during which the Mac slept and leaves it out of the CSV.
The pool's Keycloak image (`keycloak/Dockerfile`) comes from that run: the chart's stock image
rebuilds Keycloak at each start, about 10 s.

## What made it work

- The tenant's Ingresses are synced to the host, whose Traefik serves every tenant's site.
- The tenant's HPAs read pod CPU from the host's metrics-server (`integrations.metricsServer`), and
  the tenant's controller manager evaluates them every 15 s, as Kubernetes does, not vcluster's 60 s.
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

- A filled tenant keeps the name it was filled with (`t<n>.ochocast.test`). A customer's own domain
  would need Keycloak's hostname changed and Keycloak restarted (35 to 45 s), or a pool filled per
  domain.
- The pool holds filled tenants that cost what they run while nobody uses them.

- Not reached: 15 to 40 s to ready. With the tenant deployed at claim time, Keycloak's first start
  (35 to 45 s on the runner) and the HPAs' first CPU value (64 to 79 s) set the floor.
- One machine. The tenants share its nodes: a tenant is isolated by its own API server, namespaces
  and network policies on the host, not by its own machines. Its pods with `hostNetwork` (SFU
  workers) share the node's ports with other tenants.
- The pool costs what it holds while idle. On Scaleway that is the cluster and its nodes, plus a
  managed database per tenant if PostgreSQL moves out of the cluster.
- Not measured on Scaleway. The comparison with a deploy from an empty Scaleway project uses the
  25 to 35 min estimate, not a measurement.

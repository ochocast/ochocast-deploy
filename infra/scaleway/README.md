# Reference infrastructure on Scaleway

The setup the Ochocast team runs, cleaned up: a Talos Linux Kubernetes cluster on Scaleway
Instances, managed PostgreSQL and Object Storage on the private network, Scaleway Queues for the
transcoding jobs, a coturn relay, the platform (Traefik, cert-manager, Sealed Secrets,
metrics-server, the Scaleway CSI driver, Argo CD, optionally kube-prometheus-stack), and Argo CD
applications for staging and production.

Both environments run every feature: uploads transcoded to HLS with thumbnails, live streaming on
SFU worker VMs created on demand (with TURN), recording of lives and the merge of their segments, video montages,
French subtitles every night and the search in their text, the chat, and Keycloak (step 7). The
FFmpeg and Whisper workers run as pods on the worker nodes and pull their jobs from the queues
(`charts/ochocast/files/queue-relay.py`): no serverless container or dedicated VM. The application
images are the public ones this repository publishes
([`docs/operations.md`](../../docs/operations.md#images)).

Each Terraform folder is an independent root module with its own state; take only what you need.

| Folder | Creates |
|---|---|
| `cluster/` | private network, security groups, control plane and worker Instances (workers labelled for the media workers, see "Sizing"), Talos config, kubeconfig, optionally the site and SFU DNS records |
| `datastores/` | managed PostgreSQL (private endpoint, high availability, 14 daily backups), per environment a database + user for the application and another for Keycloak, 4 buckets per environment with CORS, one storage key per environment (separate credentials, not isolation: see `docs/known-issues.md`) |
| `queues/` | Queues (SQS) activation, per environment a transcode, a merge and a montage render queue, each with a dead-letter queue (5 tries, 65-minute visibility timeout), a send-only key for the backend and a receive-only key for the relays |
| `sfu-support/` | security group for on-demand SFU worker VMs, the control plane's API key (Instances only), coturn relay (+ DNS record) |
| `modules/sfu-worker-security-group/` | used by `sfu-support` |
| `platform/` | `install.sh`: pinned Helm releases (values in `*-values.yaml`) + Argo CD + Let's Encrypt issuer + the private CA of the internal HTTPS (`internal-ca.yaml`) |
| `gitops/` | Argo CD applications, values per environment, `sealed/` folders for encrypted Secrets and the internal certificate |

## Order

Tools: `tofu` (1.10+), `kubectl`, `helm`, `kubeseal`, `jq`, `openssl`.
Credentials: `export SCW_ACCESS_KEY=... SCW_SECRET_KEY=...` (an IAM application limited to the project).
State: create a private, versioned bucket for the Terraform state once, copy `backend.hcl.example`
to `backend.hcl`, and run every `tofu init` below as
`tofu init -backend-config=../backend.hcl -backend-config="key=<module>.tfstate"` (see "State").

1. **Talos image.** Once per Talos version: download the Scaleway image of your Talos version from
   the Talos Image Factory, convert it to QCOW2 (`zstd -d` then `qemu-img convert -O qcow2`),
   upload it to a bucket in the cluster's region, then
   `scw block snapshot import-from-object-storage` and `scw instance image create` from that
   snapshot. Note the image ID.
2. **Cluster.** `cd infra/scaleway/cluster && cp terraform.tfvars.example terraform.tfvars`, fill it
   (with `dns_zone` and `dns_names` if the site's domain is a Scaleway DNS zone), then
   `tofu init && tofu apply`. Run it from an address listed in `admin_cidrs`: the apply configures
   the nodes through the Talos API, which only accepts those addresses (a CI runner too). Save the kubeconfig outside the repository:
   `tofu output -raw kubeconfig > ~/.kube/ochocast.yaml && chmod 600 ~/.kube/ochocast.yaml`.
   New accounts have no quota for `DEV1-M` and `DEV1-XL`: ask for 3 and 2 first.
3. **Data.** `cd ../datastores && cp terraform.tfvars.example terraform.tfvars`, then fill
   `project_id`, `private_network_id` (cluster output), `bucket_prefix` (globally unique) and one
   `public_urls` entry per environment, then `tofu init && tofu apply`.
4. **Queues.** `cd ../queues && cp terraform.tfvars.example terraform.tfvars`, fill `project_id`
   (set `sqs_already_activated = true` if Queues is already active in that project), then
   `tofu init && tofu apply`. Output `chart_values` holds each environment's
   `transcoding.queue.external` values; `backend_keys` and `relay_keys` fill the two queue Secrets
   (step 8). Queues keys reach every queue of their project: for isolation between environments,
   give each one its own project (one apply per project, `environments = ["production"]`).

   **Steps 2 to 4 at the same time:** once the three modules are initialised and their
   `terraform.tfvars` filled, `infra/scaleway/apply-parallel.sh plan`, read the plans, then
   `infra/scaleway/apply-parallel.sh apply`. The first time, this runs twice: the first round
   creates only the cluster's private network (seconds), which `datastores/` needs; the second plans
   and applies `cluster/`, `datastores/` and `queues/` in parallel, `private_network_id` set from
   the network. The managed database then starts while the cluster's servers boot, instead of after.
   Each plan is a file a person reads before it is applied, as with one module at a time.
5. **SFU support** (only for `sfu.mode=scaleway`), once per environment, each in its own state:

   ```bash
   cd ../sfu-support
   tofu init && tofu workspace new production   # then: tofu workspace new staging, and repeat
   tofu apply -var environment=production -var turn_dns_name=turn \
     -var "controlplane_source_cidrs=$(tofu -chdir=../cluster output -json node_cidrs)"
   ```

   Give it a Scaleway project of its own (`project_id`): it creates the control plane's API key,
   which can create and delete every Instance in that project, cluster nodes included if you
   reuse the cluster's project. The outputs fill the `sfu-controlplane` Secret (step 8). The control
   plane and the backend reach the workers (signalling, and the recorder on each one) from the public
   IP of whichever node runs them, so every node address is allowed. Re-apply after adding or
   replacing nodes.
6. **Platform.** From the repository root: `ACME_EMAIL=you@example.org KUBECONFIG=~/.kube/ochocast.yaml CSI_SCW_ACCESS_KEY=...
   CSI_SCW_SECRET_KEY=... CSI_SCW_PROJECT_ID=... MONITORING=1 ALERT_SLACK_WEBHOOK_URL=... ALERT_HEARTBEAT_URL=...
   infra/scaleway/platform/install.sh` (the CSI key: an IAM application with the Instances and Block
   Storage permission sets on the cluster's project; the alert URLs: docs/operations.md, Monitoring).
   The releases install in parallel (each logs to its own file, the script waits for all and shows
   the log of any that failed). Back up the Sealed Secrets key as it prints, and send the test alert
   it prints.
7. **Keycloak.** Nothing to install: the chart runs one Keycloak per environment
   (`oidc.mode: bundled`, its own users), on `<host>/auth`, with the realm imported. Its client
   secret and its `admin` password come from two Secrets you seal in step 8
   (`ochocast-oidc`, `ochocast-keycloak`). To use one Keycloak for both environments instead, set
   `oidc.mode: external` and import `compose/keycloak/ochocast-realm.json` there.
8. **Secrets** (a person runs this step, not an AI agent: [`AGENTS.md`](../../AGENTS.md#rules),
   rule 4). Under Argo CD the chart generates no Secret: seal each one into
   `gitops/environments/<env>/sealed/` (their keys: [`docs/operations.md`](../../docs/operations.md#secrets)).
   The values go from the Terraform outputs (or `openssl`) through `kubeseal` without touching the
   disk; only the encrypted files are committed. `infra/scaleway/gitops/seal-secrets.sh staging production`
   does all of the block below for both environments (it asks for the SMTP account, fetches the
   controller's certificate once, skips `sfu-controlplane` without an SFU support state, and stops
   at the first missing Terraform output). By hand, from the repository root, with `KUBECONFIG`
   set, for each environment:

   ```bash
   ENV=staging                                   # then again with ENV=production
   DIR=infra/scaleway/gitops/environments/$ENV/sealed
   out()  { tofu -chdir=infra/scaleway/$1 output -json "$2" | jq -er ".$ENV${3:+.$3}"; }
   sfu()  { TF_WORKSPACE=$ENV tofu -chdir=infra/scaleway/sfu-support output -raw "$1"; }
   rand() { openssl rand -hex 32; }
   seal() { kubectl create secret generic "$1" -n "$ENV" "${@:2}" --dry-run=client -o yaml \
              | kubeseal --format yaml > "$DIR/$1.yaml"; }

   # From the Terraform outputs
   seal ochocast-db           --from-literal=password="$(out datastores db_passwords)"
   seal ochocast-keycloak-db  --from-literal=password="$(out datastores keycloak_db_passwords)"
   seal ochocast-s3           --from-literal=accessKey="$(out datastores storage_keys accessKey)" \
                              --from-literal=secretKey="$(out datastores storage_keys secretKey)"
   seal ochocast-queue        --from-literal=accessKey="$(out queues backend_keys accessKey)" \
                              --from-literal=secretKey="$(out queues backend_keys secretKey)"
   seal ochocast-queue-relay  --from-literal=accessKey="$(out queues relay_keys accessKey)" \
                              --from-literal=secretKey="$(out queues relay_keys secretKey)"
   seal sfu-controlplane      --from-literal=SCW_ACCESS_KEY="$(sfu scw_access_key)" \
                              --from-literal=SCW_SECRET_KEY="$(sfu scw_secret_key)" \
                              --from-literal=SCW_DEFAULT_PROJECT_ID="$(sfu scw_default_project_id)" \
                              --from-literal=TURN_SERVER="$(sfu turn_server)" \
                              --from-literal=TURN_USERNAME="$(sfu turn_username)" \
                              --from-literal=TURN_PASSWORD="$(sfu turn_password)"
   # Random, shared by the components of one environment
   seal ochocast-oidc            --from-literal=clientSecret="$(rand)"
   seal ochocast-keycloak        --from-literal=adminPassword="$(rand)"
   seal sfu-control-token        --from-literal=token="$(rand)"
   seal sfu-webhook-secret       --from-literal=secret="$(rand)"
   seal recording-shared-secret  --from-literal=secret="$(rand)"
   seal ochocast-transcoding     --from-literal=dispatchSecret="$(rand)" --from-literal=callbackSecret="$(rand)"
   seal ochocast-transcription   --from-literal=apiKey="$(rand)" --from-literal=controlToken="$(rand)"
   # Your SMTP account, for Keycloak's e-mails
   seal ochocast-smtp            --from-literal=user='...' --from-literal=password='...'
   ```

   The internal HTTPS certificate (`internalTLS.existingSecret: ochocast-internal-tls`) is not
   sealed: cert-manager writes it from `sealed/internal-tls.yaml`, signed by the platform's
   `ochocast-internal` CA. Read a generated password later with
   `kubectl -n <env> get secret ochocast-keycloak -o jsonpath='{.data.adminPassword}' | base64 -d`.
9. **Applications.** Fill `gitops/environments/<env>/values.yaml` from the outputs (`host`,
   `db_host`, bucket names, `queues` `chart_values`, `worker_security_group_id`, `sfu.scaleway.host`),
   replace `REPO_URL` in `gitops/applications.yaml` with your private copy of this repository
   (`environments/production/release.yaml` names a tested build of the public images: keep it, or
   dispatch `promote-stable.yml` in your copy to release your own), commit
   the values and the `sealed/` files, create its `production` branch from `main`, protect both
   branches, give Argo CD a read-only deploy key on it, then `kubectl apply -f infra/scaleway/gitops/applications.yaml`.
10. **DNS.** With `dns_zone` and `dns_names` in `cluster/`, the records exist already. Otherwise
    point `<host>` and `sfu.scaleway.host` of each environment at every address of the `ingress_ips`
    output, at your DNS provider. Let's Encrypt issues the certificates once they resolve.

Then check each feature as in [`AGENTS.md`](../../AGENTS.md#6-prove-it-works), section 6: the
transcoding workers' logs are `kubectl -n <env> logs deploy/ochocast-<env>-ffmpeg-transcode -c relay`,
and a subtitle batch runs only on `transcription.schedule`: to run one now, set a schedule a few
minutes ahead in the environment's values, then set it back (scaling the worker by hand runs no
batch, [operations](../../docs/operations.md#transcoding-and-subtitles)).

## Sizing

Everything the two environments run fits the default nodes: 3 `DEV1-M` control planes (3 vCPU,
4 GB, they also run workloads) and 2 `DEV1-XL` workers (4 vCPU, 12 GB). The media workers are
pinned to the workers (label `ochocast.io/media=true`, `worker_node_labels`), away from etcd and
the Kubernetes API:

| CPU / memory requested on the workers | production | staging |
|---|---|---|
| transcoding (always on) | 1 / 1 GiB, scratch up to 12 GiB | 0.5 / 1 GiB, up to 12 GiB |
| merge (always on) | 1 / 1 GiB, scratch up to 40 GiB | 0.5 / 1 GiB, up to 20 GiB |
| subtitles (during the nightly batch only) | 2 / 2 GiB, at 02:00 | 1 / 2 GiB, at 04:00 |

That is 3 CPU and 4 GiB always, 6 CPU and 8 GiB at most. Two `DEV1-XL` offer about 7.6 CPU and
23 GiB once Talos and the per-node daemons (Flannel, Traefik, CSI) have their share, and each one
(3.8 CPU) fits the largest batch pod next to two always-on workers (2 + 1 + 0.5). The batches run at
different hours, and the limits (4 CPU, 4 GiB each) let a job use a whole worker when it is alone. Two
`DEV1-M` workers would not fit: 6 CPU and 8 GiB requested against about 5.6 CPU and 7 GiB, with
4 GiB limits on 4 GB nodes. The rest (both releases' other pods, about 1.3 CPU and 2.6 GiB requested,
and the platform) has the control planes' remaining 7.6 CPU and 8 GiB, plus what the workers leave.

Disk: each worker's EPHEMERAL volume (`worker_ephemeral_disk_gb`, 100 GB) holds the images (about
10 GB) and the scratch disks: a production merge (up to 40 GiB), a transcoding (12 GiB), staging's
smaller ones, and a backend pod's recording uploads (up to 20 GiB). Control planes keep 40 GB
(`ephemeral_disk_gb`): images, etcd and a backend pod's recording uploads.

Monthly cost added to the cluster without media workers (Scaleway list prices in `fr-par`,
excluding VAT, read from the Scaleway API on 2026-12-09, 730 hours a month):

| Change | Price | Per month |
|---|---|---|
| 2 workers `DEV1-M` → `DEV1-XL` | €0.0202 → €0.0651 an hour each | + €65.5 |
| worker volumes 25 → 100 GB (×2), Block Storage 5K | €0.00013 per GB-hour | + €14.2 |
| control plane volumes 25 → 40 GB (×3) | same | + €4.3 |
| Queues | per request; 4 idle relays long-poll every 20 s, about 0.5 million requests a month | Scaleway's Queues price |
| **Total** | | **about + €84**, plus Queues |

Smaller: a staging-only cluster (`worker_count = 1`) fits staging's 2 CPU on one `DEV1-XL`. Larger
videos or several at once: raise `transcoding.worker.replicas` and add workers, or pick a bigger
`worker_type`. On a cluster created before these defaults, the type change stops and starts each
worker: drain it first (`kubectl drain`). A larger volume may keep Talos's old EPHEMERAL
partition size until the node is reinstalled (`talosctl get volumestatus`); replace nodes one at a
time if so.


**Deploying a new version.** The application moves on its own: `.github/workflows/images.yml`
publishes every commit of its `main` as `sha-<commit>` and, once it passes this template's tests,
moves `contract-<N>` (the chart's default) to it. Staging follows `contract-<N>`: restart its
Deployments to take the newest build (`docs/versions.md`). Production runs only the build in
`production/release.yaml`: once staging is checked, dispatch `.github/workflows/promote-stable.yml`
with the `sha-<commit>` tag staging runs. It opens a pull request to `main` writing that build and its
seven image digests; merge it, then open a pull request from `main` to `production`: its merge is
what Argo CD deploys to production. Roll back by reverting the release pull request
(`docs/versions.md`, "Release channels"). A new contract (an
infrastructure change) comes as a new chart version on `main` and reaches production the same way.
Chart changes follow the same path, so production never runs a chart staging has not run.

Your copy of this repository holds your environment's values: keep it **private**, and start it
without the history of any repository that ever contained credentials.

## State

Every root module stores its state in an S3 bucket (`backend "s3" {}`, settings in
`backend.hcl`, one `key` per module, locking with OpenTofu 1.10+). The state contains the
kubeconfig, database passwords and storage keys: keep the bucket private and versioned, and give
its key only to the people who apply.

## Tear down

A person runs every step ([`AGENTS.md`](../../AGENTS.md#rules), rule 3): it deletes data that no
backup brings back. Two things outlive a plain `tofu destroy` and keep billing: the Block Storage
volumes the CSI driver created for PersistentVolumeClaims (no module holds them), and the SFU workers
the control plane created. A bucket that still holds files also refuses to be destroyed. Hence the
order below. Show each `plan -destroy` to the people who approve before applying it.

1. **Empty the cluster, while it is reachable** (from an address in `admin_cidrs`):

   ```bash
   export KUBECONFIG=~/.kube/ochocast.yaml
   kubectl delete -f infra/scaleway/gitops/applications.yaml   # Argo CD stops recreating them
   kubectl delete namespace production staging monitoring --ignore-not-found   # their PVCs go too
   kubectl get pv                                               # repeat until it lists nothing
   ```

   `scw-bssd`, the default StorageClass, deletes a claim's volume with it. A volume of
   `scw-bssd-retain` stays: delete it in the console once you no longer need it. Keep the
   `scaleway-csi` namespace until `kubectl get pv` is empty: its driver deletes the volumes.
2. **SFU workers** (`sfu.mode=scaleway`), in the SFU project: `scw instance server list tags=sfu-worker`
   must list nothing. Terminate any left with `scw instance server terminate <id> with-ip=true with-block=true`:
   a worker still running keeps its security group (step 3) in use.
3. **Destroy each module, in reverse order of the install**, each time
   `tofu plan -destroy -out=destroy.tfplan` with the variables given at the install, then
   `tofu apply destroy.tfplan`:
   - `sfu-support`, once per workspace (`tofu workspace select production`, then `staging`), with
     `-var environment=<env> -var turn_dns_name=turn` as in step 5;
   - `queues`: with `sqs_already_activated = false`, this also deactivates Queues in the project;
   - `datastores`: first `tofu plan -var force_destroy=true -out=force.tfplan` and apply it (it changes
     only the eight buckets), then the destroy plan with `-var force_destroy=true`, which deletes every
     file. The database's automatic backups go with the database: export what you keep first
     ([operations](../../docs/operations.md#backups));
   - `cluster`: from an address outside `admin_cidrs`, add `-refresh=false` to the plan.
4. **What the install made by hand:** the CSI IAM application of step 6 (with its key), the Talos
   image and its snapshot of step 1, and, last, the state bucket with every object version
   (`aws s3api list-object-versions` then `delete-objects`, or the console). Delete the bucket only once
   `tofu state list` is empty in every module and workspace: it is what lets you run a destroy again.
5. **Check** (read only, an AI agent may run it), in every zone used: `scw instance server list`,
   `scw block volume list`, `scw block snapshot list`, `scw instance ip list`, `scw rdb instance list`,
   `scw rdb backup list`, `scw object bucket list`, `scw iam application list`. A `pvc-*` volume left
   means step 1 was skipped: delete it in the console.

## Choices you can change

- `cni = "none"` in `cluster/` then install Cilium or Calico, if you need NetworkPolicy. Not with
  the Traefik of `platform/` as is: it runs with `hostNetwork`, so its traffic comes from the node,
  not from the `traefik` namespace the chart's policies allow, and the site goes dark. Put the
  controller behind a Service (or a cloud load balancer) first.
- `controlplane_count = 1`, `worker_count = 1`, `db_high_availability = false` and a `DB-DEV-*` node
  type for a cheap staging-only cluster. The defaults (3, 2, true, `DB-PRO2-XXS`) survive a node loss;
  put a load balancer or DNS name in front of the Kubernetes API and use it as the endpoint.
- Swap Scaleway Kubernetes Kapsule for `cluster/` entirely: the chart only needs a cluster.
- No transcoding or subtitles: `transcoding.enabled: false` (and `transcription`), skip `queues/`,
  and keep `worker_type = "DEV1-M"`, `worker_ephemeral_disk_gb = 25`.
- The bundled queue instead of Scaleway Queues: `transcoding.queue.mode: bundled` and skip
  `queues/`. Its jobs live in one pod's memory (`docs/known-issues.md`).

## Differences from the original repository

The Kubernetes version is now passed to Talos (it was declared but ignored, so the cluster ran the
provider default). The admin CIDRs are required and refuse `0.0.0.0/0`. NodePorts are closed.
Several control planes are all configured. The database is created here with a private endpoint
and non-admin users, instead of being made by hand. Scaleway zone, image IDs, domains and
project IDs are variables. The team runs FFmpeg as Scaleway serverless containers (6 vCPU, 12 GB)
started by Queues triggers, and Whisper on a dedicated `PRO2-S` VM; here the same images run as pods
on the worker nodes and pull from the same kind of queues, which works on any cluster. The render
queue of video edits is not here yet: the application's `main` does not use it.

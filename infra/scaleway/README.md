# Reference infrastructure on Scaleway

The setup the Ochocast team runs, cleaned up: a Talos Linux Kubernetes cluster on Scaleway
Instances, managed PostgreSQL and Object Storage on the private network, a coturn relay, the
platform (ingress-nginx, cert-manager, Sealed Secrets, Argo CD), and Argo CD applications for
staging and production.

Keycloak runs inside each environment's release (step 6), and the application images are the public
ones this repository publishes ([`docs/operations.md`](../../docs/operations.md#images)).

Each Terraform folder is an independent root module with its own state; take only what you need.

| Folder | Creates |
|---|---|
| `cluster/` | private network, security groups, control plane and worker Instances, Talos config, kubeconfig |
| `datastores/` | managed PostgreSQL (private endpoint, daily backups), one database + user per environment, 4 buckets per environment with CORS, one storage key per environment (separate credentials, not isolation: see `docs/known-issues.md`) |
| `sfu-support/` | security group for on-demand SFU worker VMs, the control plane's API key (Instances only), coturn relay (+ DNS record) |
| `modules/sfu-worker-security-group/` | used by `sfu-support` |
| `platform/` | `install.sh`: pinned Helm releases + Argo CD + Let's Encrypt issuer |
| `gitops/` | Argo CD applications, values per environment, `sealed/` folders for encrypted Secrets |

## Order

Credentials: `export SCW_ACCESS_KEY=... SCW_SECRET_KEY=...` (an IAM application limited to the project).

1. **Talos image.** Once per Talos version: download the Scaleway image of your Talos version from
   the Talos Image Factory, convert it to QCOW2 (`zstd -d` then `qemu-img convert -O qcow2`),
   upload it to a bucket in the cluster's region, then
   `scw block snapshot import-from-object-storage` and `scw instance image create` from that
   snapshot. Note the image ID.
2. **Cluster.** `cd cluster && cp terraform.tfvars.example terraform.tfvars`, fill it, then
   `tofu init && tofu apply`. Run it from an address listed in `admin_cidrs`: the apply configures
   the nodes through the Talos API, which only accepts those addresses (a CI runner too). Save the kubeconfig outside the repository:
   `tofu output -raw kubeconfig > ~/.kube/ochocast.yaml && chmod 600 ~/.kube/ochocast.yaml`.
3. **Data.** `cd ../datastores && cp terraform.tfvars.example terraform.tfvars`, then fill
   `project_id`, `private_network_id` (cluster output), `bucket_prefix` (globally unique) and one
   `public_urls` entry per environment, then `tofu init && tofu apply`.
4. **SFU support** (only for `sfu.mode=scaleway`), once per environment, each in its own state:

   ```bash
   cd ../sfu-support
   tofu init && tofu workspace new production   # then: tofu workspace new staging, and repeat
   tofu apply -var environment=production -var turn_dns_name=turn \
     -var "controlplane_source_cidrs=$(tofu -chdir=../cluster output -json node_cidrs)"
   ```

   Give it a Scaleway project of its own (`project_id`): it creates the control plane's API key,
   which can create and delete every Instance in that project, cluster nodes included if you
   reuse the cluster's project. The outputs fill the `sfu-controlplane` Secret
   (`scw_access_key`, `scw_secret_key`, `scw_default_project_id`, `turn_*`). The control plane
   reaches the workers from the public IP of whichever node runs it, so every node address is
   allowed. Re-apply after adding or replacing nodes.
5. **Platform.** `ACME_EMAIL=you@example.org KUBECONFIG=~/.kube/ochocast.yaml platform/install.sh`.
   Back up the Sealed Secrets key as it prints.
6. **Keycloak.** Nothing to install: the chart runs one Keycloak per environment
   (`oidc.mode: bundled`, its own users), on `<host>/auth`, with the realm imported. Its client
   secret and its `admin`/`recorder` passwords come from two Secrets you seal in step 7
   (`ochocast-oidc`, `ochocast-keycloak`). To use one Keycloak for both environments instead, set
   `oidc.mode: external` and import `compose/keycloak/ochocast-realm.json` there.
7. **Secrets.** Seal the Secrets listed in `../../docs/operations.md` into
   `gitops/environments/<env>/sealed/`.
8. **Applications.** Fill `gitops/environments/<env>/values.yaml` from the outputs, replace
   `REPO_URL` in `gitops/applications.yaml` with your private copy of this repository, give Argo CD
   a read-only deploy key on it, then `kubectl apply -f gitops/applications.yaml`.
9. **DNS.** Point `<host>` and `sfu.<host>` of each environment at the `ingress_ips` output.

**Deploying a new version** is a commit: set `image.tag` in
`gitops/environments/staging/values.yaml` to an application commit published by
`.github/workflows/images.yml` (any `appVersion` this repository has had), check staging, then copy
the same tag into `production/values.yaml`. Argo CD deploys each merge to `main`.

Your copy of this repository holds your environment's values: keep it **private**, and start it
without the history of any repository that ever contained credentials.

## State

Nothing here configures remote state. Before a team uses it, add to each root module:

```hcl
terraform {
  backend "s3" {
    bucket                      = "your-terraform-state"
    key                         = "cluster/terraform.tfstate"   # one key per module
    region                      = "fr-par"
    endpoints                   = { s3 = "https://s3.fr-par.scw.cloud" }
    use_path_style              = true
    skip_credentials_validation = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
  }
}
```

The state contains the kubeconfig, database passwords and storage keys: use a private,
versioned bucket and never run two applies at once.

## Choices you can change

- `cni = "none"` in `cluster/` then install Cilium or Calico, if you need NetworkPolicy. Not with
  the ingress-nginx of `platform/` as is: it runs with `hostNetwork`, so its traffic comes from the
  node, not from the `ingress-nginx` namespace the chart's policies allow, and the site goes dark.
  Switch to a controller behind a Service (or a cloud load balancer) first.
- `controlplane_count = 3` for a control plane that survives a node loss (put a load balancer or
  DNS name in front of the API and use it as the endpoint).
- Replace ingress-nginx, which is no longer maintained upstream, by another controller: set the
  chart's `ingress.className` and the ClusterIssuer's `ingressClassName`.
- Swap Scaleway Kubernetes Kapsule for `cluster/` entirely: the chart only needs a cluster.

## Differences from the original repository

The Kubernetes version is now passed to Talos (it was declared but ignored, so the cluster ran the
provider default). The admin CIDRs are required and refuse `0.0.0.0/0`. NodePorts are closed.
Several control planes are all configured. The database is created here with a private endpoint
and non-admin users, instead of being made by hand. Scaleway zone, image IDs, domains and
project IDs are variables.

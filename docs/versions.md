# Versions: the application moves, the template changes with the infrastructure

The application ([ochocast/ochocast](https://github.com/ochocast/ochocast)) changes every day. This
repository must not: it changes only when the application needs something new from the
infrastructure. The two meet on an **infrastructure contract**,
[`contract/ochocast.toml`](../contract/ochocast.toml): what a deployment of Ochocast must provide.

## What the contract holds

- **Settings**: every environment variable each component reads, classified as `chart` (the
  template gives it a value: chart, Compose, on-premises), `default` (the application's default fits
  every deployment) or `dev` (local development and tests only).
- **Images**: the Dockerfiles the template builds, under which name.
- **PostgreSQL extensions** the migrations create.
- `contract = N`, its version. The chart's `appVersion` is `contract-N`.

[`contract/check.py`](../contract/check.py) reads an application checkout and compares (Python 3.8+,
no dependency):

```bash
python3 contract/check.py ../ochocast
```

It fails on anything the contract does not know: a new setting, a new or removed Dockerfile, a new
extension, a `chart` setting the chart never sets. It notes `chart` settings the application no
longer reads.

## Image tags

[`.github/workflows/images.yml`](../.github/workflows/images.yml) runs on every merge to the
application's `main` (and every night, and when the chart changes here):

1. checks the commit against the contract;
2. builds the seven images and publishes them as `sha-<12 characters of the commit>`, signed, with
   SBOM and provenance, scanned by Trivy;
3. installs the chart with them on a k3d cluster (`tests/k3d.sh`);
4. moves `contract-N` to them.

So `contract-N` is always the newest application build that fits this template and passed its tests.

| Tag | Moves | Use |
|---|---|---|
| `contract-N` (chart default) | on each tested merge of the application | staging, small sites that follow the application |
| `sha-<commit>` | never | production: pin the build staging checked, roll back to an older one |

Kubernetes pulls an image only when a pod starts. The chart pulls `contract-*` tags `Always`, so a
restart takes the newest build:

```bash
kubectl -n ochocast rollout restart deployment -l app.kubernetes.io/instance=ochocast
```

A pinned `sha-` tag is pulled once (`IfNotPresent`). `image.pullPolicy` overrides both.

## When the application needs something new

The check fails, in the application's pull request (rule below) or here. Decide for each item:

1. **Nothing to provide** (a tuning knob with a good default, a development switch): classify it
   `default` or `dev` in `contract/ochocast.toml`. Same contract version.
2. **Deployments must provide it** (a setting without a usable default, a new service, image,
   queue, bucket, extension): provide it in the chart, Compose and on-premises (or document where
   one of them does not support it in [`known-issues.md`](known-issues.md)), classify it `chart`,
   and **raise the contract**: `contract = N+1` here, `appVersion: "contract-N+1"` and a new chart
   version in `Chart.yaml`, an entry in `CHANGELOG.md` and in [`upgrading.md`](upgrading.md).

Merge that pull request **before** the application's: the application's check then passes, and from
its merge on, `contract-N+1` follows `main`. `contract-N` stays on the last build before the change,
so sites still on the previous chart keep working until they upgrade.

## The rule on the application repository

The application checks every pull request against this repository's `main`, so nothing merges there
that deployments cannot run, and tells this repository when `main` moves. Copy
[`contract/ochocast-app-workflow.yml`](../contract/ochocast-app-workflow.yml) to
`.github/workflows/infra-contract.yml` in the application, then:

- add a secret `OCHOCAST_DEPLOY_TOKEN` there: a fine-grained token on `ochocast/ochocast-deploy` with
  **Contents: read and write** (read for the check while this repository is private, write to send
  the `repository_dispatch` that starts the image workflow);
- add a secret `OCHOCAST_APP_TOKEN` here: a fine-grained token on `ochocast/ochocast` with
  **Contents: read** (only while the application is private);
- protect the application's `main`: the status check `infra-contract / contract` is required.

And this rule for people and agents working on the application (its `CONTRIBUTING.md` or
`CLAUDE.md`):

> A change that adds or renames an environment variable, a Dockerfile, a service the application
> calls, a queue, a bucket or a PostgreSQL extension changes the infrastructure contract. Open the
> pull request on `ochocast/ochocast-deploy` first (`docs/versions.md`, "When the application needs
> something new"); the `infra-contract` check stays red until it is merged. Never hard-code a cloud
> provider: anything a deployment provides is a setting.

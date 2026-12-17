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
longer reads. A setting is found when the code reads `process.env`/`os.Getenv`/`os.environ`, calls
Nest's `ConfigService.get`/`getOrThrow`, or calls any helper with an `UPPER_CASE` string first
argument whose name has a word like `env`, `int`, `integer`, `number`, `bool`, `required`,
`optional`, `setting` or `config` (`positiveInteger('X', 7200)`, `envBool("X")`); `tests/scripts.sh`
covers these forms.

## Image tags

[`.github/workflows/images.yml`](../.github/workflows/images.yml) runs every hour on the application's
`main` (it stops after the check when `contract-N` already is its newest commit), and when the chart
or the contract change here:

1. checks the commit against the contract;
2. builds the seven images, each platform on a runner of its own architecture (amd64, arm64), and
   publishes each one as `sha-<12 characters of the commit>`, signed, with SBOM and provenance, once
   Trivy finds no fixable critical vulnerability in it. Each image is published on its own: one
   failing its build or its scan does not hold back the others' `sha-` tags;
3. installs the chart with them on a k3d cluster (`tests/k3d.sh`), only when all seven were
   published;
4. moves `contract-N` to them, only after that test.

So `contract-N` is always the newest application build that fits this template and passed its tests.

| Tag | Moves | Use |
|---|---|---|
| `contract-N` (chart default) | on each tested merge of the application | staging, small sites that follow the application |
| `sha-<commit>` | never by `images.yml` | pin the build staging checked, roll back to an older one |
| digest (`@sha256:…`) | never: it is the content | production (`release.channel: production`) |

Kubernetes pulls an image only when a pod starts. The chart pulls `contract-*` tags `Always`, so a
restart takes the newest build:

```bash
kubectl -n ochocast rollout restart deployment -l app.kubernetes.io/instance=ochocast
```

A pinned `sha-` tag is pulled once (`IfNotPresent`). `image.pullPolicy` overrides both.

## Release channels

`release.channel` says which builds an install may run:

- `dev` (default): anything, as above.
- `staging`: follows `contract-N`, to run each new build before production.
- `production`: only a released build. The chart refuses to render unless `image.tag` names that
  build (not `contract-N`), all seven `image.digests` are set, and no component tag is a `contract-`
  one. Every application image is then pulled by digest, so a restart, a node drain or a scale-out
  runs the exact image staging ran, never a newer build. A tag can be moved by anyone who can push
  to the registry; a digest cannot.

The Scaleway SFU worker VMs pull `sfu` and `live-recorder` by tag (the application's boot script
builds `<registry>/sfu:<tag>`), so they use the release's `sha-` tag, which `images.yml` never
rebuilds.

The reference GitOps setup (`infra/scaleway/gitops`) runs staging on `staging` and production on
`production`, with the build in `environments/production/release.yaml`. Releasing a build:

1. Staging runs it (restart staging's Deployments after `contract-N` moved) and its checks pass.
2. Dispatch `.github/workflows/promote-stable.yml` with its `sha-` tag (Actions, promote-stable,
   Run workflow). It resolves the seven digests, verifies their signatures, checks production
   renders with them, and opens a pull request to `main` replacing `release.yaml`, with the
   previous digests in its description. It changes nothing else.
3. Review and merge it, then `main` into `production` as for any change: that merge is the release.
   Argo CD syncs production.

Nothing reaches production before step 3. To roll back, revert the release pull request.

Set up once, before the first run, by an organization admin: a GitHub environment `production`
with required reviewers (the workflow waits for one; a run without it creates it with none), and a
GitHub App with contents and pull-requests write on the repository, its ID in the repository
variable `RELEASE_APP_ID` and its key in the secret `RELEASE_APP_PRIVATE_KEY`. The workflow stops
without the App: a pull request opened with `GITHUB_TOKEN` would get no checks.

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
that deployments cannot run. Both repositories are public: no token or secret is needed. Copy
[`contract/ochocast-app-workflow.yml`](../contract/ochocast-app-workflow.yml) to
`.github/workflows/infra-contract.yml` in the application, then protect its `main`: the status check
`infra-contract / contract` is required. This repository picks up each merge within the hour.

And this rule for people and agents working on the application (its `CONTRIBUTING.md` or
`CLAUDE.md`):

> A change that adds or renames an environment variable, a Dockerfile, a service the application
> calls, a queue, a bucket or a PostgreSQL extension changes the infrastructure contract. Open the
> pull request on `ochocast/ochocast-deploy` first (`docs/versions.md`, "When the application needs
> something new"); the `infra-contract` check stays red until it is merged. Never hard-code a cloud
> provider: anything a deployment provides is a setting.

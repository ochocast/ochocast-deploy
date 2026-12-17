# Deploy benchmark

`bench/deploy.sh` times a whole-platform Compose deploy, from empty volumes to usable: the backend
logged "successfully started", the site answers 200, and Keycloak serves the ochocast realm on the
public URL (what `tests/compose.sh` waits for). It probes every 0.1 s while `docker compose up` runs,
prints a per-service timeline, and removes the project and its volumes after each run. It is not a
test: the tests in `tests/` are unchanged.

```bash
OCHOCAST_SRC=../ochocast bench/deploy.sh images 5             # images already built: up only
OCHOCAST_SRC=../ochocast bench/deploy.sh warm 3               # up --build, build cache kept
COLD_OK=yes OCHOCAST_SRC=../ochocast bench/deploy.sh cold 2   # nothing cached (see below)
```

`cold` removes the images this deploy uses (pulled, built, and the base images of
`compose/*/Dockerfile`) and empties the current builder's whole build cache, other projects' cache
included: it asks for `COLD_OK=yes`. `OUT=<file>.csv` appends one line per run.

## Results

2026-12-15, Apple M1 Pro (Docker Desktop 29.10.1, 10 CPUs and 8 GB for Docker), application
`f6989eda`, `main` (`83b56ab`) and this branch run alternately so that both see the same machine.
The machine was busy (load average 8 to 14), which slows Keycloak most. Seconds from `up` to ready,
median (range):

| Images already built, empty volumes | `main` | this branch | n |
|---|---|---|---|
| backend "successfully started" | 40.9 (38.9 to 47.3) | 17.1 (12.0 to 22.4) | 5 |
| whole platform ready (Keycloak last) | 48.0 (38.9 to 67.6) | 33.9 (25.1 to 46.3) | 5 |

| `up --build`, build cache kept, empty volumes | `main` | this branch | n |
|---|---|---|---|
| backend "successfully started" | 42.5 (41.9 to 44.1) | 14.3 (11.3 to 25.1) | 3 |
| whole platform ready (Keycloak last) | 46.7 (42.0 to 52.7) | 33.4 (25.9 to 41.6) | 3 |

On a quieter machine an hour earlier (not alternated): `main` 37.5 s (37.2 to 38.6, n=5), this
branch 22.3 s (19.8 to 31.7, n=5), backend ready in 8 to 12 s.

A first deploy (`cold`) took 144 to 259 s on both, mostly the application's image builds (backend
`npm ci` 75 to 120 s, frontend `npm ci` 30 to 70 s and `react-scripts build` 36 to 60 s) and
downloads, which vary with the network by over a minute between runs: this branch does not change it
measurably (n=4 against n=4). Building the Keycloak image takes 18 to 20 s and ends well before the
application's builds.

## What changed, step by step

| Step | `main` | this branch |
|---|---|---|
| SeaweedFS master leader, then buckets (`s3-init`) | 26 to 33 s (quiet), the backend waits for it | 3 to 4 s |
| Postgres healthy (first check after 5 s, now 2 s) | about 6 s | about 3 s |
| Keycloak, from start to the realm served on :8081 (alone) | 17.6 s (17.5 to 18.7) | 12.9 s (12.7 to 13.0) |

- SeaweedFS with one master waited for a Raft election on every start (about 16 s). Hashicorp Raft
  with `raftBootstrap` makes it leader at once. Tested on a volume written by the old setting, then
  restarted, then back to the old setting: the objects stay readable.
- With S3 up that fast, `s3-init` sometimes ran `weed shell` against a filer still starting, and that
  call hung 60 s (5 runs in 9). It now waits for the S3 port, which opens once the filer serves
  (0 in 8 since).
- Keycloak re-runs its Quarkus build (about 5 s) at every start unless the image was built with
  `kc.sh build` and started with `--optimized`.

## The floor

With images built and an empty database, the deploy cannot finish before Keycloak has created its
database and imported the realms: about 16 s on a quiet machine, more under load.

- Postgres initialises its data directory and runs the init script: about 3 s before Keycloak can connect.
- Keycloak boots the JVM (about 3 s), creates its schema with Liquibase on the empty database
  (about 6 s), sets up its caches (about 1 s), then creates the master realm and imports ochocast
  (about 2 s).

The backend chain (Postgres, migrations, backend start) is done before that. Going lower would mean:

- A database restored from a snapshot instead of created: every install would share the same realm
  keys, admin and client secrets. Not done.
- Postgres without durable writes (`fsync=off`): faster schema creation, unsafe for real data. Not done.
- Another login server than Keycloak, or Keycloak's schema created by the application's images
  ahead of time: an application and architecture change.

For a first deploy, the floor is the application's builds: pulling published images instead
(`tests/images.sh`) would remove them, once the packages can be pulled anonymously.

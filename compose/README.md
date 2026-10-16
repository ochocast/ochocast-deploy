# Ochocast on one machine

Everything in Docker Compose: Caddy (reverse proxy, automatic HTTPS), frontend, backend,
PostgreSQL, Keycloak, SeaweedFS (S3 storage; browsers upload videos to it directly), and optionally
the SFU and the live recorder for live streaming. Videos play as uploaded: no transcoding.
Images are built from a checkout of the Ochocast repository.

## On your computer

```bash
git clone https://github.com/ochocast/ochocast ../../ochocast   # or set OCHOCAST_SRC in .env
./gen-secrets.sh
docker compose up -d --build
```

Open http://ochocast.localhost, click Register, and log in. The first build takes a few minutes.
First time? Follow the step-by-step guide with troubleshooting in the
[main README](../README.md#try-it-on-your-computer).

## On a server

1. A Linux machine with Docker, 2 vCPU and 4 GB RAM or more, ports 80 and 443 open.
2. DNS records pointing at it: `<host>` and `s3.<host>` (and `sfu.<host>` for live streaming).
3. In `.env`: `OCHOCAST_HOST=<host>`, `OCHOCAST_SCHEME=https`, `OCHOCAST_PUBLIC_PORT=443`,
   `KEYCLOAK_SSL_REQUIRED=external`, `ACME_EMAIL=<you>`.
4. `docker compose up -d --build`. Caddy gets the certificates on the first request.

Keycloak reads `keycloak/ochocast-realm.json` **only on its first start**. If you change the host
afterwards, edit the `ochocast` client's redirect URI and web origin in the admin console. An
install started before 2026-10-16 has no `recorder` user: create it in the admin console (password =
`KC_RECORDER_PASSWORD`, which `./gen-secrets.sh` adds) and enable "Direct access grants" on `nest-back`.

## Live streaming

```bash
docker compose -f docker-compose.yml -f sfu.yml up -d --build
```

Adds the SFU control plane (`sfu.<host>`), one worker and the live recorder (a track's "record"
switch saves the live as a video). Open the UDP range
`SFU_UDP_PORT_MIN`-`SFU_UDP_PORT_MAX` (default 50000-50100) and set `SFU_PUBLIC_IP` to the
machine's public IPv4. Always pass both files to later `docker compose` commands.

A Kubernetes install can use this file alone on a VM for its SFU: set the chart's
`sfu.mode=external` and `sfu.external.url=https://sfu.<host>`.

## Administration

- Keycloak admin console: http://localhost:8081/auth/admin, user `admin`, password
  `KEYCLOAK_ADMIN_PASSWORD` from `.env`. Neither the console nor the `master` realm (admin
  logins) is reachable through the public site. From
  another machine: `ssh -L 8081:localhost:8081 <server>`.
- Logs: `docker compose logs -f backend`.
- Backups: the volumes `ochocast_postgres_data` (application and Keycloak databases) and
  `ochocast_s3_data` (files). For example:
  `docker compose exec postgres pg_dumpall -U ochocast > backup.sql`.

## Files

| File | Role |
|---|---|
| `docker-compose.yml` | the platform |
| `sfu.yml` | live streaming add-on |
| `Caddyfile`, `sfu/sfu.caddy` | routes: `/` frontend, `/api` and `/socket.io` backend, `/auth` Keycloak, `s3.` storage, `sfu.` control plane |
| `env.example`, `gen-secrets.sh` | settings and random passwords |
| `keycloak/ochocast-realm.json` | realm with the `ochocast` (browser) and `nest-back` (API) clients and the `recorder` user |
| `postgres/init-keycloak-db.sh` | creates Keycloak's database on first start |
| `backend/db-bootstrap.sh` | builds the schema of an empty database (see `../docs/known-issues.md`) |

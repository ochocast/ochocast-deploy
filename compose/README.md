# Ochocast on one machine

Everything in Docker Compose: Caddy (reverse proxy, automatic HTTPS), frontend, backend,
PostgreSQL, Keycloak, SeaweedFS (S3 storage; browsers upload videos to it directly), and optionally
the SFU and the live recorder for live streaming, and the media add-on (transcoding, merges of
recorded lives, subtitles). Without it, videos play as uploaded. Images are built from a checkout of
the Ochocast repository.

## On your computer

```bash
git clone https://github.com/ochocast/ochocast ../../ochocast   # or set OCHOCAST_SRC in .env
./gen-secrets.sh                                               # warns if the checkout does not fit this template
docker compose up -d --build
```

Open http://ochocast.localhost, click Register, and log in. The first build takes a few minutes.
First time? Follow the step-by-step guide with troubleshooting in the
[main README](../README.md#try-it-on-your-computer).

## On a server

1. A Linux machine with Docker, 2 vCPU and 4 GB RAM or more, ports 80 and 443 open.
2. DNS records pointing at it: `<host>` and `s3.<host>` (and `sfu.<host>` for live streaming).
3. In `.env`: `OCHOCAST_HOST=<host>`, `OCHOCAST_SCHEME=https`, `OCHOCAST_PUBLIC_PORT=443`,
   `KEYCLOAK_SSL_REQUIRED=external`, `ACME_EMAIL=<you>`. For a company: `KEYCLOAK_REGISTRATION_ALLOWED=false`
   (you create the accounts, or connect your identity provider in the admin console) and the
   `KEYCLOAK_SMTP_*` settings with `KEYCLOAK_EMAIL_ENABLED=true` (password reset).
4. `docker compose up -d --build`. Caddy gets the certificates on the first request.
5. Copy `./backups` (one dump a day) off the machine on a schedule, and test a restore once
   (Administration, below).

For more than one machine, high availability or autoscaled live streaming, use the Helm chart
([`docs/production.md`](../docs/production.md)).

Keycloak reads `keycloak/ochocast-realm.json` **only on its first start**. If you change the host
afterwards, edit the `ochocast` client's redirect URI and web origin in the admin console. The
recorder no longer signs in: an older install can delete its `recorder` user in the admin console and
turn off "Direct access grants" on `nest-back`, and `KC_RECORDER_PASSWORD` can leave `.env`.
After updating this folder or the application, run `./gen-secrets.sh` again: it adds the settings a
newer version needs (for example `SFU_CONTROL_TOKEN`), keeps the existing ones, and warns if the
application checkout does not fit this template (`contract/check.py`, `docs/versions.md`).

## Live streaming

```bash
docker compose -f docker-compose.yml -f sfu.yml up -d --build
```

Adds the SFU control plane (`sfu.<host>`), one worker and the live recorder (an organizer arms a
track, and each of its lives is saved as a segment). Open the UDP range
`SFU_UDP_PORT_MIN`-`SFU_UDP_PORT_MAX` (default 50000-50100) and set `SFU_PUBLIC_IP` to the
machine's public IPv4. Always pass both files to later `docker compose` commands.

A Kubernetes install can use this file alone on a VM for its SFU: set the chart's
`sfu.mode=external`, `sfu.external.url=https://sfu.<host>` and `sfu.controlToken.existingSecret`
(a Secret holding this machine's `SFU_CONTROL_TOKEN` under `token`). The internal API is routed only
for requests carrying that token. To record there, also set `SFU_BACKEND_URL` in this machine's `.env`
to the site's public URL, give the chart `sfu.webhookSecret.existingSecret` (this machine's
`SFU_WEBHOOK_SECRET` under `secret`) and enable its recorder.

A worker stopped by `docker compose stop` or an upgrade first waits for its lives to end (up to two
hours, `DRAIN_TIMEOUT`); `docker compose kill sfu` stops it at once.

## Transcoding, merges, montages and subtitles

```bash
docker compose -f docker-compose.yml -f media.yml up -d --build                # add -f sfu.yml for lives
```

Adds what the chart runs with `transcoding.enabled` and `transcription.enabled`: a job queue
(ElasticMQ, in memory), three FFmpeg workers (uploads become HLS renditions; the segments of a
recorded live are merged into one video; video montages are rendered, and their silences analysed),
each fed by a relay, and the Whisper worker that writes
French subtitles every night (`TRANSCRIPTION_CRON`, 02:00 by default). Always pass the same files to
later `docker compose` commands. Needs more of the machine: 4 vCPU and 8 GB of memory, and disk for
the renditions. `WHISPER_MODEL` in `.env` picks the model (`small` by default, downloaded on first
start); the worker stays on and keeps it in memory (about 2 GB for `small`).

**HTTPS everywhere.** The application only sends jobs, accepts their results and downloads audio
over HTTPS, so this add-on needs `OCHOCAST_SCHEME=https` and `OCHOCAST_PUBLIC_PORT=443` in `.env`
(`media-init` stops with that message otherwise):

- **On a server**, nothing more: the site and `s3.<host>` get their Let's Encrypt certificates as
  above.
- **On your computer**, keep `OCHOCAST_HOST=ochocast.localhost`: Caddy signs `*.localhost` with its
  own CA. Tell your system to trust it once, then restart the browser:

  ```bash
  docker compose cp caddy:/data/caddy/pki/authorities/local/root.crt ochocast-local-ca.crt
  # macOS
  sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ochocast-local-ca.crt
  # Linux (Chrome); Firefox: Settings > Certificates > Import
  sudo cp ochocast-local-ca.crt /usr/local/share/ca-certificates/ && sudo update-ca-certificates
  # Windows (administrator PowerShell)
  certutil -addstore -f ROOT ochocast-local-ca.crt
  ```

  The CA lives in the `caddy_data` volume: `docker compose down -v` makes a new one.

Internally, the queue and the Whisper worker are served by Caddy over HTTPS with that internal CA,
on ports the machine does not publish (`media/media.caddy`, `https://caddy:8443` to `8445`).
`media-init` copies the CA's root certificate (never its key) to a volume the backend, the workers
and the relays trust. The queue is on a network of its own with Caddy. The new secrets come from
`./gen-secrets.sh` (run it again on an existing `.env`). A job whose message was lost (the queue was
restarted) is sent again after 6 hours (`TRANSCODING_REDISPATCH_AFTER_SECONDS`, above the queue's
5 deliveries of 65 minutes). To make subtitles now rather than at night, set for example
`TRANSCRIPTION_CRON=*/10 * * * *` and run the same `up -d` again.

## Administration

- Keycloak admin console: http://localhost:8081/auth/admin, user `admin`, password
  `KEYCLOAK_ADMIN_PASSWORD` from `.env`. Neither the console nor the `master` realm (admin
  logins) is reachable through the public site. From
  another machine: `ssh -L 8081:localhost:8081 <server>`.
- Application administrators (site configuration, deleting any video): their e-mail addresses in
  `ADMIN_EMAILS` (comma-separated) in `.env`, then `docker compose up -d admins`. Each gets the role
  within 5 minutes of its first sign-in (`docker compose logs admins`). Removing an address demotes
  nobody: `docker compose exec postgres psql -U ochocast -c "UPDATE user_entity SET role = 'user' WHERE email = '...'"`.
- Logs: `docker compose logs -f backend`.
- Backups: the `backup` service dumps every database (application and Keycloak) once a day into
  `./backups`, kept `BACKUP_RETENTION_DAYS` days. Files are in the volume `ochocast_s3_data`.
  Restore a dump into a fresh install (before it is used):
  `gunzip -c backups/ochocast-<date>.sql.gz | docker compose exec -T postgres psql -U ochocast -d postgres`.

## Files

| File | Role |
|---|---|
| `docker-compose.yml` | the platform |
| `sfu.yml` | live streaming add-on |
| `media.yml`, `media/` | transcoding, merges and subtitles add-on: queue settings, internal HTTPS routes, the chart's `queue-relay.py` (same file, checked by `tests/chart.sh`) |
| `Caddyfile`, `sfu/sfu.caddy` | routes: `/` frontend, `/api` and `/socket.io` backend, `/auth` Keycloak, `s3.` storage, `sfu.` control plane |
| `env.example`, `gen-secrets.sh` | settings and random passwords |
| `keycloak/ochocast-realm.json` | realm with the `ochocast` (browser) and `nest-back` (API) clients |
| `postgres/init-keycloak-db.sh` | creates Keycloak's database on first start |
| `backend/db-bootstrap.sh`, `db-replay.js` | build an empty database with the application's migrations (see `../docs/known-issues.md`) |
| `backend/db-search-schema.js`, `db-repair.js` | add what only migrations create to a database an older version built from the entities |

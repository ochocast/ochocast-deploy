#!/usr/bin/env bash
# db-bootstrap.sh and db-migrate.js against a real PostgreSQL and the real backend image: an empty
# database is built once, and a database that already holds something is never synchronised.
# Usage: tests/bootstrap.sh   (needs docker and an ochocast-backend:local image: tests/compose.sh
#        leaves one, or "docker compose build backend" in compose/; BACKEND_IMAGE=... to use another)
# Uses a throwaway network and PostgreSQL container, removed on exit.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
cd "$(dirname "$0")/.."

image=${BACKEND_IMAGE:-ochocast-backend:local}
pg_image=$(sed -n 's/^    image: \(postgres:.*\)$/\1/p' compose/docker-compose.yml | head -1)
net=ochocast-bootstrap-test-$$ pg=ochocast-bootstrap-pg-$$
files=$PWD/charts/ochocast/files
trap 'docker rm -f "$pg" >/dev/null 2>&1; docker network rm "$net" >/dev/null 2>&1' EXIT

docker image inspect "$image" >/dev/null 2>&1 || { bad "no image $image: build it first"; exit 1; }
docker network create "$net" >/dev/null
docker run -d --name "$pg" --network "$net" -e POSTGRES_PASSWORD=admin "$pg_image" >/dev/null
for _ in $(seq 60); do
  docker exec "$pg" pg_isready -q -U postgres -h 127.0.0.1 2>/dev/null \
    && docker exec "$pg" psql -U postgres -Atc 'select 1' >/dev/null 2>&1 && break
  sleep 1
done

admin() { docker exec "$pg" psql -U postgres -d "$1" -v ON_ERROR_STOP=1 -Atc "$2" 2>&1; }
# The application connects as a plain user owning its database, as the chart and Terraform set it up.
admin postgres "CREATE ROLE ochocast LOGIN PASSWORD 'test'" >/dev/null
new_db() { admin postgres "CREATE DATABASE $1 OWNER ochocast ${2:+TEMPLATE $2}" >/dev/null || bad "could not create database $1"; }
sentinel() { admin "$1" "select count(*) from information_schema.columns where table_name='video_entity' and column_name='sentinel'"; }
recorded() { admin "$1" 'select count(*) from migrations'; }

# Sets $out and $status. in_image <database> <host> <shell command>
# As the chart runs it: read-only root filesystem, the image's unprivileged user, a writable /tmp.
run_as=(--read-only --tmpfs /tmp --user 1000)
in_image() {
  out=$(docker run --rm --network "$net" "${run_as[@]}" \
    -e PG_HOST="$2" -e PG_PORT=5432 -e PG_DATABASE="$1" -e PG_USERNAME=ochocast -e PG_PASSWORD=test \
    -v "$files:/scripts:ro" --entrypoint sh "$image" -c "cd /usr/src/app; $3" 2>&1)
  status=$?
}
bootstrap() { in_image "$1" "${2:-$pg}" 'sh /scripts/db-bootstrap.sh'; }
migrate() { in_image "$1" "$pg" 'node /scripts/db-migrate.js'; }
# As bootstrap, with a "typeorm migration:show" that fails while the database itself is fine.
bootstrap_show_fails() {
  run_as=(--user root)
  in_image "$1" "$pg" 'rm node_modules/.bin/typeorm
    printf "%s\n" "#!/bin/sh" "[ \"\$1\" = migration:show ] && { echo connection terminated >&2; exit 1; }" \
      "exec node /usr/src/app/node_modules/typeorm/cli.js \"\$@\"" > node_modules/.bin/typeorm
    chmod +x node_modules/.bin/typeorm
    sh /scripts/db-bootstrap.sh'
  run_as=(--read-only --tmpfs /tmp --user 1000)
}
untouched() { # untouched <database> <expected recorded migrations>
  [ "$(sentinel "$1")" = 1 ] && [ "$(recorded "$1")" = "$2" ]
}

echo "[empty database]"
new_db base
bootstrap base
[ "$status" = 0 ] && grep -q 'creating the schema' <<<"$out" && ok "schema created from the entities" \
  || bad "bootstrap of an empty database (status $status): $(tail -3 <<<"$out")"
n=$(recorded base)
[ "${n:-0}" -gt 0 ] 2>/dev/null && ok "$n migrations recorded as applied" || bad "no migration recorded: $n"
[ "$(admin base "select to_regclass('ochocast_bootstrap') is null")" = t ] && ok "no in-progress marker left" || bad "marker left behind"
# A column no entity declares: schema:sync drops it, so it shows whether a sync ran.
admin base "ALTER TABLE video_entity ADD COLUMN sentinel text" >/dev/null

echo "[used database]"
bootstrap base
[ "$status" = 0 ] && grep -q 'already initialised' <<<"$out" && untouched base "$n" \
  && ok "second run does nothing" || bad "second run (status $status): $(tail -3 <<<"$out")"

new_db show_fails base
bootstrap_show_fails show_fails
grep -q 'creating the schema' <<<"$out" && bad "a failed migration:show started a schema sync" || ok "a failed migration:show starts no schema sync"
untouched show_fails "$n" && ok "...and the data and migration records are intact" || bad "database changed after a failed migration:show"

echo "[database holding tables, no recorded migration]"
new_db emptied base
admin emptied 'DELETE FROM migrations' >/dev/null
bootstrap emptied
[ "$status" != 0 ] && grep -q 'refusing' <<<"$out" && ok "refused: empty migration history" || bad "not refused (status $status): $(tail -2 <<<"$out")"
untouched emptied 0 && ok "...tables and history unchanged" || bad "database changed despite no recorded migration"

new_db dropped base
admin dropped 'DROP TABLE migrations' >/dev/null
bootstrap dropped
[ "$status" != 0 ] && grep -q 'refusing' <<<"$out" && [ "$(sentinel dropped)" = 1 ] \
  && ok "refused: no migrations table" || bad "not refused without a migrations table (status $status): $(tail -2 <<<"$out")"

new_db other_owner
admin other_owner 'CREATE TABLE owned_by_someone_else (id int)' >/dev/null
bootstrap other_owner
[ "$status" != 0 ] && grep -q 'refusing' <<<"$out" && ok "refused: a table this user has no right on still counts" \
  || bad "not refused with another owner's table (status $status): $(tail -2 <<<"$out")"

new_db through_migrate emptied
migrate through_migrate
[ "$status" != 0 ] && grep -q 'refusing' <<<"$out" && untouched through_migrate 0 \
  && ok "the chart's db-migrate.js stops on the refusal" || bad "db-migrate.js went on (status $status): $(tail -2 <<<"$out")"

echo "[database unreachable]"
bootstrap base nowhere.invalid
[ "$status" != 0 ] && ! grep -q 'creating the schema' <<<"$out" && ok "stops, without trying to build anything" \
  || bad "unreachable database (status $status): $(tail -2 <<<"$out")"

echo "[first start interrupted]"
new_db interrupted
admin interrupted 'CREATE TABLE ochocast_bootstrap (started_at timestamptz); ALTER TABLE ochocast_bootstrap OWNER TO ochocast' >/dev/null
in_image interrupted "$pg" 'node_modules/.bin/typeorm schema:sync -d dist/config/typeorm.config.js'
[ "$status" = 0 ] || bad "could not prepare the interrupted state: $(tail -2 <<<"$out")"
bootstrap interrupted
[ "$status" = 0 ] && [ "$(recorded interrupted)" = "$n" ] && [ "$(admin interrupted "select to_regclass('ochocast_bootstrap') is null")" = t ] \
  && ok "the next start finishes the job" || bad "interrupted first start not resumed (status $status): $(tail -3 <<<"$out")"

# A marker proves that a first start began, not that nothing was restored into the database since.
marker='CREATE TABLE ochocast_bootstrap (started_at timestamptz); ALTER TABLE ochocast_bootstrap OWNER TO ochocast'
new_db restored base
admin restored "DELETE FROM migrations; $marker; CREATE TABLE restored_data AS SELECT 1 AS id; ALTER TABLE restored_data OWNER TO ochocast" >/dev/null
bootstrap restored
[ "$status" != 0 ] && grep -q 'refusing' <<<"$out" && ok "refused: marker, but a table holds data" \
  || bad "not refused with a marker and data (status $status): $(tail -2 <<<"$out")"
untouched restored 0 && ok "...tables and history unchanged" || bad "database changed despite holding data"

new_db unreadable base
admin unreadable "DELETE FROM migrations; $marker; CREATE TABLE owned_by_someone_else AS SELECT 1 AS id" >/dev/null
bootstrap unreadable
[ "$status" != 0 ] && untouched unreadable 0 && ok "stopped: marker, and a table this user cannot read" \
  || bad "went on past an unreadable table (status $status): $(tail -2 <<<"$out")"

new_db finished base
admin finished 'CREATE TABLE ochocast_bootstrap (started_at timestamptz); ALTER TABLE ochocast_bootstrap OWNER TO ochocast' >/dev/null
bootstrap finished
[ "$status" = 0 ] && grep -q 'already initialised' <<<"$out" && untouched finished "$n" && [ "$(admin finished "select to_regclass('ochocast_bootstrap') is null")" = t ] \
  && ok "stopped after recording the migrations: only the marker is cleaned up" || bad "marker left over a finished bootstrap (status $status): $(tail -2 <<<"$out")"

echo
[ "$fails" -eq 0 ] && echo "all bootstrap tests passed" || { echo "$fails bootstrap test(s) failed"; exit 1; }

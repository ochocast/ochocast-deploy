#!/usr/bin/env bash
# The database's first start against a real PostgreSQL and the real backend image: an empty database
# is built once, a database that already holds something is never synchronised, and both end with the
# content search tables. Those are checked through the two commands installations run: db-migrate.js
# (chart) and the command of the db-bootstrap service (Compose).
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
tmp=$(mktemp -d) && chmod 755 "$tmp"
trap 'docker rm -f "$pg" >/dev/null 2>&1; docker network rm "$net" >/dev/null 2>&1; rm -rf "$tmp"' EXIT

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

# As the application's user: both tables, and an accent-insensitive match through both text search
# configurations (2 in all: "ete" matches the accented word only through unaccent).
search_state() {
  docker exec "$pg" psql -U postgres -d "$1" -v ON_ERROR_STOP=1 -qAtc "SET ROLE ochocast; SELECT
    (SELECT count(*) FROM video_transcript) + (SELECT count(*) FROM video_transcript_segment)
    + (to_tsvector('ochocast_fr', U&'\\00C9t\\00E9') @@ to_tsquery('ochocast_fr', 'ete'))::int
    + (to_tsvector('ochocast_exact', U&'\\00C9t\\00E9') @@ to_tsquery('ochocast_exact', 'ete'))::int" 2>&1
}
# The whole schema, indexes included (newer pg_dump versions add a random \restrict key).
schema() { docker exec "$pg" pg_dump -U postgres -s --no-owner --no-acl "$1" | grep -v '^\\\(un\)\{0,1\}restrict '; }
# Usable, and the schema the application's own migration creates ($tmp/expected.sql).
search_ready() {
  [ "$(search_state "$1")" = 2 ] && schema "$1" >"$tmp/got.sql" && cmp -s "$tmp/expected.sql" "$tmp/got.sql"
}
# What is wrong, for the failure messages.
search_diff() { tail -2 <<<"$out"; search_state "$1" | tail -1; schema "$1" | diff "$tmp/expected.sql" - | grep '^[<>] [^-]' | head -5; }

# Sets $out and $status. in_image <database> <host> <shell command>
# As the chart runs it: read-only root filesystem, the image's unprivileged user, a writable /tmp.
run_as=(--read-only --tmpfs /tmp --user 1000)
extra=() # more docker arguments, for both ways of starting
in_image() {
  out=$(docker run --rm --network "$net" "${run_as[@]}" ${extra[@]+"${extra[@]}"} \
    -e PG_HOST="$2" -e PG_PORT=5432 -e PG_DATABASE="$1" -e PG_USERNAME=ochocast -e PG_PASSWORD=test \
    -v "$files:/scripts:ro" --entrypoint sh "$image" -c "cd /usr/src/app; $3" 2>&1)
  status=$?
}
bootstrap() { in_image "$1" "${2:-$pg}" 'sh /scripts/db-bootstrap.sh'; }
migrate() { in_image "$1" "$pg" 'node /scripts/db-migrate.js'; }

# The db-bootstrap service of Compose, command and mounts read from its file.
docker compose -f compose/docker-compose.yml config --no-interpolate --format json | jq '.services["db-bootstrap"]' >"$tmp/service.json"
compose_cmd=() compose_mounts=()
while IFS= read -r arg; do compose_cmd+=("$arg"); done < <(jq -r '(.entrypoint // [])[], (.command // [])[]' "$tmp/service.json")
while IFS= read -r arg; do compose_mounts+=(-v "$arg"); done < <(jq -r '.volumes[] | "\(.source):\(.target):ro"' "$tmp/service.json")
[ "${#compose_cmd[@]}" -gt 0 ] && [ "${#compose_mounts[@]}" -gt 0 ] || { bad "no db-bootstrap service in compose/docker-compose.yml"; exit 1; }
compose_start() {
  out=$(docker run --rm --network "$net" ${extra[@]+"${extra[@]}"} \
    -e PG_HOST="$pg" -e PG_PORT=5432 -e PG_DATABASE="$1" -e PG_USERNAME=ochocast -e PG_PASSWORD=test \
    "${compose_mounts[@]}" --entrypoint "${compose_cmd[0]}" "$image" "${compose_cmd[@]:1}" 2>&1)
  status=$?
}
start() { # start chart|compose <database>
  if [ "$1" = chart ]; then migrate "$2"; else compose_start "$2"; fi
}

# Kills the process (SIGKILL) at the moment KILL_AT names: "fake", before the migrations are recorded,
# or a number, before that statement of db-search-schema.js (reads and BEGIN not counted).
cat >"$tmp/kill.js" <<'JS'
const at = process.env.KILL_AT;
const die = (when) => {
  require('fs').writeSync(2, `killed before ${when}\n`);
  process.kill(process.pid, 'SIGKILL');
  process.reallyExit(137);
};
if (at === 'fake' && process.argv.includes('--fake')) die('recording the migrations');
if (/db-search-schema\.js$/.test(process.argv[1] || '') && Number(at)) {
  const { Client } = require('module').createRequire('/usr/src/app/')('pg');
  const query = Client.prototype.query;
  let n = 0;
  Client.prototype.query = function (sql, ...rest) {
    if (!/^\s*(SELECT|BEGIN)/i.test(sql) && ++n === Number(at)) die(`statement ${n}`);
    return query.call(this, sql, ...rest);
  };
}
JS
start_killed() { # start_killed chart|compose <database> <when>
  # --init: the command must not be process 1, which ignores its own SIGKILL.
  extra=(--init -v "$tmp/kill.js:/kill.js:ro" -e NODE_OPTIONS=--require=/kill.js -e KILL_AT="$3")
  start "$1" "$2"
  extra=()
}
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
new_db no_search base # for the content search checks below: built, without the search tables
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

# Tables no entity declares, so schema:sync cannot create them, and the bootstrap records their
# migration without running it.
migration=$(docker run --rm --entrypoint sh "$image" -c 'cd /usr/src/app/dist/migrations; ls *-AddContentSearch.js' 2>/dev/null)
if [ -z "$migration" ]; then
  echo "[content search: this application has none]"
  for way in chart compose; do
    new_db "none_$way"
    start "$way" "none_$way"
    [ "$status" = 0 ] && grep -q 'application without content search' <<<"$out" && [ "$(recorded "none_$way")" = "$n" ] \
      && ok "$way: first start without search tables" || bad "$way: first start without content search (status $status): $(tail -3 <<<"$out")"
  done
else
  # The reference: the same database, with the application's own migration really run.
  new_db reference no_search
  [ "$(admin reference "select to_regclass('video_transcript') is null and to_regclass('video_transcript_segment') is null")" = t ] \
    || bad "the bootstrap alone left search tables: these checks prove nothing"
  admin reference "DELETE FROM migrations WHERE name LIKE 'AddContentSearch%'" >/dev/null
  in_image reference "$pg" 'node_modules/.bin/typeorm migration:run -d dist/config/typeorm.config.js'
  [ "$status" = 0 ] && [ "$(search_state reference)" = 2 ] && schema reference >"$tmp/expected.sql" \
    || { bad "could not run the application's search migration: $(tail -3 <<<"$out")"; exit 1; }

  for way in chart compose; do
    echo "[content search: $way]"
    new_db "empty_$way"
    start "$way" "empty_$way"
    [ "$status" = 0 ] && search_ready "empty_$way" && [ "$(recorded "empty_$way")" = "$n" ] \
      && ok "empty database: the tables and indexes of the application's migration, usable by its user" \
      || bad "empty database (status $status): $(search_diff "empty_$way")"
    start "$way" "empty_$way"
    [ "$status" = 0 ] && grep -q 'db-search-schema: nothing to do' <<<"$out" && search_ready "empty_$way" \
      && ok "...and the next start changes nothing" || bad "second start (status $status): $(search_diff "empty_$way")"

    new_db "old_$way" no_search
    admin "old_$way" "CREATE TABLE kept AS SELECT 1 AS id" >/dev/null
    start "$way" "old_$way"
    [ "$status" = 0 ] && grep -q 'already initialised' <<<"$out" && [ "$(recorded "old_$way")" = "$n" ] && [ "$(admin "old_$way" 'select count(*) from kept')" = 1 ] \
      && admin "old_$way" 'DROP TABLE kept' >/dev/null && search_ready "old_$way" \
      && ok "database first started without them: created, the rest unchanged" || bad "database without search tables (status $status): $(search_diff "old_$way")"

    new_db "late_$way"
    start_killed "$way" "late_$way" fake
    [ "$status" != 0 ] && grep -q 'killed before recording' <<<"$out" && [ "$(admin "late_$way" "select to_regclass('migrations') is null")" = t ] \
      || bad "could not interrupt before the migrations are recorded (status $status): $(tail -2 <<<"$out")"
    start "$way" "late_$way"
    [ "$status" = 0 ] && [ "$(recorded "late_$way")" = "$n" ] && search_ready "late_$way" \
      && ok "killed before the migrations are recorded: the next start finishes" || bad "late interruption not resumed (status $status): $(search_diff "late_$way")"

    # Every statement in turn, until db-search-schema.js gets to its end.
    at=1 lost=
    while [ "$at" -le 50 ]; do
      new_db "kill_${way}_$at" no_search
      start_killed "$way" "kill_${way}_$at" "$at"
      grep -q "killed before statement $at" <<<"$out" || break
      [ "$status" != 0 ] || lost="$lost statement $at: the killed start reported success;"
      start "$way" "kill_${way}_$at"
      [ "$status" = 0 ] && search_ready "kill_${way}_$at" || lost="$lost statement $at (status $status): $(search_diff "kill_${way}_$at");"
      at=$((at + 1))
    done
    [ "$status" = 0 ] && [ "$at" -gt 6 ] && [ -z "$lost" ] && ok "killed before each of the $((at - 1)) statements creating them: the next start finishes" \
      || bad "killed while creating them (last status $status, $((at - 1)) statements):$lost"

    # A user that may not create the extension: stopped every time, until an administrator does.
    new_db "denied_$way"
    admin "denied_$way" "ALTER DATABASE denied_$way OWNER TO postgres; GRANT ALL ON SCHEMA public TO ochocast; CREATE EXTENSION \"uuid-ossp\"" >/dev/null
    start "$way" "denied_$way"
    first=$status
    grep -q 'db-search-schema: permission denied to create extension "unaccent"' <<<"$out" || first=0
    start "$way" "denied_$way"
    [ "$first" != 0 ] && [ "$status" != 0 ] && [ "$(admin "denied_$way" "select to_regclass('video_transcript') is null")" = t ] \
      && ok "stopped, twice: this user may not create the unaccent extension" || bad "went on without unaccent (status $first, $status): $(tail -3 <<<"$out")"
    admin "denied_$way" 'CREATE EXTENSION unaccent' >/dev/null
    start "$way" "denied_$way"
    [ "$status" = 0 ] && search_ready "denied_$way" && ok "...and the next start finishes once it exists" \
      || bad "not resumed after the extension was created (status $status): $(search_diff "denied_$way")"

    # An application without content search: no src/search, no such migration.
    : >"$tmp/empty.js"
    new_db "none_$way"
    extra=(--tmpfs /usr/src/app/dist/search -v "$tmp/empty.js:/usr/src/app/dist/migrations/$migration:ro")
    start "$way" "none_$way"
    extra=()
    [ "$status" = 0 ] && grep -q 'application without content search' <<<"$out" && [ "$(recorded "none_$way")" = $((n - 1)) ] \
      && ok "application without content search: nothing more to do" || bad "application without content search (status $status): $(tail -3 <<<"$out")"
  done
fi

echo
[ "$fails" -eq 0 ] && echo "all bootstrap tests passed" || { echo "$fails bootstrap test(s) failed"; exit 1; }

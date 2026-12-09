#!/usr/bin/env bash
# The database's first start against a real PostgreSQL and the real backend image, through the two
# commands installations run: db-migrate.js (chart) and the command of the db-bootstrap service
# (Compose). An empty database is built once, by the application's own migrations (db-replay.js), and
# ends with every object they create; a database that already holds something is never rebuilt; a
# database built by the previous bootstrap (entities, migrations recorded without running them) gets
# the content search tables and the rest of what it lacks.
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
# Usable, and the schema expected: <database> [file], by default $tmp/expected.sql (a database built
# the previous way, then the application's own search migration and db-repair.js).
search_ready() {
  [ "$(search_state "$1")" = 2 ] && schema "$1" >"$tmp/got.sql" && cmp -s "${2:-$tmp/expected.sql}" "$tmp/got.sql"
}
# What is wrong, for the failure messages.
search_diff() { tail -2 <<<"$out"; search_state "$1" | tail -1; schema "$1" | diff "${2:-$tmp/expected.sql}" - | grep '^[<>] [^-]' | head -5; }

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
typeorm() { in_image "$1" "$pg" "node_modules/.bin/typeorm $2 -d dist/config/typeorm.config.js"; }
# As the previous version of the bootstrap built a database: from the entities, every migration
# recorded without running it.
old_way() {
  typeorm "$1" schema:sync
  [ "$status" = 0 ] && typeorm "$1" 'migration:run --fake' && [ "$status" = 0 ] && [ "$(recorded "$1")" = "$n" ]
}
app_tables() { admin "$1" "select count(*) from pg_tables where schemaname = 'public' and tablename <> 'ochocast_bootstrap'"; }

# Every table, index, text search configuration and extension that the up() of a migration of this
# application creates, or a module it calls (the content search schema), read from the image's
# compiled migrations: SQL statements, and TypeORM's Table and TableIndex objects. Prints a query
# listing those missing from a database.
cat >"$tmp/objects.js" <<'JS'
const fs = require('fs');
const path = require('path');
const dir = '/usr/src/app/dist/migrations';
const found = new Map();
const seen = new Set();
const add = (kind, quote, name) => {
  if (/^on$/i.test(name)) return; // an index without a name
  found.set(`${kind} ${quote ? name : name.toLowerCase()}`, [kind, quote ? name : name.toLowerCase()]);
};
const ifNot = String.raw`(?:IF\s+NOT\s+EXISTS\s+)?`;
const patterns = [
  ['table', new RegExp(String.raw`CREATE\s+(?:UNLOGGED\s+)?TABLE\s+${ifNot}(")?([\w$]+)`, 'gi')],
  ['index', new RegExp(String.raw`CREATE\s+(?:UNIQUE\s+)?INDEX\s+(?:CONCURRENTLY\s+)?${ifNot}(")?([\w$]+)`, 'gi')],
  ['tsconfig', new RegExp(String.raw`CREATE\s+TEXT\s+SEARCH\s+CONFIGURATION\s+${ifNot}(")?([\w$]+)`, 'gi')],
  ['extension', new RegExp(String.raw`CREATE\s+EXTENSION\s+${ifNot}(")?([\w$-]+)`, 'gi')],
  ['table', /new\s+[\w$.]*\bTable\(\{\s*name:\s*(['"`])([^'"`]+)/g],
  ['index', /new\s+[\w$.]*\bTableIndex\(\{\s*name:\s*(['"`])([^'"`]+)/g],
];
const scan = (file, upOnly) => {
  if (seen.has(file)) return;
  seen.add(file);
  let src = fs.readFileSync(file, 'utf8');
  for (const [, dep] of src.matchAll(/require\("(\.[^"]+)"\)/g)) {
    scan(require.resolve(path.resolve(path.dirname(file), dep)), false);
  }
  const down = src.search(/\basync\s+down\s*\(/);
  if (upOnly && down > 0) src = src.slice(0, down);
  for (const [kind, re] of patterns) for (const m of src.matchAll(re)) add(kind, m[1], m[2]);
};
for (const f of fs.readdirSync(dir).filter((f) => f.endsWith('.js')).sort()) scan(path.join(dir, f), true);
const q = (s) => `'${s.replace(/'/g, "''")}'`;
const rows = [...found.values()].map(([kind, name]) => `(${q(kind)}, ${q(name)})`).join(', ');
console.log(`${found.size}|${[...found.keys()].join(', ')}|SELECT v.kind || ' ' || v.name FROM (VALUES ${rows}) v(kind, name) WHERE NOT CASE v.kind
  WHEN 'table' THEN EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'public' AND c.relname = v.name AND c.relkind IN ('r', 'p'))
  WHEN 'index' THEN EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'public' AND c.relname = v.name AND c.relkind = 'i')
  WHEN 'tsconfig' THEN EXISTS (SELECT 1 FROM pg_ts_config WHERE cfgname = v.name)
  WHEN 'extension' THEN EXISTS (SELECT 1 FROM pg_extension WHERE extname = v.name) END`);
JS
objects=$(docker run --rm -v "$tmp/objects.js:/objects.js:ro" --entrypoint node "$image" /objects.js 2>&1)
objects_n=${objects%%|*}; objects_sql=${objects#*|}; objects_list=${objects_sql%%|*}; objects_sql=${objects_sql#*|}
# The parser must at least see what made this test necessary.
[ "${objects_n:-0}" -gt 20 ] 2>/dev/null && grep -q 'table transcription_runtime' <<<"$objects_list" \
  && grep -q 'index video_upload_expired' <<<"$objects_list" && grep -q 'tsconfig ochocast_fr' <<<"$objects_list" \
  || { bad "could not list the objects the migrations create: $(head -c 300 <<<"$objects")"; exit 1; }
echo "  info  the migrations create $objects_n objects: $objects_list"
missing() { admin "$1" "$objects_sql" | paste -sd, -; }
complete() { # complete <database>: every object, transcription_runtime's row, nothing pending
  [ -z "$(missing "$1")" ] && [ "$(admin "$1" 'select count(*) from transcription_runtime where id = 1')" = 1 ] || return 1
  typeorm "$1" migration:run
  [ "$status" = 0 ] && grep -q 'No migrations are pending' <<<"$out"
}
why() { echo "status $status, missing: $(missing "$1"), $(tail -2 <<<"$out" | tr '\n' ' ')"; }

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

# Kills the process (SIGKILL) at the moment KILL_AT names: a number, before that statement of
# db-search-schema.js (reads and BEGIN not counted), or a migration name (its start), before
# db-replay.js runs that migration.
cat >"$tmp/kill.js" <<'JS'
const at = process.env.KILL_AT;
const die = (when) => {
  require('fs').writeSync(2, `killed before ${when}\n`);
  process.kill(process.pid, 'SIGKILL');
  process.reallyExit(137);
};
if (at && !Number(at) && /db-replay\.js$/.test(process.argv[1] || '')) {
  const { MigrationExecutor } = require('module').createRequire('/usr/src/app/')('typeorm');
  const execute = MigrationExecutor.prototype.executeMigration;
  MigrationExecutor.prototype.executeMigration = function (migration) {
    if (migration.name.startsWith(at)) die(migration.name);
    return execute.call(this, migration);
  };
}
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
[ "$status" = 0 ] && grep -q "running the application's migrations" <<<"$out" && grep -q 'db-replay: done' <<<"$out" \
  && ok "schema built by the application's migrations" || bad "bootstrap of an empty database (status $status): $(tail -3 <<<"$out")"
grep -E 'db-replay: (from the entities|[0-9]+ difference)' <<<"$out" | sed 's/^/  info  /'
n=$(recorded base)
[ "${n:-0}" -gt 0 ] 2>/dev/null && ok "$n migrations recorded as applied" || bad "no migration recorded: $n"
[ "$(admin base "select to_regclass('ochocast_bootstrap') is null")" = t ] && ok "no in-progress marker left" || bad "marker left behind"
complete base && ok "every object the migrations create, transcription_runtime's row, nothing pending for migration:run" \
  || bad "empty database not complete ($(why base))"
# Recorded as TypeORM records them: one row per migration, timestamp from the name.
[ "$(admin base "select count(*) from migrations where name like '%' || timestamp::text")" = "$n" ] \
  && ok "each migration recorded with its name and timestamp" || bad "migrations recorded differently from TypeORM"
new_db pristine base # the replayed database, before anything else changes it
schema pristine >"$tmp/pristine.sql"
# A column no entity declares: schema:sync drops it, so it shows whether a sync ran.
admin base "ALTER TABLE video_entity ADD COLUMN sentinel text" >/dev/null

echo "[used database]"
bootstrap base
[ "$status" = 0 ] && grep -q 'already initialised' <<<"$out" && untouched base "$n" \
  && ok "second run does nothing" || bad "second run (status $status): $(tail -3 <<<"$out")"

new_db show_fails base
bootstrap_show_fails show_fails
grep -q "running the application's migrations" <<<"$out" && bad "a failed migration:show started a schema build" || ok "a failed migration:show starts no schema build"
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
[ "$status" != 0 ] && ! grep -q "running the application's migrations" <<<"$out" && ok "stops, without trying to build anything" \
  || bad "unreachable database (status $status): $(tail -2 <<<"$out")"

echo "[first start interrupted]"
# By the previous version of the bootstrap: empty tables built from the entities, nothing recorded.
new_db interrupted
admin interrupted 'CREATE TABLE ochocast_bootstrap (started_at timestamptz); ALTER TABLE ochocast_bootstrap OWNER TO ochocast' >/dev/null
typeorm interrupted schema:sync
[ "$status" = 0 ] || bad "could not prepare the interrupted state: $(tail -2 <<<"$out")"
bootstrap interrupted
[ "$status" = 0 ] && grep -q 'removed the [0-9]* empty table' <<<"$out" && [ "$(recorded interrupted)" = "$n" ] \
  && [ "$(admin interrupted "select to_regclass('ochocast_bootstrap') is null")" = t ] && complete interrupted \
  && ok "older version, killed after building the tables: the next start replaces them by the migrations' own" \
  || bad "interrupted first start not resumed ($(why interrupted))"

# By this version, killed (SIGKILL) before the first migration; and before the one that runs out of
# timestamp order, right after the migration creating its table (a plain "migration:run" would now
# fail on it).
for at in Migrations0727693178725 AddChatMessageEditsAndReactions; do
  db=killed_$(tr "[:upper:]" "[:lower:]" <<<"$at")
  new_db "$db"
  start_killed chart "$db" "$at"
  [ "$status" != 0 ] && grep -q "killed before $at" <<<"$out" || bad "could not kill the replay before $at (status $status): $(tail -2 <<<"$out")"
  done_before=$(recorded "$db" | grep -E "^[0-9]+\$" || echo 0)
  migrate "$db"
  [ "$status" = 0 ] && grep -q 'first start was interrupted' <<<"$out" && [ "$(recorded "$db")" = "$n" ] \
    && [ "$(admin "$db" "select to_regclass('ochocast_bootstrap') is null")" = t ] && complete "$db" \
    && ok "killed before $at ($done_before recorded): the next start finishes in the same order" \
    || bad "replay killed before $at not resumed ($(why "$db"))"
done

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
[ "$status" = 0 ] && grep -q 'nothing to replay' <<<"$out" && untouched finished "$n" && [ "$(admin finished "select to_regclass('ochocast_bootstrap') is null")" = t ] \
  && ok "stopped after recording the migrations: only the marker is cleaned up" || bad "marker left over a finished bootstrap (status $status): $(tail -2 <<<"$out")"

echo "[the replay fails loudly]"
# A migration that fails: the bootstrap stops, nothing else builds the schema, and the next start
# tries again (a type takes the name of the first table).
new_db broken
admin broken 'CREATE TYPE track_entity AS (id int)' >/dev/null
bootstrap broken
first=$status
grep -q 'db-replay: migration Migrations0727693178725 failed' <<<"$out" || first=0
bootstrap broken
[ "$first" != 0 ] && [ "$status" != 0 ] && grep -q 'failed' <<<"$out" && [ "$(app_tables broken)" = 0 ] \
  && ok "a failing migration stops every start, and no table is created" || bad "failing migration (status $first, $status, $(app_tables broken) tables): $(tail -2 <<<"$out")"

# A migration of RUN_AFTER (db-replay.js) the application no longer has: stopped before any change.
chat=$(docker run --rm --entrypoint sh "$image" -c 'cd /usr/src/app/dist/migrations; ls *-CreateChatMessagesTable.js' 2>/dev/null)
: >"$tmp/empty.js"
new_db renamed
extra=(-v "$tmp/empty.js:/usr/src/app/dist/migrations/$chat:ro")
bootstrap renamed
extra=()
[ -n "$chat" ] && [ "$status" != 0 ] && grep -q 'CreateChatMessagesTable1760381861504 (RUN_AFTER in db-replay.js) is not in this application' <<<"$out" \
  && [ "$(app_tables renamed)" = 0 ] && ok "a listed migration missing from the application: stopped, nothing created" \
  || bad "missing RUN_AFTER migration (status $status, $(app_tables renamed) tables): $(tail -2 <<<"$out")"

echo "[chart start: db-migrate.js on an empty database]"
new_db fresh
migrate fresh
[ "$status" = 0 ] && grep -q "running the application's migrations" <<<"$out" && grep -q 'db-repair: nothing to repair' <<<"$out" \
  && complete fresh && ok "built by the migrations, nothing to repair, nothing pending" || bad "chart start on an empty database ($(why fresh))"
schema fresh >"$tmp/fresh.sql"
cmp -s "$tmp/fresh.sql" "$tmp/pristine.sql" && ok "same schema as the bootstrap alone" \
  || bad "db-migrate.js changed the replayed schema: $(diff "$tmp/pristine.sql" "$tmp/fresh.sql" | grep '^[<>] [^-]' | head -3)"
migrate fresh
schema fresh >"$tmp/fresh2.sql"
[ "$status" = 0 ] && grep -q 'already initialised' <<<"$out" && grep -q 'db-repair: nothing to repair' <<<"$out" \
  && cmp -s "$tmp/fresh.sql" "$tmp/fresh2.sql" && ok "the next start changes nothing" || bad "second chart start ($(why fresh))"
# Every table and column the entities use exists: what schema:sync would still do changes no more
# than types, defaults and the names of indexes and constraints (listed, not a failure). A column
# whose type differs is dropped and added again by sync: it exists, and does not count.
typeorm fresh schema:log
statements=$(grep -E '^\s*(ALTER|CREATE|DROP|COMMENT)' <<<"$out")
echo "  info  schema:log after the replay: $(grep -c . <<<"$statements") statement(s)"
sed 's/^/          /' <<<"$statements" | cut -c1-200 | head -80
absent=$(grep -E '^\s*CREATE TABLE' <<<"$statements" | head -3)
while read -r table column; do
  [ -n "$table" ] || continue
  [ "$(admin fresh "select count(*) from information_schema.columns where table_schema = 'public' and table_name = '$table' and column_name = '$column'")" = 1 ] \
    || absent="$absent $table.$column"
done < <(sed -nE 's/^\s*ALTER TABLE "([^"]+)" ADD "([^"]+)".*/\1 \2/p' <<<"$statements")
[ "$status" = 0 ] && [ -z "$absent" ] && ok "every table and column of the entities exists" \
  || bad "tables or columns of the entities missing (status $status): $absent"

echo "[database built by the previous bootstrap: entities, migrations recorded without running them]"
new_db legacy
old_way legacy && [ "$(admin legacy "select to_regclass('transcription_runtime') is null")" = t ] \
  || { bad "could not build a database the previous way: $(tail -2 <<<"$out")"; }
echo "  info  missing before the repair: $(missing legacy)"
new_db legacy_compose legacy
admin legacy "ALTER TABLE video_entity ADD COLUMN sentinel text" >/dev/null
new_db legacy_votes legacy
migrate legacy
[ "$status" = 0 ] && grep -q 'already initialised' <<<"$out" && grep -q 'db-repair: AddAutomaticTranscription1791540000000 is recorded but its table transcription_runtime is missing' <<<"$out" \
  && untouched legacy "$n" && complete legacy && ok "repaired: every object the migrations create, transcription_runtime's row; data and history kept" \
  || bad "previous bootstrap not repaired ($(why legacy))"
schema legacy >"$tmp/legacy.sql"
migrate legacy
schema legacy >"$tmp/legacy2.sql"
[ "$status" = 0 ] && grep -q 'db-repair: nothing to repair' <<<"$out" && cmp -s "$tmp/legacy.sql" "$tmp/legacy2.sql" \
  && ok "the next start changes nothing" || bad "second start after the repair ($(why legacy))"

# Votes the missing unique index would have refused: kept, reported, and the start goes on.
vote="'00000000-0000-0000-0000-000000000001'"
admin legacy_votes "SET session_replication_role = replica;
  INSERT INTO poll_votes (\"pollId\", \"responseIndex\", \"userId\") VALUES ($vote, 0, $vote), ($vote, 1, $vote)" >/dev/null \
  || bad "could not insert duplicate votes"
migrate legacy_votes
[ "$status" = 0 ] && grep -q 'WARNING index UQ_poll_votes_poll_user not created' <<<"$out" \
  && [ "$(admin legacy_votes 'select count(*) from poll_votes')" = 2 ] && [ "$(missing legacy_votes)" = 'index UQ_poll_votes_poll_user' ] \
  && ok "rows breaking a unique index: kept and reported, the rest repaired" || bad "duplicate votes ($(why legacy_votes))"

echo "[compose: the db-bootstrap service's command and mounts]"
new_db compose_fresh
start compose compose_fresh
[ "$status" = 0 ] && complete compose_fresh && ok "empty database: complete (${compose_cmd[*]})" \
  || bad "compose command on an empty database ($(why compose_fresh))"
start compose legacy_compose
[ "$status" = 0 ] && complete legacy_compose && ok "previous bootstrap: repaired" || bad "compose command on a previous bootstrap ($(why legacy_compose))"

# Content search: tables no entity declares. The previous bootstrap recorded their migration without
# running it; the replay runs it.
new_db no_search
old_way no_search || bad "could not build a database the previous way: $(tail -2 <<<"$out")"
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
  [ "$status" = 0 ] && [ "$(search_state reference)" = 2 ] \
    || { bad "could not run the application's search migration: $(tail -3 <<<"$out")"; exit 1; }
  in_image reference "$pg" 'node /scripts/db-repair.js' # what every start adds to such a database
  [ "$status" = 0 ] && schema reference >"$tmp/expected.sql" || { bad "could not repair the reference: $(tail -3 <<<"$out")"; exit 1; }

  for way in chart compose; do
    echo "[content search: $way]"
    # An empty database: the schema of the replay ($tmp/pristine.sql).
    new_db "empty_$way"
    start "$way" "empty_$way"
    [ "$status" = 0 ] && search_ready "empty_$way" "$tmp/pristine.sql" && [ "$(recorded "empty_$way")" = "$n" ] \
      && ok "empty database: the tables and indexes of the application's migration, usable by its user" \
      || bad "empty database (status $status): $(search_diff "empty_$way" "$tmp/pristine.sql")"
    start "$way" "empty_$way"
    [ "$status" = 0 ] && grep -q 'db-search-schema: nothing to do' <<<"$out" && search_ready "empty_$way" "$tmp/pristine.sql" \
      && ok "...and the next start changes nothing" || bad "second start (status $status): $(search_diff "empty_$way" "$tmp/pristine.sql")"

    new_db "old_$way" no_search
    admin "old_$way" "CREATE TABLE kept AS SELECT 1 AS id" >/dev/null
    start "$way" "old_$way"
    [ "$status" = 0 ] && grep -q 'already initialised' <<<"$out" && [ "$(recorded "old_$way")" = "$n" ] && [ "$(admin "old_$way" 'select count(*) from kept')" = 1 ] \
      && admin "old_$way" 'DROP TABLE kept' >/dev/null && search_ready "old_$way" \
      && ok "database first started without them: created, the rest unchanged" || bad "database without search tables (status $status): $(search_diff "old_$way")"

    new_db "late_$way"
    start_killed "$way" "late_$way" AddContentSearch
    [ "$status" != 0 ] && grep -q 'killed before AddContentSearch' <<<"$out" && [ "$(admin "late_$way" "select to_regclass('video_transcript') is null")" = t ] \
      || bad "could not interrupt the replay before the search migration (status $status): $(tail -2 <<<"$out")"
    start "$way" "late_$way"
    [ "$status" = 0 ] && [ "$(recorded "late_$way")" = "$n" ] && search_ready "late_$way" "$tmp/pristine.sql" \
      && ok "replay killed before the search migration: the next start finishes" || bad "late interruption not resumed (status $status): $(search_diff "late_$way" "$tmp/pristine.sql")"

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
    grep -q 'db-replay: migration AddContentSearch[0-9]* failed: permission denied to create extension "unaccent"' <<<"$out" || first=0
    start "$way" "denied_$way"
    [ "$first" != 0 ] && [ "$status" != 0 ] && [ "$(admin "denied_$way" "select to_regclass('video_transcript') is null")" = t ] \
      && ok "stopped, twice: this user may not create the unaccent extension" || bad "went on without unaccent (status $first, $status): $(tail -3 <<<"$out")"
    admin "denied_$way" 'CREATE EXTENSION unaccent' >/dev/null
    start "$way" "denied_$way"
    [ "$status" = 0 ] && search_ready "denied_$way" "$tmp/pristine.sql" && ok "...and the next start finishes once it exists" \
      || bad "not resumed after the extension was created (status $status): $(search_diff "denied_$way" "$tmp/pristine.sql")"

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

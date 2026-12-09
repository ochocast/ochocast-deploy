#!/usr/bin/env bash
# db-bootstrap.sh and db-migrate.js against a real PostgreSQL and the real backend image: an empty
# database is built once, by the application's own migrations (db-replay.js), and ends with every
# object they create; a database that already holds something is never rebuilt; a database built
# by the previous bootstrap (entities, migrations recorded without running) is repaired.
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

# Sets $out and $status. in_image <database> <host> <shell command>
# As the chart runs it: read-only root filesystem, the image's unprivileged user, a writable /tmp.
run_as=(--read-only --tmpfs /tmp --user 1000)
extra=() # more docker arguments
in_image() {
  out=$(docker run --rm --network "$net" "${run_as[@]}" ${extra[@]+"${extra[@]}"} \
    -e PG_HOST="$2" -e PG_PORT=5432 -e PG_DATABASE="$1" -e PG_USERNAME=ochocast -e PG_PASSWORD=test \
    -v "$files:/scripts:ro" --entrypoint sh "$image" -c "cd /usr/src/app; $3" 2>&1)
  status=$?
}
bootstrap() { in_image "$1" "${2:-$pg}" 'sh /scripts/db-bootstrap.sh'; }
migrate() { in_image "$1" "$pg" 'node /scripts/db-migrate.js'; }
typeorm() { in_image "$1" "$pg" "node_modules/.bin/typeorm $2 -d dist/config/typeorm.config.js"; }
# The whole schema, indexes included (newer pg_dump versions add a random \restrict key).
schema() { docker exec "$pg" pg_dump -U postgres -s --no-owner --no-acl "$1" | grep -v '^\\\(un\)\{0,1\}restrict '; }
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
n=$(recorded base)
[ "${n:-0}" -gt 0 ] 2>/dev/null && ok "$n migrations recorded as applied" || bad "no migration recorded: $n"
[ "$(admin base "select to_regclass('ochocast_bootstrap') is null")" = t ] && ok "no in-progress marker left" || bad "marker left behind"
complete base && ok "every object the migrations create, transcription_runtime's row, nothing pending for migration:run" \
  || bad "empty database not complete ($(why base))"
# Recorded as TypeORM records them: one row per migration, timestamp from the name.
[ "$(admin base "select count(*) from migrations where name like '%' || timestamp::text")" = "$n" ] \
  && ok "each migration recorded with its name and timestamp" || bad "migrations recorded differently from TypeORM"
new_db pristine base # the replayed database, before anything else changes it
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

# By this version: killed (SIGKILL) just before the migration NAMED runs.
cat >"$tmp/kill.js" <<'JS'
const at = process.env.KILL_BEFORE;
if (at && /db-replay\.js$/.test(process.argv[1] || '')) {
  const { MigrationExecutor } = require('module').createRequire('/usr/src/app/')('typeorm');
  const execute = MigrationExecutor.prototype.executeMigration;
  MigrationExecutor.prototype.executeMigration = function (migration) {
    if (migration.name.startsWith(at)) {
      require('fs').writeSync(2, `killed before ${migration.name}\n`);
      process.kill(process.pid, 'SIGKILL');
    }
    return execute.call(this, migration);
  };
}
JS
killed_bootstrap() { # killed_bootstrap <database> <migration>
  extra=(--init -v "$tmp/kill.js:/kill.js:ro" -e NODE_OPTIONS=--require=/kill.js -e KILL_BEFORE="$2")
  bootstrap "$1"
  extra=()
}
# The first migration; and the one that runs out of timestamp order, right after the migration
# creating its table (a plain "migration:run" would now fail on it).
for at in Migrations0727693178725 AddChatMessageEditsAndReactions; do
  new_db "killed_$at"
  killed_bootstrap "killed_$at" "$at"
  [ "$status" != 0 ] && grep -q "killed before $at" <<<"$out" || bad "could not kill the replay before $at (status $status): $(tail -2 <<<"$out")"
  done_before=$(recorded "killed_$at" | grep -E "^[0-9]+\$" || echo 0)
  migrate "killed_$at"
  [ "$status" = 0 ] && grep -q 'first start was interrupted' <<<"$out" && [ "$(recorded "killed_$at")" = "$n" ] \
    && [ "$(admin "killed_$at" "select to_regclass('ochocast_bootstrap') is null")" = t ] && complete "killed_$at" \
    && ok "killed before $at ($done_before recorded): the next start finishes in the same order" \
    || bad "replay killed before $at not resumed ($(why "killed_$at"))"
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
schema pristine >"$tmp/pristine.sql"
cmp -s "$tmp/fresh.sql" "$tmp/pristine.sql" && ok "same schema as the bootstrap alone" \
  || bad "db-migrate.js changed the replayed schema: $(diff "$tmp/pristine.sql" "$tmp/fresh.sql" | grep '^[<>] [^-]' | head -3)"
migrate fresh
schema fresh >"$tmp/fresh2.sql"
[ "$status" = 0 ] && grep -q 'already initialised' <<<"$out" && grep -q 'db-repair: nothing to repair' <<<"$out" \
  && cmp -s "$tmp/fresh.sql" "$tmp/fresh2.sql" && ok "the next start changes nothing" || bad "second chart start ($(why fresh))"
# Not a failure: how far the entities are from the schema the migrations build (production's).
typeorm fresh schema:log
echo "  info  schema:log on the migrations' schema: $(grep -cE '^(ALTER|CREATE|DROP|COMMENT)' <<<"$out") statement(s) to match the entities"
grep -E '^(ALTER|CREATE|DROP|COMMENT)' <<<"$out" | head -40 | sed 's/^/          /'

echo "[database built by the previous bootstrap: entities, migrations recorded without running them]"
new_db legacy
typeorm legacy schema:sync
[ "$status" = 0 ] && typeorm legacy 'migration:run --fake' && [ "$status" = 0 ] && [ "$(recorded legacy)" = "$n" ] \
  && [ "$(admin legacy "select to_regclass('transcription_runtime') is null")" = t ] \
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

echo "[compose: the db-bootstrap service's command]"
compose_cmd=$(sed -n 's/^    entrypoint: \["sh", "-c", "\(.*\)"\]$/\1/p' <<<"$(sed -n '/^  db-bootstrap:/,/^  [a-z]/p' compose/docker-compose.yml)")
new_db compose_fresh
in_image compose_fresh "$pg" "${compose_cmd//\/db-/\/scripts\/db-}"
[ -n "$compose_cmd" ] && [ "$status" = 0 ] && complete compose_fresh && ok "empty database: complete ($compose_cmd)" \
  || bad "compose command on an empty database ($(why compose_fresh))"
in_image legacy_compose "$pg" "${compose_cmd//\/db-/\/scripts\/db-}"
[ "$status" = 0 ] && complete legacy_compose && ok "previous bootstrap: repaired" || bad "compose command on a previous bootstrap ($(why legacy_compose))"

echo
[ "$fails" -eq 0 ] && echo "all bootstrap tests passed" || { echo "$fails bootstrap test(s) failed"; exit 1; }

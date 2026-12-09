#!/bin/sh
# First start on an EMPTY database: run the application's migrations, as production ran them
# (db-replay.js, next to this script). Their history does not replay in timestamp order (two
# migrations change tables that later ones create): db-replay.js runs those right after the
# migration they depend on, and records each migration as TypeORM does. Once the first start has
# finished, this script does nothing and the backend's own "migration:run" applies new migrations
# as usual.
#
# The replay only starts on a database shown to be empty, or left by an interrupted first start.
# Anything else stops here: an error, or tables without a recorded migration.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd /usr/src/app

# state: prints initialised, empty, interrupted or resume, and fails on anything else.
# begin, finish: a marker table, so that a first start killed halfway can finish on the next one.
# clear: after "interrupted" only, drops the empty tables that an interrupted first start of an
#   older version of this script left (it built them with "schema:sync"), for the migrations to
#   create them.
db() {
  BOOTSTRAP_STEP=$1 node <<'JS'
const { Client } = require('pg');
const marker = 'ochocast_bootstrap';
const step = process.env.BOOTSTRAP_STEP;
// The catalog, not information_schema: that one hides the tables this user has no right on.
const tablesSql = `
  SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = current_schema() AND c.relkind IN ('r', 'p')`;

(async () => {
  const client = new Client({
    host: process.env.PG_HOST,
    port: Number(process.env.PG_PORT || 5432),
    user: process.env.PG_USERNAME,
    password: process.env.PG_PASSWORD,
    database: process.env.PG_DATABASE,
  });
  await client.connect();
  if (step === 'begin') {
    await client.query(`CREATE TABLE IF NOT EXISTS ${marker} (started_at timestamptz DEFAULT now())`);
  } else if (step === 'finish') {
    await client.query(`DROP TABLE IF EXISTS ${marker}`);
  } else if (step === 'clear') {
    // Checked again in the transaction that drops them: a marker, no recorded migration, no rows.
    await client.query('BEGIN');
    const names = (await client.query(tablesSql)).rows.map((row) => row.relname);
    if (!names.includes(marker)) throw new Error('refusing to clear tables: no interrupted first start');
    const others = names.filter((name) => name !== marker);
    for (const name of others) {
      const table = client.escapeIdentifier(name);
      await client.query(`LOCK TABLE ${table} IN ACCESS EXCLUSIVE MODE`);
      if ((await client.query(`SELECT 1 FROM ${table} LIMIT 1`)).rowCount > 0) {
        throw new Error(`refusing to clear an interrupted first start: table "${name}" holds data`);
      }
    }
    for (const name of others) await client.query(`DROP TABLE IF EXISTS ${client.escapeIdentifier(name)} CASCADE`);
    await client.query('COMMIT');
    if (others.length > 0) {
      console.error(`db-bootstrap: removed the ${others.length} empty table(s) of the interrupted first start`);
    }
  } else {
    const tables = (await client.query(tablesSql)).rows.map((row) => row.relname);
    const recorded = tables.includes('migrations')
      ? (await client.query('SELECT count(*)::int AS n FROM migrations')).rows[0].n
      : 0;
    const others = tables.filter((name) => name !== 'migrations' && name !== marker);
    if (recorded > 0 && tables.includes(marker)) {
      // The replay records each migration as it goes: run the others, in the same order. These are
      // the application's own migrations, as any backend start runs them.
      console.log('resume');
    } else if (recorded > 0) {
      console.log('initialised');
    } else if (tables.includes(marker)) {
      // An interrupted first start leaves no table (each migration is a transaction), or, with an
      // older version of this script, empty tables. Rows mean something was restored since; a
      // table this user cannot read is an error, and stops here too.
      for (const name of others) {
        const found = await client.query(`SELECT 1 FROM ${client.escapeIdentifier(name)} LIMIT 1`);
        if (found.rowCount > 0) {
          throw new Error(
            `refusing to finish an interrupted first start: table "${name}" holds data but no ` +
              'migration is recorded. Restore the "migrations" table, or use an empty database ' +
              '(docs/operations.md, "First start and upgrades").',
          );
        }
      }
      console.log('interrupted');
    } else if (others.length === 0) {
      console.log('empty');
    } else {
      throw new Error(
        `refusing to initialise this database: it holds ${others.length} table(s) but no recorded ` +
          'migration, and building the schema over them could destroy data. Restore its ' +
          '"migrations" table, or use an empty database (docs/operations.md, "First start and upgrades").',
      );
    }
  }
  await client.end();
})().catch((err) => {
  console.error(`db-bootstrap: ${err.message}`);
  process.exit(1);
});
JS
}

state=$(db state)
case "$state" in
  initialised)
    echo "db-bootstrap: database already initialised, nothing to do"
    exit 0
    ;;
  empty) echo "db-bootstrap: empty database, running the application's migrations" ;;
  interrupted)
    echo "db-bootstrap: first start was interrupted, running the application's migrations"
    db clear
    ;;
  resume) echo "db-bootstrap: first start was interrupted, running the remaining migrations" ;;
  *)
    echo "db-bootstrap: unexpected database state '$state'" >&2
    exit 1
    ;;
esac

db begin
node "$here/db-replay.js"
db finish
echo "db-bootstrap: done"

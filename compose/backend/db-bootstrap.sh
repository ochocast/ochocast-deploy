#!/bin/sh
# First start on an EMPTY database: create the schema from the entities, then mark every
# migration as applied. The migration history cannot be replayed from zero (some migrations
# alter tables that later ones create), so a fresh install must start from this baseline.
# Once a migration is recorded, this script does nothing and the backend's own
# "migration:run" applies new migrations as usual.
#
# schema:sync can drop columns and --fake skips migrations, so they only run on a database shown
# to be empty, or to hold only the empty tables of an interrupted first start. Anything else stops
# here: an error, or tables without a recorded migration.
set -eu
cd /usr/src/app
cfg=dist/config/typeorm.config.js
typeorm=node_modules/.bin/typeorm

# state: prints initialised, empty or interrupted, and fails on anything else.
# begin, finish: a marker table, so that a first start killed halfway can finish on the next one.
db() {
  BOOTSTRAP_STEP=$1 node <<'JS'
const { Client } = require('pg');
const marker = 'ochocast_bootstrap';
const step = process.env.BOOTSTRAP_STEP;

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
  } else {
    // The catalog, not information_schema: that one hides the tables this user has no right on.
    const { rows } = await client.query(`
      SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema() AND c.relkind IN ('r', 'p')`);
    const tables = rows.map((row) => row.relname);
    const recorded = tables.includes('migrations')
      ? (await client.query('SELECT count(*)::int AS n FROM migrations')).rows[0].n
      : 0;
    const others = tables.filter((name) => name !== 'migrations' && name !== marker);
    if (recorded > 0) {
      if (tables.includes(marker)) await client.query(`DROP TABLE ${marker}`);
      console.log('initialised');
    } else if (tables.includes(marker)) {
      // An interrupted first start leaves empty tables. Rows mean something was restored since;
      // a table this user cannot read is an error, and stops here too.
      for (const name of others) {
        const found = await client.query(`SELECT 1 FROM ${client.escapeIdentifier(name)} LIMIT 1`);
        if (found.rowCount > 0) {
          throw new Error(
            `refusing to finish an interrupted first start: table "${name}" holds data but no ` +
              'migration is recorded, and schema:sync could destroy it. Restore the "migrations" ' +
              'table, or use an empty database (docs/operations.md, "First start and upgrades").',
          );
        }
      }
      console.log('interrupted');
    } else if (others.length === 0) {
      console.log('empty');
    } else {
      throw new Error(
        `refusing to initialise this database: it holds ${others.length} table(s) but no recorded ` +
          'migration, and schema:sync could destroy data. Restore its "migrations" table, or use ' +
          'an empty database (docs/operations.md, "First start and upgrades").',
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
  empty) echo "db-bootstrap: empty database, creating the schema from the entities" ;;
  interrupted) echo "db-bootstrap: first start was interrupted, creating the schema from the entities" ;;
  *)
    echo "db-bootstrap: unexpected database state '$state'" >&2
    exit 1
    ;;
esac

db begin
"$typeorm" schema:sync -d "$cfg"
"$typeorm" migration:run --fake -d "$cfg"
db finish
echo "db-bootstrap: done"

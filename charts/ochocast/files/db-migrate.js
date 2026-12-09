// Runs before every backend pod starts (init container "db-migrate"), under a PostgreSQL
// advisory lock: when several pods start at once, one migrates and the others wait, then find
// nothing left to do. Steps: the empty-database bootstrap (db-bootstrap.sh, which runs
// db-replay.js), the pending migrations, then what an older bootstrap skipped
// (db-search-schema.js, db-repair.js).
// The backend itself then starts without migrating (container command).
const { createRequire } = require('module');
const { execFileSync } = require('child_process');

const app = '/usr/src/app';
const { Client } = createRequire(`${app}/`)('pg');
const LOCK_ID = 7274627; // any constant shared by every pod of the release

const run = (cmd, args) =>
  execFileSync(cmd, args, { cwd: app, stdio: 'inherit', env: process.env });

(async () => {
  const client = new Client({
    host: process.env.PG_HOST,
    port: Number(process.env.PG_PORT || 5432),
    user: process.env.PG_USERNAME,
    password: process.env.PG_PASSWORD,
    database: process.env.PG_DATABASE,
  });
  await client.connect();
  console.log('db-migrate: waiting for the migration lock');
  await client.query('SELECT pg_advisory_lock($1)', [LOCK_ID]);
  try {
    run('sh', ['/scripts/db-bootstrap.sh']);
    run('node_modules/.bin/typeorm', [
      'migration:run',
      '-d',
      'dist/config/typeorm.config.js',
    ]);
    // Objects only migrations create, missing on databases an older bootstrap built from the
    // entities: the content search schema, then the rest.
    run('node', ['/scripts/db-search-schema.js']);
    run('node', ['/scripts/db-repair.js']);
    console.log('db-migrate: database up to date');
  } finally {
    await client.query('SELECT pg_advisory_unlock($1)', [LOCK_ID]);
    await client.end();
  }
})().catch((err) => {
  console.error(`db-migrate: ${err.message}`);
  process.exit(1);
});

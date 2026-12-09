// Creates the content search schema when the migration history says it exists but it does not.
//
// The search tables, their text search configurations and the unaccent extension are not TypeORM
// entities: only the AddContentSearch migration creates them. On an empty database the bootstrap
// builds the schema from the entities and marks every migration as applied (db-bootstrap.sh), so
// that migration never runs and every search (titles included) fails on the missing tables. This
// runs the application's own idempotent function, ensureSearchSchema, in that case only. It does
// nothing on a healthy database, or with an application older than content search.
// usage: node db-search-schema.js   (in the backend image, with the PG_* settings)
const { createRequire } = require('module');
const fs = require('fs');

const app = '/usr/src/app';
const schema = `${app}/dist/search/infra/schema/search-schema.js`;

(async () => {
  if (!fs.existsSync(schema)) {
    console.log('db-search-schema: application without content search, nothing to do');
    return;
  }
  const { Client } = createRequire(`${app}/`)('pg');
  const client = new Client({
    host: process.env.PG_HOST,
    port: Number(process.env.PG_PORT || 5432),
    user: process.env.PG_USERNAME,
    password: process.env.PG_PASSWORD,
    database: process.env.PG_DATABASE,
  });
  await client.connect();
  try {
    const { rows } = await client.query(
      `SELECT to_regclass('video_transcript_segment') IS NOT NULL AS present,
              EXISTS (SELECT 1 FROM information_schema.tables WHERE table_name = 'migrations')
              AND EXISTS (SELECT 1 FROM migrations WHERE name LIKE 'AddContentSearch%') AS recorded`,
    ).catch(() => client.query(
      `SELECT to_regclass('video_transcript_segment') IS NOT NULL AS present, false AS recorded`,
    ));
    const { present, recorded } = rows[0];
    if (present || !recorded) {
      console.log('db-search-schema: nothing to do');
      return;
    }
    console.log('db-search-schema: AddContentSearch is recorded but its tables are missing, creating them');
    const { ensureSearchSchema } = require(schema);
    // All or nothing: a partial schema would look complete to the check above. The connection's end
    // rolls back.
    await client.query('BEGIN');
    await ensureSearchSchema(client);
    await client.query('COMMIT');
    console.log('db-search-schema: done');
  } finally {
    await client.end();
  }
})().catch((err) => {
  console.error(`db-search-schema: ${err.message}`);
  process.exit(1);
});

// Builds an empty database the way production was built: by running the application's own
// migrations (their up()), each in its own transaction, recorded in TypeORM's migrations table by
// TypeORM itself (MigrationExecutor.executeMigration). The backend's "migration:run" then finds
// nothing pending.
//
// The order is TypeORM's (timestamps), except for the migrations listed in RUN_AFTER: their
// timestamp is older than the migration creating what they change, so they run right after it.
// A listed migration that no longer exists, or a migration that fails, stops here with an error:
// there is no fallback to anything else.
//
// Then it creates the tables and columns the entities need and no migration creates (see
// completeFromEntities), as production has them.
//
// Run by db-bootstrap.sh only, on an empty database or one whose first start was interrupted. On
// the latter it runs the migrations not recorded yet, in the same order.
// usage: node db-replay.js   (in the backend image, from /usr/src/app, with the PG_* settings)
const { createRequire } = require('module');

const app = '/usr/src/app';
const appRequire = createRequire(`${app}/`);

// [migration, the migration it must run right after]. Both names as TypeORM records them.
// When the application makes its history replayable in timestamp order, empty this list.
const RUN_AFTER = [
  // Alters chat_messages, which CreateChatMessagesTable creates.
  ['AddChatMessageEditsAndReactions1733676000000', 'CreateChatMessagesTable1760381861504'],
  // Alters video_entity.duration, which AddDurationToVideo adds.
  ['AlterVideoDurationToFloat1738191953000', 'AddDurationToVideo1762900000000'],
];

// migrations: TypeORM's list, in timestamp order. Returns it in the order to run.
function replayOrder(migrations) {
  const byName = new Map(migrations.map((m) => [m.name, m]));
  for (const pair of RUN_AFTER) {
    for (const name of pair) {
      if (!byName.has(name)) {
        throw new Error(
          `migration ${name} (RUN_AFTER in db-replay.js) is not in this application: its ` +
            'migrations changed, update RUN_AFTER to match them',
        );
      }
    }
  }
  const moved = new Set(RUN_AFTER.map(([name]) => name));
  const after = new Map();
  for (const [name, anchor] of RUN_AFTER) after.set(anchor, [...(after.get(anchor) || []), name]);
  const order = [];
  const place = (m) => {
    order.push(m);
    for (const name of after.get(m.name) || []) place(byName.get(name));
  };
  for (const m of migrations) if (!moved.has(m.name)) place(m);
  if (order.length !== migrations.length || new Set(order).size !== order.length) {
    throw new Error('RUN_AFTER in db-replay.js has a cycle or a duplicate');
  }
  return order;
}

// Tables and columns the entities use that no migration creates (the join table of video tags, for
// one: the application queries it on every video page). Production has them; the migrations alone
// do not. Of what "schema:sync" would run, only the additive part is kept: new tables with their
// indexes and constraints, new columns. Everything else it would change (types, defaults, names of
// indexes and constraints the migrations made) is left as the migrations made it, and listed.
async function completeFromEntities(dataSource) {
  const { upQueries } = await dataSource.driver.createSchemaBuilder().log();
  const exists = async (sql, params) => (await dataSource.query(sql, params)).length > 0;
  const created = new Set();
  const kept = [];
  const left = [];
  for (const query of upQueries) {
    const sql = query.query.trim();
    let m;
    let keep = false;
    if ((m = sql.match(/^CREATE TYPE "(?:[^"]+"\.")?([^"]+)"/))) {
      keep = !(await exists('SELECT 1 FROM pg_type WHERE typname = $1', [m[1]]));
    } else if ((m = sql.match(/^CREATE TABLE "([^"]+)"/))) {
      keep = true;
      created.add(m[1]);
    } else if ((m = sql.match(/^ALTER TABLE "([^"]+)" ADD "([^"]+)"/))) {
      // A column sync would drop and add again (a type change) exists already: left as it is.
      keep = !(await exists(
        'SELECT 1 FROM information_schema.columns WHERE table_schema = current_schema() AND table_name = $1 AND column_name = $2',
        [m[1], m[2]],
      ));
    } else if ((m = sql.match(/^(?:CREATE (?:UNIQUE )?INDEX "[^"]+" ON|ALTER TABLE) "([^"]+)"/))) {
      // Indexes and constraints only on the tables created here: on the others, the migrations made
      // them under other names, and the entities' would be duplicates.
      keep = created.has(m[1]) && /^(CREATE|ALTER TABLE "[^"]+" ADD CONSTRAINT )/.test(sql);
    }
    (keep ? kept : left).push(keep ? query : sql);
  }
  if (kept.length > 0) {
    const runner = dataSource.createQueryRunner();
    try {
      await runner.startTransaction();
      for (const query of kept) await runner.query(query.query, query.parameters);
      await runner.commitTransaction();
    } catch (err) {
      if (runner.isTransactionActive) await runner.rollbackTransaction().catch(() => {});
      throw new Error(`creating what the entities need and no migration creates failed: ${err.message}`);
    } finally {
      await runner.release();
    }
    for (const query of kept) console.log(`db-replay: from the entities: ${query.query.trim().split('(')[0].trim()}`);
  }
  if (left.length > 0) {
    console.log(`db-replay: ${left.length} difference(s) with the entities left as the migrations made them:`);
    for (const sql of left) console.log(`db-replay:   ${sql.replace(/\s+/g, ' ').slice(0, 200)}`);
  }
}

(async () => {
  const { MigrationExecutor } = appRequire('typeorm');
  const dataSource = appRequire('./dist/config/typeorm.config.js').default;
  // As TypeORM's own migration CLI: never synchronise, nothing at connection time.
  dataSource.setOptions({ synchronize: false, migrationsRun: false, dropSchema: false, subscribers: [] });
  await dataSource.initialize();
  try {
    const executor = new MigrationExecutor(dataSource);
    const order = replayOrder(executor.getMigrations());
    const done = new Set((await executor.getExecutedMigrations()).map((m) => m.name));
    const pending = order.filter((m) => !done.has(m.name));
    if (pending.length === 0) console.log('db-replay: every migration is recorded, nothing to replay');
    else console.log(`db-replay: running ${pending.length} of ${order.length} migrations`);
    for (const migration of pending) {
      const runner = dataSource.createQueryRunner();
      // A migration may ask to run outside a transaction, as with "migration:run".
      const inTransaction = migration.instance.transaction !== false;
      try {
        if (inTransaction) await runner.startTransaction();
        await new MigrationExecutor(dataSource, runner).executeMigration(migration);
        if (inTransaction) await runner.commitTransaction();
      } catch (err) {
        if (runner.isTransactionActive) await runner.rollbackTransaction().catch(() => {});
        throw new Error(`migration ${migration.name} failed: ${err.message}`);
      } finally {
        await runner.release();
      }
      console.log(`db-replay: ${migration.name}`);
    }
    await completeFromEntities(dataSource);
    console.log('db-replay: done');
  } finally {
    await dataSource.destroy();
  }
})().catch((err) => {
  console.error(`db-replay: ${err.message}`);
  process.exit(1);
});

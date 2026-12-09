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
    if (pending.length === 0) {
      console.log('db-replay: every migration is recorded, nothing to replay');
      return;
    }
    console.log(`db-replay: running ${pending.length} of ${order.length} migrations`);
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
    console.log('db-replay: done');
  } finally {
    await dataSource.destroy();
  }
})().catch((err) => {
  console.error(`db-replay: ${err.message}`);
  process.exit(1);
});

// Creates what the migrations create and the entities do not, on databases first started by an
// older version of this template (chart 0.5.0 or older, Compose before the same change).
//
// Those built an empty database from the entities ("schema:sync") and recorded every migration
// without running it, so whatever only a migration creates is missing: the transcription_runtime
// table and its row (the nightly subtitles fail without them) and some indexes. db-replay.js now
// runs the migrations themselves, so new installs have them. Each item below is created when its
// migration is recorded but the object is missing, in its own transaction; on a database built
// by the migrations this does nothing. The content search tables are db-search-schema.js's.
// usage: node db-repair.js   (in the backend image, with the PG_* settings)
const { createRequire } = require('module');

const { Client } = createRequire('/usr/src/app/')('pg');

// The statements of the migrations, made idempotent. A unique index is "optional": rows that
// break it are reported, never changed, and the start goes on.
const index = (migration, name, statement, optional = false) => ({
  migration,
  what: `index ${name}`,
  present: `SELECT to_regclass('"${name}"') IS NOT NULL AS present`,
  sql: [statement],
  optional,
});
const REPAIRS = [
  {
    migration: 'AddAutomaticTranscription1791540000000',
    what: 'table transcription_runtime',
    present: "SELECT to_regclass('transcription_runtime') IS NOT NULL AS present",
    sql: [
      `CREATE TABLE IF NOT EXISTS transcription_runtime (
        id integer PRIMARY KEY CHECK (id = 1), worker_requested boolean NOT NULL DEFAULT false)`,
    ],
  },
  {
    migration: 'AddAutomaticTranscription1791540000000',
    what: 'row 1 of transcription_runtime',
    present: 'SELECT EXISTS (SELECT 1 FROM transcription_runtime WHERE id = 1) AS present',
    sql: ['INSERT INTO transcription_runtime (id) VALUES (1) ON CONFLICT (id) DO NOTHING'],
  },
  index(
    'AddAutomaticTranscription1791540000000',
    'IDX_video_transcription_pending',
    `CREATE INDEX IF NOT EXISTS "IDX_video_transcription_pending"
      ON video_entity (transcription_status, transcription_retry_at)
      WHERE archived = false AND (subtitle_id IS NULL OR subtitle_id = '')`,
  ),
  index('VideoUploads1788950000000', 'video_upload_expired',
    'CREATE INDEX IF NOT EXISTS video_upload_expired ON video_upload (state, "expiresAt")'),
  index('CreatePublicationRequestTable1789000000005', 'IDX_publication_request_target_status',
    'CREATE INDEX IF NOT EXISTS "IDX_publication_request_target_status" ON "publication_request_entity" ("targetUserId", "status")'),
  index('CreatePublicationRequestTable1789000000005', 'IDX_publication_request_track',
    'CREATE INDEX IF NOT EXISTS "IDX_publication_request_track" ON "publication_request_entity" ("trackId")'),
  index('CreateRecordingSegmentsTable1789000000000', 'IDX_recording_track',
    'CREATE INDEX IF NOT EXISTS "IDX_recording_track" ON "recording_entity" ("trackId")'),
  index('Migrations1752330692336', 'IDX_event_entity_tags_event',
    'CREATE INDEX IF NOT EXISTS "IDX_event_entity_tags_event" ON "event_entity_tags_tag_entity" ("eventEntityId")'),
  index('Migrations1752330692336', 'IDX_event_entity_tags_tag',
    'CREATE INDEX IF NOT EXISTS "IDX_event_entity_tags_tag" ON "event_entity_tags_tag_entity" ("tagEntityId")'),
  index('AddChatMessageEditsAndReactions1733676000000', 'IDX_MESSAGE_REACTIONS_MESSAGE_ID',
    'CREATE INDEX IF NOT EXISTS "IDX_MESSAGE_REACTIONS_MESSAGE_ID" ON "message_reactions" ("messageId")'),
  index('CreateChatMessagesTable1760381861504', 'IDX_CHAT_MESSAGES_TRACK_ID',
    'CREATE INDEX IF NOT EXISTS "IDX_CHAT_MESSAGES_TRACK_ID" ON "chat_messages" ("trackId")'),
  index('CreateChatMessagesTable1760381861504', 'IDX_CHAT_MESSAGES_TIMESTAMP',
    'CREATE INDEX IF NOT EXISTS "IDX_CHAT_MESSAGES_TIMESTAMP" ON "chat_messages" ("timestamp")'),
  index('CreatePollsTable1764081100000', 'IDX_polls_trackId',
    'CREATE INDEX IF NOT EXISTS "IDX_polls_trackId" ON "polls" ("trackId")'),
  index('CreatePollsTable1764081100000', 'IDX_polls_status',
    'CREATE INDEX IF NOT EXISTS "IDX_polls_status" ON "polls" ("status")'),
  index('CreatePollsTable1764081100000', 'IDX_poll_votes_pollId',
    'CREATE INDEX IF NOT EXISTS "IDX_poll_votes_pollId" ON "poll_votes" ("pollId")'),
  index('CreatePollsTable1764081100000', 'IDX_poll_votes_userId',
    'CREATE INDEX IF NOT EXISTS "IDX_poll_votes_userId" ON "poll_votes" ("userId")'),
  index('CreatePollsTable1764081100000', 'UQ_poll_votes_poll_user',
    'CREATE UNIQUE INDEX IF NOT EXISTS "UQ_poll_votes_poll_user" ON "poll_votes" ("pollId", "userId")', true),
];

(async () => {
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
      "SELECT to_regclass('migrations') IS NOT NULL AND to_regclass('ochocast_bootstrap') IS NULL AS ready",
    );
    if (!rows[0].ready) {
      console.log('db-repair: database not initialised, nothing to do');
      return;
    }
    const recorded = new Set((await client.query('SELECT name FROM migrations')).rows.map((r) => r.name));
    let repaired = 0;
    for (const item of REPAIRS) {
      if (!recorded.has(item.migration)) continue;
      if ((await client.query(item.present)).rows[0].present) continue;
      console.log(`db-repair: ${item.migration} is recorded but its ${item.what} is missing, creating it`);
      await client.query('BEGIN');
      try {
        for (const sql of item.sql) await client.query(sql);
        await client.query('COMMIT');
        repaired += 1;
      } catch (err) {
        await client.query('ROLLBACK');
        // 23505: rows already break the unique index. They are the application's data: reported only.
        if (!(item.optional && err.code === '23505')) throw new Error(`${item.what}: ${err.message}`);
        console.error(`db-repair: WARNING ${item.what} not created, existing rows break it: ${err.detail || err.message}`);
      }
    }
    console.log(repaired ? `db-repair: done, ${repaired} item(s) created` : 'db-repair: nothing to repair');
  } finally {
    await client.end();
  }
})().catch((err) => {
  console.error(`db-repair: ${err.message}`);
  process.exit(1);
});

const fs = require("fs");
const path = require("path");
const { pool } = require("./pool");

// schema.sql is written to be safe to re-run, so the server applies it on
// every boot: a deploy can never run new code against an old schema.
//
// During a rolling deploy the old and new pod can boot at the same moment.
// Two concurrent runs of the DDL can collide (e.g. both try to create the
// same index), so a Postgres advisory lock makes them take turns. The lock is
// held by the session, hence one dedicated client for the whole run.
const MIGRATION_LOCK_ID = 727274; // arbitrary, just unique to this app

async function migrate() {
  const sql = fs.readFileSync(path.join(__dirname, "schema.sql"), "utf8");
  const client = await pool.connect();
  try {
    await client.query("SELECT pg_advisory_lock($1)", [MIGRATION_LOCK_ID]);
    await client.query("CREATE EXTENSION IF NOT EXISTS pgcrypto;");
    await client.query(sql);
  } finally {
    await client
      .query("SELECT pg_advisory_unlock($1)", [MIGRATION_LOCK_ID])
      .catch(() => {});
    client.release();
  }
}

if (require.main === module) {
  migrate()
    .then(() => {
      console.log("Migration complete.");
      return pool.end();
    })
    .catch((err) => {
      console.error("Migration failed:", err);
      process.exit(1);
    });
}

module.exports = { migrate };

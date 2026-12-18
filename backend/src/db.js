const fs = require('fs');
const Database = require('better-sqlite3');
const { DB_PATH, DATA_DIR } = require('./config');

fs.mkdirSync(DATA_DIR, { recursive: true });

const db = new Database(DB_PATH);
db.pragma('journal_mode = WAL');

db.exec(`
  CREATE TABLE IF NOT EXISTS movies (
    id TEXT PRIMARY KEY,
    filename TEXT NOT NULL,
    filepath TEXT NOT NULL UNIQUE,
    file_size INTEGER,
    title TEXT NOT NULL,
    year INTEGER,
    overview TEXT,
    tmdb_id INTEGER,
    genres TEXT,
    runtime INTEGER,
    rating REAL,
    poster_path TEXT,
    backdrop_path TEXT,
    metadata_status TEXT NOT NULL DEFAULT 'pending',
    added_at TEXT NOT NULL DEFAULT (datetime('now'))
  )
`);

// Lightweight migration dropping columns from the now-removed
// auto-transcode-on-demand feature — a no-op on a fresh install (where the
// CREATE TABLE above never added them), and tolerant of running again on a
// database that's already been migrated.
for (const column of ['transcode_status', 'transcoded_path', 'transcode_progress']) {
  try {
    db.exec(`ALTER TABLE movies DROP COLUMN ${column}`);
  } catch (err) {
    if (!/no such column/i.test(err.message)) throw err;
  }
}

module.exports = db;

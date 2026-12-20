const path = require('path');
const crypto = require('crypto');
require('dotenv').config();

const ROOT = path.join(__dirname, '..');

const adminPassword = process.env.ADMIN_PASSWORD || '';

// Unlike `parseInt(x) || fallback`, this doesn't discard an explicit "0" —
// needed for LIBRARY_SCAN_INTERVAL_MINUTES below, where 0 means "disabled"
// rather than "unset".
function intEnv(name, fallback) {
  const parsed = parseInt(process.env[name], 10);
  return Number.isNaN(parsed) ? fallback : parsed;
}

// MOVIES_FOLDER is required — there is no bundled default movies folder.
// Absolute, or resolved against ROOT (not the process's CWD) if relative,
// so behavior doesn't depend on where `node index.js` happens to be
// started from. Left `null` if unset; index.js fails startup loudly rather
// than falling back to some implicit location.
module.exports = {
  PORT: parseInt(process.env.PORT, 10) || 4000,
  TMDB_API_KEY: process.env.TMDB_API_KEY || '',
  // Only the hash is kept around (and the only thing ever compared against
  // — the frontend hashes the password client-side too, so the plaintext
  // never goes over the wire).
  ADMIN_PASSWORD_HASH: adminPassword
    ? crypto.createHash('sha256').update(adminPassword, 'utf8').digest('hex')
    : '',
  MOVIES_DIR: process.env.MOVIES_FOLDER
    ? path.resolve(ROOT, process.env.MOVIES_FOLDER)
    : null,
  METADATA_DIR: path.join(ROOT, 'metadata'),
  DATA_DIR: path.join(ROOT, 'data'),
  DB_PATH: path.join(ROOT, 'data', 'pigflix.db'),
  VIDEO_EXTENSIONS: ['.mp4', '.mkv', '.avi', '.mov', '.m4v', '.wmv'],
  // How often the movies folder is re-scanned for additions/removals after
  // the initial startup scan, so newly dropped-in files show up without
  // restarting the backend. 0 disables periodic re-scanning (startup-only,
  // the old behavior). Default: 5 minutes.
  LIBRARY_SCAN_INTERVAL_MINUTES: intEnv('LIBRARY_SCAN_INTERVAL_MINUTES', 5),
  PAIRING_CODE_TTL_MINUTES: parseInt(process.env.PAIRING_CODE_TTL_MINUTES, 10) || 5,
  PAIRING_CODE_LENGTH: parseInt(process.env.PAIRING_CODE_LENGTH, 10) || 6,
  // How long a paired remote's session stays resumable after its connection
  // drops (e.g. the phone's screen turning off suspends its socket) before
  // the pairing is torn down and a fresh pairing code is required. Default:
  // 10 minutes — long enough to survive a phone screen timeout mid-movie.
  SESSION_RESUME_TTL_MINUTES: parseInt(process.env.SESSION_RESUME_TTL_MINUTES, 10) || 180,
  // How often the remote-relay websocket server pings each connection to
  // detect ones that died without a clean close (sleep/wake, a dropped
  // Wi-Fi link, a NAT mapping silently expiring) — plain TCP alone won't
  // reliably surface those. Without this, a dead display connection can
  // block every reconnect attempt (only one display is allowed at a time,
  // see remoteRelay.js) until the OS eventually times out the dead socket
  // on its own, which can take far longer than this.
  WS_HEARTBEAT_INTERVAL_MS: parseInt(process.env.WS_HEARTBEAT_INTERVAL_MS, 10) || 30000,
};

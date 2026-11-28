const fs = require('fs');

function serveFileWithRange(req, res, filePath, contentType) {
  const stat = fs.statSync(filePath);
  const fileSize = stat.size;
  const range = req.headers.range;

  res.setHeader('Accept-Ranges', 'bytes');
  res.setHeader('Content-Type', contentType);

  if (!range) {
    res.setHeader('Content-Length', fileSize);
    res.status(200);
    // A HEAD response must report the same headers a GET would, but never
    // a body — raw .pipe() below doesn't know about HTTP method semantics
    // the way res.send() does, so this has to be handled explicitly.
    // iOS Safari's media loader is known to probe with HEAD/small-range
    // requests more aggressively (and tolerate a malformed response far
    // less) than most browsers before committing to playback.
    if (req.method === 'HEAD') return res.end();
    fs.createReadStream(filePath).pipe(res);
    return;
  }

  const match = /bytes=(\d*)-(\d*)/.exec(range);
  const start = match[1] ? parseInt(match[1], 10) : 0;
  const end = match[2] ? parseInt(match[2], 10) : fileSize - 1;

  if (Number.isNaN(start) || Number.isNaN(end) || start > end || start >= fileSize) {
    res.status(416).setHeader('Content-Range', `bytes */${fileSize}`).end();
    return;
  }

  const clampedEnd = Math.min(end, fileSize - 1);
  const chunkSize = clampedEnd - start + 1;

  res.status(206);
  res.setHeader('Content-Range', `bytes ${start}-${clampedEnd}/${fileSize}`);
  res.setHeader('Content-Length', chunkSize);
  if (req.method === 'HEAD') return res.end();
  fs.createReadStream(filePath, { start, end: clampedEnd }).pipe(res);
}

module.exports = { serveFileWithRange };

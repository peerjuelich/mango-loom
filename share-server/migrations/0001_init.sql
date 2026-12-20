-- Mango Loom share server schema (Cloudflare D1 / SQLite).
--
-- Only metadata lives here; video bytes live in the private R2 bucket under
-- `videos/<id>.mp4`. Nothing in this database is ever listed publicly.

-- One row per installed app that has registered. The app keeps the random
-- bearer token; we keep only its SHA-256 hash.
CREATE TABLE uploaders (
  id          TEXT PRIMARY KEY,
  token_hash  TEXT NOT NULL UNIQUE,
  created_at  INTEGER NOT NULL            -- unix ms
);

CREATE TABLE videos (
  id               TEXT PRIMARY KEY,      -- API id (management only)
  slug             TEXT NOT NULL UNIQUE,  -- unguessable public link id (128-bit)
  uploader_id      TEXT NOT NULL REFERENCES uploaders(id),
  client_ref       TEXT NOT NULL,         -- app's idempotency key: retries reuse it
  title            TEXT NOT NULL,         -- cleared when the video is removed
  size_bytes       INTEGER NOT NULL,
  part_size        INTEGER NOT NULL,
  duration_seconds REAL,
  -- uploading | ready | revoked | expired | abandoned | rejected
  status           TEXT NOT NULL,
  r2_key           TEXT NOT NULL,
  upload_id        TEXT,                  -- R2 multipart upload id while uploading
  created_at       INTEGER NOT NULL,
  updated_at       INTEGER NOT NULL,      -- last upload activity (abandon detection)
  ready_at         INTEGER,
  expires_at       INTEGER NOT NULL,
  deleted_at       INTEGER,               -- when the bytes were deleted from R2
  UNIQUE (uploader_id, client_ref)
);
CREATE INDEX videos_by_uploader ON videos (uploader_id, status, created_at);
CREATE INDEX videos_by_expiry   ON videos (status, expires_at);

-- Parts received so far for an in-progress upload (deleted on completion).
CREATE TABLE parts (
  video_id     TEXT NOT NULL REFERENCES videos(id),
  part_number  INTEGER NOT NULL,
  etag         TEXT NOT NULL,
  size_bytes   INTEGER NOT NULL,
  PRIMARY KEY (video_id, part_number)
);

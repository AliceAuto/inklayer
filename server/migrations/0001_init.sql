-- InkLayer index schema v1
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS docs (
  doc_id            TEXT PRIMARY KEY,
  baseline_hash     TEXT NOT NULL,
  current_hash      TEXT NOT NULL,
  path              TEXT NOT NULL UNIQUE,
  byte_size         INTEGER NOT NULL,
  page_count        INTEGER NOT NULL,
  page_box_sig      TEXT NOT NULL DEFAULT '',
  epoch             INTEGER NOT NULL DEFAULT 0,
  ink_rev           INTEGER NOT NULL DEFAULT 0,
  next_obj_no       INTEGER NOT NULL DEFAULT 0,
  status            TEXT NOT NULL DEFAULT 'live',
  quarantined_reason TEXT,
  last_seen_at      INTEGER NOT NULL,
  created_at        INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS doc_aliases (
  doc_id  TEXT NOT NULL,
  path    TEXT NOT NULL,
  seen_at INTEGER NOT NULL,
  PRIMARY KEY (doc_id, path)
);

CREATE TABLE IF NOT EXISTS pages (
  doc_id   TEXT NOT NULL,
  page_no  INTEGER NOT NULL,
  x0       REAL NOT NULL,
  y0       REAL NOT NULL,
  x1       REAL NOT NULL,
  y1       REAL NOT NULL,
  rotation INTEGER NOT NULL,
  PRIMARY KEY (doc_id, page_no)
);

CREATE TABLE IF NOT EXISTS baked_strokes (
  stroke_id  TEXT PRIMARY KEY,
  doc_id     TEXT NOT NULL,
  page_no    INTEGER NOT NULL,
  object_no  INTEGER NOT NULL,
  nm         TEXT NOT NULL,
  baked_rev  INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_baked_doc ON baked_strokes(doc_id, page_no);

CREATE TABLE IF NOT EXISTS crdt_snapshots (
  doc_id     TEXT PRIMARY KEY,
  state      BLOB NOT NULL,
  updated_at INTEGER NOT NULL
);

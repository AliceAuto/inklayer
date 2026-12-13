-- Crash-recovery journal for incremental appends.
-- A row exists only while a bake is in flight. On startup, any surviving row
-- means the process died mid-append; the PDF is truncated back to pre_size and
-- the stroke set is re-reconciled from CRDT.

CREATE TABLE IF NOT EXISTS bake_txn (
  doc_id        TEXT PRIMARY KEY,
  pre_size      INTEGER NOT NULL,
  expected_size INTEGER NOT NULL,
  pre_tail_hash TEXT NOT NULL,
  expected_hash TEXT NOT NULL DEFAULT '',
  started_at    INTEGER NOT NULL,
  epoch         INTEGER NOT NULL
);

-- Vault/user scope for multi-vault bindings.
--
-- A single server can serve several Obsidian vaults (plugin instances). The
-- user row is the server-side principal; each vault is a stable plugin identity
-- registered by the plugin. `vault_docs` is the authoritative path -> doc_id
-- binding so two vaults never race for the same relative path.

CREATE TABLE IF NOT EXISTS users (
  user_id      TEXT PRIMARY KEY,
  display_name TEXT NOT NULL,
  created_at   INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS vaults (
  vault_id     TEXT PRIMARY KEY,
  owner_id     TEXT NOT NULL,
  name         TEXT NOT NULL,
  root         TEXT,
  created_at   INTEGER NOT NULL,
  last_seen_at INTEGER NOT NULL,
  FOREIGN KEY(owner_id) REFERENCES users(user_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_vaults_owner ON vaults(owner_id);

CREATE TABLE IF NOT EXISTS vault_docs (
  vault_id   TEXT NOT NULL,
  doc_id     TEXT NOT NULL,
  path       TEXT NOT NULL,
  local_hash TEXT,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY(vault_id, path),
  FOREIGN KEY(vault_id) REFERENCES vaults(vault_id) ON DELETE CASCADE,
  FOREIGN KEY(doc_id) REFERENCES docs(doc_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_vault_docs_doc ON vault_docs(doc_id);

ALTER TABLE docs ADD COLUMN owner_id TEXT NOT NULL DEFAULT 'local';
CREATE INDEX IF NOT EXISTS idx_docs_owner ON docs(owner_id);

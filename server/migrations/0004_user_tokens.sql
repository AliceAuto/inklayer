-- Multi-user principals. Each row is one account with its own token hash;
-- vaults and documents are scoped by users.user_id. The bootstrap admin row is
-- seeded from INKLAYER_TOKEN on every start.

ALTER TABLE users ADD COLUMN token_hash TEXT;
ALTER TABLE users ADD COLUMN role TEXT NOT NULL DEFAULT 'user';

CREATE UNIQUE INDEX IF NOT EXISTS idx_users_token_hash
  ON users(token_hash) WHERE token_hash IS NOT NULL;

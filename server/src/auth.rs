//! Authenticated request principal.
//!
//! Tokens are bearer secrets from the `users` table. Every request resolves to
//! exactly one user; vault and document queries are scoped by that user id.

use serde::Serialize;

#[derive(Clone, Debug, Serialize)]
pub struct AuthUser {
    pub user_id: String,
    pub role: String,
}

impl AuthUser {
    pub fn is_admin(&self) -> bool {
        self.role == "admin"
    }
}

/// Hash a bearer token for at-rest storage and lookup. Tokens are generated
/// secrets with enough entropy that a fast hash is appropriate here.
pub fn hash_token(token: &str) -> String {
    blake3::hash(token.as_bytes()).to_hex().to_string()
}

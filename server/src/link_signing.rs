//! Short-lived signed links for remote edit requests.
//!
//! The signature is derived from the self-hosted bearer token, so no extra
//! secret needs to be configured. A link can only enqueue a control request;
//! it never grants PDF access and never contains the bearer token.

use blake3::Hasher;

const CONTEXT: &str = "vessel-pdf control link v1";

fn key(token: &str) -> [u8; 32] {
    blake3::derive_key(CONTEXT, token.as_bytes())
}

pub fn sign(
    token: &str,
    doc_id: &str,
    page: u32,
    target: &str,
    intent: &str,
    expires_at: u64,
) -> String {
    let mut hasher = Hasher::new_keyed(&key(token));
    hasher.update(CONTEXT.as_bytes());
    hasher.update(b"\0");
    hasher.update(doc_id.as_bytes());
    hasher.update(b"\0");
    hasher.update(page.to_string().as_bytes());
    hasher.update(b"\0");
    hasher.update(target.as_bytes());
    hasher.update(b"\0");
    hasher.update(intent.as_bytes());
    hasher.update(b"\0");
    hasher.update(expires_at.to_string().as_bytes());
    hasher.finalize().to_hex().to_string()
}

pub fn verify(
    token: &str,
    doc_id: &str,
    page: u32,
    target: &str,
    intent: &str,
    expires_at: u64,
    signature: &str,
) -> bool {
    let expected = sign(token, doc_id, page, target, intent, expires_at);
    let left = expected.as_bytes();
    let right = signature.as_bytes();
    if left.len() != right.len() {
        return false;
    }
    let mut diff = 0u8;
    for (a, b) in left.iter().zip(right.iter()) {
        diff |= a ^ b;
    }
    diff == 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_and_binds_every_field() {
        let token = "test-token";
        let signature = sign(token, &"a".repeat(64), 3, "android", "edit", 12345);
        assert!(verify(
            token,
            &"a".repeat(64),
            3,
            "android",
            "edit",
            12345,
            &signature
        ));
        assert!(!verify(
            token,
            &"a".repeat(64),
            4,
            "android",
            "edit",
            12345,
            &signature
        ));
        assert!(!verify(
            token,
            &"a".repeat(64),
            3,
            "pc",
            "edit",
            12345,
            &signature
        ));
        assert!(!verify(
            "other-token",
            &"a".repeat(64),
            3,
            "android",
            "edit",
            12345,
            &signature
        ));
    }
}

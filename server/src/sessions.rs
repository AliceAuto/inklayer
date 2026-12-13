//! Ephemeral edit sessions.
//!
//! A session is a presence/lease handle for one client editing one document.
//! It is deliberately not a document lock: CRDT updates from multiple sessions
//! merge normally. The session exists so a client can explicitly end editing
//! and wait for `flush + snapshot`, and so the cache knows the document is in
//! use even while a WebSocket is briefly disconnected.

use dashmap::DashMap;
use std::sync::Arc;
use std::time::{Duration, Instant};
use uuid::Uuid;

pub const SESSION_TTL: Duration = Duration::from_secs(45);

#[derive(Clone, Debug)]
pub struct SessionRecord {
    pub session_id: String,
    pub doc_id: String,
    pub client_id: String,
    pub created_ms: u64,
    pub last_seen: Instant,
}

#[derive(Clone)]
pub struct SessionHub {
    inner: Arc<DashMap<String, SessionRecord>>,
}

impl Default for SessionHub {
    fn default() -> Self {
        Self::new()
    }
}

impl SessionHub {
    pub fn new() -> Self {
        Self {
            inner: Arc::new(DashMap::new()),
        }
    }

    pub fn create(&self, doc_id: &str, client_id: &str) -> SessionRecord {
        let now = Instant::now();
        let record = SessionRecord {
            session_id: Uuid::now_v7().to_string(),
            doc_id: doc_id.to_string(),
            client_id: client_id.to_string(),
            created_ms: crate::pdf::appearance::now_ms().max(0) as u64,
            last_seen: now,
        };
        self.inner.insert(record.session_id.clone(), record.clone());
        record
    }

    pub fn get(&self, session_id: &str) -> Option<SessionRecord> {
        self.inner.get(session_id).map(|entry| entry.clone())
    }

    pub fn touch(&self, session_id: &str) -> Option<SessionRecord> {
        let mut entry = self.inner.get_mut(session_id)?;
        if entry.last_seen.elapsed() > SESSION_TTL {
            return None;
        }
        entry.last_seen = Instant::now();
        Some(entry.clone())
    }

    pub fn remove(&self, session_id: &str) -> Option<SessionRecord> {
        self.inner.remove(session_id).map(|(_, record)| record)
    }

    pub fn expired(&self, ttl: Duration) -> Vec<SessionRecord> {
        self.inner
            .iter()
            .filter(|entry| entry.last_seen.elapsed() > ttl)
            .map(|entry| entry.clone())
            .collect()
    }

    pub fn for_doc(&self, doc_id: &str, ttl: Duration) -> Vec<SessionRecord> {
        self.inner
            .iter()
            .filter(|entry| entry.doc_id == doc_id && entry.last_seen.elapsed() <= ttl)
            .map(|entry| entry.clone())
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sessions_are_tracked_and_removed() {
        let hub = SessionHub::new();
        let session = hub.create("doc", "client");
        assert_eq!(hub.for_doc("doc", SESSION_TTL).len(), 1);
        assert!(hub.touch(&session.session_id).is_some());
        assert!(hub.remove(&session.session_id).is_some());
        assert!(hub.get(&session.session_id).is_none());
    }

    #[test]
    fn expired_sessions_are_reported() {
        let hub = SessionHub::new();
        let mut session = hub.create("doc", "client");
        session.last_seen = Instant::now() - Duration::from_secs(60);
        hub.inner.insert(session.session_id.clone(), session);
        assert_eq!(hub.expired(SESSION_TTL).len(), 1);
    }
}

//! WatcherGuard: stops `notify` from reacting to our own incremental writes,
//! and distinguishes a harmless external append from a destructive overwrite.
//!
//! Signature = file size + BLAKE3 of the last 4 KiB. Every write by the baker
//! pushes an expected signature before the OS event can be processed
//! (the watcher debounces 150 ms, the push happens immediately after fsync).

use dashmap::DashMap;
use notify::{Event, RecursiveMode, Watcher};
use std::collections::VecDeque;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;

pub const TAIL_WINDOW: u64 = 4096;
pub const DUPLICATE_WINDOW_MS: i64 = 10_000;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ObservedSignature {
    pub size: u64,
    pub tail_len: u32,
    pub tail_hash: [u8; 32],
}

impl ObservedSignature {
    pub fn from_path(path: &Path) -> io::Result<Self> {
        use std::io::{Read, Seek, SeekFrom};
        let mut file = std::fs::File::open(path)?;
        let size = file.metadata()?.len();
        let tail_len = size.min(TAIL_WINDOW);
        let mut tail = vec![0u8; tail_len as usize];
        if tail_len > 0 {
            file.seek(SeekFrom::Start(size - tail_len))?;
            file.read_exact(&mut tail)?;
        }
        Ok(Self {
            size,
            tail_len: tail_len as u32,
            tail_hash: *blake3::hash(&tail).as_bytes(),
        })
    }

    pub fn tail_hash_hex(&self) -> String {
        blake3::Hash::from_bytes(self.tail_hash)
            .to_hex()
            .to_string()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExpectedWriteSignature {
    pub observed: ObservedSignature,
    pub written_at_ms: i64,
    pub epoch: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WriteClass {
    /// Matches the signature of our own just-finished append.
    SelfWrite,
    /// A duplicate/coalesced OS event for a write already consumed.
    DuplicateSelfWrite,
    /// Another program changed the file.
    External(ObservedSignature),
    /// The file disappeared (moved, deleted, or unmounted).
    Missing,
}

#[derive(Default)]
pub struct WatcherGuard {
    expected: DashMap<PathBuf, VecDeque<ExpectedWriteSignature>>,
    last_written: DashMap<PathBuf, (ObservedSignature, i64)>,
}

impl WatcherGuard {
    pub fn new() -> Self {
        Self::default()
    }

    /// Record the signature of a completed write. Call immediately after
    /// `fsync`; the watcher's own debounce hides the (small) race.
    pub fn record_write(&self, path: &Path, epoch: u32) -> io::Result<ObservedSignature> {
        let observed = ObservedSignature::from_path(path)?;
        let now = crate::pdf::appearance::now_ms();
        self.expected
            .entry(path.to_path_buf())
            .or_default()
            .push_back(ExpectedWriteSignature {
                observed: observed.clone(),
                written_at_ms: now,
                epoch,
            });
        self.last_written
            .insert(path.to_path_buf(), (observed.clone(), now));
        Ok(observed)
    }

    pub fn classify(&self, path: &Path) -> WriteClass {
        let observed = match ObservedSignature::from_path(path) {
            Ok(observed) => observed,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return WriteClass::Missing,
            Err(_) => return WriteClass::Missing,
        };

        if let Some(mut queue) = self.expected.get_mut(path) {
            if let Some(front) = queue.front() {
                if front.observed == observed {
                    queue.pop_front();
                    return WriteClass::SelfWrite;
                }
            }
        }

        if let Some(entry) = self.last_written.get(path) {
            let (last, at) = (&entry.0, entry.1);
            if *last == observed && crate::pdf::appearance::now_ms() - at < DUPLICATE_WINDOW_MS {
                return WriteClass::DuplicateSelfWrite;
            }
        }

        WriteClass::External(observed)
    }

    pub fn last_written(&self, path: &Path) -> Option<ObservedSignature> {
        self.last_written.get(path).map(|entry| entry.0.clone())
    }

    pub fn clear(&self, path: &Path) {
        self.expected.remove(path);
        self.last_written.remove(path);
    }
}

/// Start a recursive watcher that forwards candidate paths to an async loop.
/// Errors on individual events are logged, never fatal.
pub fn start_notify(
    roots: &[PathBuf],
    tx: tokio::sync::mpsc::UnboundedSender<PathBuf>,
) -> anyhow::Result<notify::RecommendedWatcher> {
    let mut watcher =
        notify::recommended_watcher(move |result: notify::Result<Event>| match result {
            Ok(event) => {
                for path in event.paths {
                    let _ = tx.send(path);
                }
            }
            Err(error) => tracing::warn!(%error, "filesystem watcher error"),
        })?;
    for root in roots {
        watcher.watch(root, RecursiveMode::Recursive)?;
    }
    Ok(watcher)
}

pub fn shared() -> Arc<WatcherGuard> {
    Arc::new(WatcherGuard::new())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn classifies_self_write_then_external() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.pdf");
        std::fs::write(&path, b"hello world").unwrap();
        let guard = WatcherGuard::new();
        guard.record_write(&path, 0).unwrap();
        assert!(matches!(guard.classify(&path), WriteClass::SelfWrite));

        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap();
        file.write_all(b" external").unwrap();
        assert!(matches!(guard.classify(&path), WriteClass::External(_)));
    }

    #[test]
    fn missing_file_is_missing() {
        let guard = WatcherGuard::new();
        let dir = tempfile::tempdir().unwrap();
        assert!(matches!(
            guard.classify(&dir.path().join("nope.pdf")),
            WriteClass::Missing
        ));
    }
}

mod common;

use inklayer_server::watcher_guard::{WatcherGuard, WriteClass};
use std::io::Write;

#[test]
fn self_write_is_suppressed_external_is_flagged() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("paper.pdf");
    common::write_fixture(&path);

    let guard = WatcherGuard::new();
    guard.record_write(&path, 0).unwrap();
    assert!(matches!(guard.classify(&path), WriteClass::SelfWrite));

    let mut file = std::fs::OpenOptions::new()
        .append(true)
        .open(&path)
        .unwrap();
    file.write_all(b"\n% external edit\n").unwrap();
    drop(file);
    assert!(matches!(guard.classify(&path), WriteClass::External(_)));
}

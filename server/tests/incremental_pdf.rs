mod common;

use inklayer_server::pdf::appearance::NM_PREFIX;
use inklayer_server::pdf::incremental::{append, scan_ink_annotations};
use lopdf::Document;

#[test]
fn incremental_append_preserves_prefix_and_erases_by_nm() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("paper.pdf");
    common::write_fixture(&path);
    let original = std::fs::read(&path).unwrap();

    let first = common::stroke("0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b01");
    let first_id = first.id.clone();
    let second = common::stroke("0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b02");
    let outcome = append(&path, &[first, second], &[], &[], &common::options()).unwrap();
    assert_eq!(outcome.added.len(), 2);
    assert_eq!(outcome.skipped, 0);

    let bytes = std::fs::read(&path).unwrap();
    assert!(
        bytes.starts_with(&original),
        "prefix must be byte-identical"
    );
    assert!(bytes.len() > original.len());

    let doc = Document::load(&path).unwrap();
    let scanned = scan_ink_annotations(&doc);
    assert_eq!(scanned.len(), 2);
    assert!(scanned
        .iter()
        .all(|annotation| annotation.nm.starts_with(NM_PREFIX)));

    let outcome = append(
        &path,
        &[],
        &[],
        std::slice::from_ref(&first_id),
        &common::options(),
    )
    .unwrap();
    assert_eq!(outcome.removed, vec![first_id]);

    let doc = Document::load(&path).unwrap();
    let scanned = scan_ink_annotations(&doc);
    assert_eq!(scanned.len(), 1);
    assert_eq!(
        scanned[0].stroke_id.as_deref(),
        Some("0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b02")
    );
}

#[test]
fn reinstating_an_existing_stroke_is_idempotent() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("paper.pdf");
    common::write_fixture(&path);
    let stroke = common::stroke("0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b03");

    let first = append(
        &path,
        std::slice::from_ref(&stroke),
        &[],
        &[],
        &common::options(),
    )
    .unwrap();
    assert_eq!(first.added.len(), 1);
    let second = append(
        &path,
        std::slice::from_ref(&stroke),
        &[],
        &[],
        &common::options(),
    )
    .unwrap();
    assert_eq!(second.added.len(), 0);
    assert_eq!(second.skipped, 1);

    let doc = Document::load(&path).unwrap();
    assert_eq!(scan_ink_annotations(&doc).len(), 1);
}

mod common;

use inklayer_server::pdf::compactor;
use inklayer_server::pdf::incremental::{append, scan_ink_annotations};
use lopdf::Document;

#[test]
fn compaction_rebuilds_annotations_and_keeps_identity() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("paper.pdf");
    common::write_fixture(&path);

    let strokes = vec![
        common::stroke("0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b21"),
        common::stroke("0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b22"),
    ];
    append(&path, &strokes, &[], &[], &common::options()).unwrap();
    let doc_id = "cc".repeat(32);

    let outcome = compactor::compact(&path, &doc_id, 7, &strokes, &[]).unwrap();
    assert_eq!(outcome.annotations, 2);

    let doc = Document::load(&path).unwrap();
    assert_eq!(scan_ink_annotations(&doc).len(), 2);

    let info_ref = doc.trailer.get(b"Info").unwrap().as_reference().unwrap();
    let info = doc.get_object(info_ref).unwrap().as_dict().unwrap();
    assert_eq!(
        info.get(b"InkLayerDocId").unwrap().as_str().unwrap(),
        doc_id.as_bytes()
    );
    assert_eq!(info.get(b"InkLayerRev").unwrap().as_i64().unwrap(), 7);
}

mod common;

use inklayer_server::pdf::incremental::{append, scan_ink_annotations};
use lopdf::Document;

/// Simulates Acrobat "Save As" over the file: a full rewrite that drops every
/// annotation. The next reconcile bake must restore all live strokes.
#[test]
fn rebakes_after_external_overwrite_dropped_annots() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("paper.pdf");
    common::write_fixture(&path);

    let strokes = vec![
        common::stroke("0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b11"),
        common::stroke("0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b12"),
    ];
    append(&path, &strokes, &[], &[], &common::options()).unwrap();
    assert_eq!(
        scan_ink_annotations(&Document::load(&path).unwrap()).len(),
        2
    );

    // External full save: strip /Annots and rewrite everything.
    {
        let mut doc = Document::load(&path).unwrap();
        let page_id = doc.get_pages()[&1];
        let dict = doc.get_object_mut(page_id).unwrap().as_dict_mut().unwrap();
        dict.set("Annots", lopdf::Object::Array(Vec::new()));
        // A real "Save As" flattens the incremental chain; lopdf keeps /Prev
        // otherwise, which would point at a stale xref offset.
        doc.trailer.remove(b"Prev");
        doc.trailer.remove(b"XRefStm");
        doc.trailer.remove(b"Type");
        doc.save(&path).unwrap();
    }
    assert_eq!(
        scan_ink_annotations(&Document::load(&path).unwrap()).len(),
        0
    );

    // Reconcile sees Desired - Present = all strokes and re-adds them.
    let outcome = append(&path, &strokes, &[], &[], &common::options()).unwrap();
    assert_eq!(outcome.added.len(), 2);

    let scanned = scan_ink_annotations(&Document::load(&path).unwrap());
    assert_eq!(scanned.len(), 2);
}

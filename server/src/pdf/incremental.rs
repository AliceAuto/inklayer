//! Incremental PDF writer.
//!
//! Only appends to the original file: new annotation objects, optional rewritten
//! page/info objects, a fresh cross-reference section and a trailer with
//! `/Prev`. The original bytes are never rewritten, satisfying Invariant 3.

use super::appearance::{
    appearance_object, build_annotation, StrokeRecord, INFO_DOC_ID_KEY, INFO_REV_KEY,
    INFO_SCHEMA_KEY, NM_PREFIX,
};
use super::geometry::{extract_pages, PageBox};
use super::serializer::write_indirect;
use super::text::{build_text_annotation, TextRecord};
use fs2::FileExt as _;
use lopdf::{Dictionary, Document, Object, ObjectId};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::OpenOptions;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;

#[derive(Debug, thiserror::Error)]
pub enum IncrementalError {
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("pdf parse error: {0}")]
    Pdf(#[from] lopdf::Error),
    #[error("geometry error: {0}")]
    Geometry(#[from] super::geometry::GeometryError),
    #[error("encrypted PDFs are read-only")]
    Encrypted,
    #[error("page {0} not found")]
    PageNotFound(u32),
    #[error("invalid xref offset in document")]
    InvalidXref,
    #[error("build error: {0}")]
    Build(String),
}

pub struct AppendOptions<'a> {
    pub doc_id_hex: &'a str,
    pub ink_rev: u64,
    pub now_ms: i64,
}

#[derive(Debug, Clone)]
pub struct AppendOutcome {
    pub added: Vec<String>,
    pub removed: Vec<String>,
    pub skipped: usize,
    pub new_size: u64,
    pub new_objects: u32,
    pub new_xref_offset: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ExistingAnnotation {
    pub page: u32,
    pub object_id: ObjectId,
    pub nm: String,
    pub stroke_id: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum XrefKind {
    Classic,
    Stream,
}

/// Append annotations for `adds`, and remove annotations whose `/NM` matches
/// `removes` (bare stroke ids, without the `inklayer_v1_` prefix).
pub fn append(
    path: &Path,
    adds: &[StrokeRecord],
    texts: &[TextRecord],
    removes: &[String],
    options: &AppendOptions<'_>,
) -> Result<AppendOutcome, IncrementalError> {
    // Take the advisory lock before reading so the file cannot change between
    // our parse and our append (single-writer invariant).
    let mut locked = OpenOptions::new().read(true).write(true).open(path)?;
    locked.try_lock_exclusive()?;
    let mut original = Vec::new();
    locked.read_to_end(&mut original)?;
    let doc = Document::load_mem(&original)?;
    if doc.trailer.has(b"Encrypt") {
        return Err(IncrementalError::Encrypted);
    }

    let pages = extract_pages(&doc)?;
    let page_map: BTreeMap<u32, PageBox> = pages.into_iter().map(|p| (p.index, p)).collect();
    if doc.trailer.get(b"Root").is_err() {
        return Err(IncrementalError::Build("missing /Root".into()));
    }

    let remove_set: BTreeSet<&str> = removes.iter().map(String::as_str).collect();
    let mut changed_pages: BTreeSet<u32> = BTreeSet::new();
    let mut page_refs: BTreeMap<u32, Vec<Object>> = BTreeMap::new();
    let mut removed_ids: Vec<String> = Vec::new();
    let mut present_ids: BTreeSet<String> = BTreeSet::new();

    // Collect each page's annotation references once; filter removals only for
    // annotations carrying our `/NM` prefix.
    for (page_index, page) in &page_map {
        let refs = page_annotation_refs(&doc, page.object_id);
        let mut kept = Vec::with_capacity(refs.len());
        let mut touched = false;
        for reference in refs {
            let nm = annotation_nm(&doc, &reference);
            if let Some(nm) = nm {
                if let Some(stroke_id) = nm.strip_prefix(NM_PREFIX) {
                    present_ids.insert(stroke_id.to_string());
                    if remove_set.contains(stroke_id) {
                        removed_ids.push(stroke_id.to_string());
                        touched = true;
                        continue;
                    }
                }
            }
            kept.push(reference);
        }
        if touched {
            changed_pages.insert(*page_index);
        }
        page_refs.insert(*page_index, kept);
    }

    let mut next_obj = doc
        .max_id
        .max(doc.objects.keys().map(|(id, _)| *id).max().unwrap_or(0))
        + 1;

    // Build new annotation objects; collect page -> refs to append.
    let mut new_objects: Vec<(ObjectId, Object)> = Vec::new();
    let mut added_ids = Vec::new();
    let mut skipped = 0usize;
    for stroke in adds {
        if present_ids.contains(&stroke.id) {
            skipped += 1;
            continue;
        }
        let Some(page_box) = page_map.get(&stroke.page) else {
            return Err(IncrementalError::PageNotFound(stroke.page));
        };
        let annot_id = (next_obj, 0);
        next_obj += 1;
        let appearance_id = (next_obj, 0);
        next_obj += 1;

        let page_ref = Object::Reference(page_box.object_id);
        let Some(built) = build_annotation(stroke, page_box, page_ref, options.now_ms) else {
            continue;
        };
        let mut annot = built.annot;
        annot.set("AP", {
            let mut ap = Dictionary::new();
            ap.set("N", Object::Reference(appearance_id));
            Object::Dictionary(ap)
        });
        new_objects.push((annot_id, Object::Dictionary(annot)));
        new_objects.push((appearance_id, appearance_object(built.appearance)));
        page_refs
            .entry(stroke.page)
            .or_default()
            .push(Object::Reference(annot_id));
        changed_pages.insert(stroke.page);
        added_ids.push(stroke.id.clone());
    }

    // Text annotations share the same identity namespace (`/NM`), tombstone
    // set and reconciliation ledger as ink annotations.
    for text in texts {
        if present_ids.contains(&text.id) {
            skipped += 1;
            continue;
        }
        let Some(page_box) = page_map.get(&text.page) else {
            return Err(IncrementalError::PageNotFound(text.page));
        };
        let annot_id = (next_obj, 0);
        next_obj += 1;
        let appearance_id = (next_obj, 0);
        next_obj += 1;
        let page_ref = Object::Reference(page_box.object_id);
        let Some(built) = build_text_annotation(text, page_box, page_ref, options.now_ms) else {
            continue;
        };
        let mut annot = built.annot;
        annot.set("AP", {
            let mut ap = Dictionary::new();
            ap.set("N", Object::Reference(appearance_id));
            Object::Dictionary(ap)
        });
        new_objects.push((annot_id, Object::Dictionary(annot)));
        new_objects.push((appearance_id, appearance_object(built.appearance)));
        page_refs
            .entry(text.page)
            .or_default()
            .push(Object::Reference(annot_id));
        changed_pages.insert(text.page);
        added_ids.push(text.id.clone());
    }

    // Rewrite every changed page object (same object number and generation).
    for page_index in &changed_pages {
        let Some(page_box) = page_map.get(page_index) else {
            continue;
        };
        let mut dict = doc
            .get_object(page_box.object_id)?
            .as_dict()
            .map_err(|_| IncrementalError::Build(format!("page {page_index} is not a dictionary")))?
            .clone();
        let annots = page_refs.get(page_index).cloned().unwrap_or_default();
        dict.set(
            "Annots",
            Object::Array(annots.into_iter().collect::<Vec<Object>>()),
        );
        new_objects.push((page_box.object_id, Object::Dictionary(dict)));
    }

    // Rewrite /Info with the identity/revision markers.
    let (info_id, mut info_dict) = match doc.trailer.get(b"Info") {
        Ok(Object::Reference(id)) => match doc.get_object(*id) {
            Ok(Object::Dictionary(dict)) => (Some(*id), dict.clone()),
            _ => (None, Dictionary::new()),
        },
        Ok(Object::Dictionary(dict)) => (None, dict.clone()),
        _ => (None, Dictionary::new()),
    };
    info_dict.set(
        INFO_DOC_ID_KEY,
        Object::String(
            options.doc_id_hex.as_bytes().to_vec(),
            lopdf::StringFormat::Literal,
        ),
    );
    info_dict.set(INFO_REV_KEY, Object::Integer(options.ink_rev as i64));
    info_dict.set(INFO_SCHEMA_KEY, Object::Integer(1));
    if !info_dict.has(b"Producer") {
        info_dict.set(
            "Producer",
            Object::String(b"Vessel PDF".to_vec(), lopdf::StringFormat::Literal),
        );
    }
    let info_ref = match info_id {
        Some(id) => {
            new_objects.push((id, Object::Dictionary(info_dict)));
            Object::Reference(id)
        }
        None => {
            let id = (next_obj, 0);
            next_obj += 1;
            new_objects.push((id, Object::Dictionary(info_dict)));
            Object::Reference(id)
        }
    };

    let last_obj_no = next_obj.saturating_sub(1);
    let xref_kind = detect_xref_kind(&original, &doc);

    // ---- serialize appended bytes -----------------------------------------
    let needs_newline = !original.ends_with(b"\n");
    let base = original.len() as u64;
    let mut appended: Vec<u8> = Vec::with_capacity(64 * 1024);
    if needs_newline {
        appended.push(b'\n');
    }

    let mut written: BTreeMap<u32, (u16, u64)> = BTreeMap::new();
    for (object_id, object) in &new_objects {
        let offset = base + appended.len() as u64;
        write_indirect(&mut appended, *object_id, object);
        written.insert(object_id.0, (object_id.1, offset));
    }

    let old_startxref = find_startxref(&original).ok_or(IncrementalError::InvalidXref)?;
    let root = doc
        .trailer
        .get(b"Root")
        .cloned()
        .map_err(|_| IncrementalError::Build("missing /Root".into()))?;
    let id_array = doc.trailer.get(b"ID").ok().cloned();

    let xref_offset = match xref_kind {
        XrefKind::Classic => {
            let offset = base + appended.len() as u64;
            write_classic_xref(
                &mut appended,
                &written,
                last_obj_no,
                old_startxref,
                &root,
                &info_ref,
                id_array.as_ref(),
            );
            offset
        }
        XrefKind::Stream => {
            let xref_id = (next_obj, 0);
            let offset = base + appended.len() as u64;
            written.insert(xref_id.0, (0, offset));
            write_xref_stream(
                &mut appended,
                xref_id,
                &written,
                last_obj_no.max(xref_id.0),
                old_startxref,
                &root,
                &info_ref,
                id_array.as_ref(),
            )?;
            offset
        }
    };

    appended.extend_from_slice(format!("startxref\n{xref_offset}\n%%EOF\n").as_bytes());

    // ---- append + fsync (still holding the advisory lock) -----------------
    locked.seek(SeekFrom::End(0))?;
    locked.write_all(&appended)?;
    locked.sync_all()?;
    let _ = fs2::FileExt::unlock(&locked);
    drop(locked);

    Ok(AppendOutcome {
        added: added_ids,
        removed: removed_ids,
        skipped,
        new_size: original.len() as u64 + appended.len() as u64,
        new_objects: new_objects.len() as u32,
        new_xref_offset: xref_offset,
    })
}

/// Scan the whole document for our annotations (used to rebuild the ledger and
/// to detect external overwrites that dropped `/Annots`).
pub fn scan_ink_annotations(doc: &Document) -> Vec<ExistingAnnotation> {
    let mut out = Vec::new();
    for (page_index, page_id) in doc.get_pages() {
        for reference in page_annotation_refs(doc, page_id) {
            let Some(nm) = annotation_nm(doc, &reference) else {
                continue;
            };
            let stroke_id = nm.strip_prefix(NM_PREFIX).map(|s| s.to_string());
            if stroke_id.is_none() {
                continue;
            }
            if let Object::Reference(object_id) = reference {
                out.push(ExistingAnnotation {
                    page: page_index,
                    object_id,
                    nm,
                    stroke_id,
                });
            }
        }
    }
    out
}

/// Remove every Vessel PDF annotation from a document object (used by compaction).
pub fn strip_ink_annotations(doc: &mut Document) -> Result<usize, lopdf::Error> {
    let pages: Vec<ObjectId> = doc.get_pages().into_values().collect();
    let mut removed = 0usize;
    for page_id in pages {
        let refs = page_annotation_refs(doc, page_id);
        let mut kept = Vec::with_capacity(refs.len());
        for reference in refs {
            if annotation_nm(doc, &reference)
                .map(|nm| nm.starts_with(NM_PREFIX))
                .unwrap_or(false)
            {
                removed += 1;
            } else {
                kept.push(reference);
            }
        }
        let Some(dict) = doc.get_object_mut(page_id)?.as_dict_mut().ok() else {
            continue;
        };
        dict.set("Annots", Object::Array(kept));
    }
    Ok(removed)
}

pub fn page_annotation_refs(doc: &Document, page_id: ObjectId) -> Vec<Object> {
    let Ok(dict) = doc.get_object(page_id).and_then(|object| object.as_dict()) else {
        return Vec::new();
    };
    match dict.get(b"Annots") {
        Ok(Object::Reference(id)) => doc
            .get_object(*id)
            .and_then(|object| object.as_array())
            .cloned()
            .unwrap_or_default(),
        Ok(Object::Array(items)) => items.clone(),
        _ => Vec::new(),
    }
}

fn annotation_nm(doc: &Document, object: &Object) -> Option<String> {
    let Object::Reference(id) = object else {
        return None;
    };
    let dict = doc.get_object(*id).ok()?.as_dict().ok()?;
    let bytes = dict.get(b"NM").ok()?.as_str().ok()?;
    Some(String::from_utf8_lossy(bytes).into_owned())
}

fn detect_xref_kind(bytes: &[u8], doc: &Document) -> XrefKind {
    if let Some(offset) = find_startxref(bytes) {
        if let Some(tail) = bytes.get(offset as usize..) {
            if tail.starts_with(b"xref") {
                return XrefKind::Classic;
            }
            return XrefKind::Stream;
        }
    }
    if doc.trailer.get(b"XRefStm").is_ok()
        || doc
            .trailer
            .get(b"Type")
            .and_then(Object::as_name)
            .map(|name| name == b"XRef")
            .unwrap_or(false)
    {
        XrefKind::Stream
    } else {
        XrefKind::Classic
    }
}

fn find_startxref(bytes: &[u8]) -> Option<u64> {
    const NEEDLE: &[u8] = b"startxref";
    let position = bytes
        .windows(NEEDLE.len())
        .rposition(|window| window == NEEDLE)?;
    let mut cursor = position + NEEDLE.len();
    while matches!(bytes.get(cursor), Some(b' ' | b'\r' | b'\n' | b'\t')) {
        cursor += 1;
    }
    let mut value: u64 = 0;
    let mut digits = 0;
    while let Some(byte) = bytes.get(cursor) {
        if !byte.is_ascii_digit() {
            break;
        }
        value = value.checked_mul(10)?.checked_add((byte - b'0') as u64)?;
        cursor += 1;
        digits += 1;
    }
    (digits > 0).then_some(value)
}

fn write_classic_xref(
    out: &mut Vec<u8>,
    written: &BTreeMap<u32, (u16, u64)>,
    last_obj_no: u32,
    previous: u64,
    root: &Object,
    info: &Object,
    id: Option<&Object>,
) {
    out.extend_from_slice(b"xref\n");
    out.extend_from_slice(b"0 1\n0000000000 65535 f \n");

    let entries: Vec<(u32, u16, u64)> = written
        .iter()
        .map(|(id, (generation, offset))| (*id, *generation, *offset))
        .collect();
    let mut index = 0;
    while index < entries.len() {
        let start = entries[index].0;
        let mut end = index + 1;
        while end < entries.len() && entries[end].0 == entries[end - 1].0 + 1 {
            end += 1;
        }
        let count = end - index;
        out.extend_from_slice(format!("{start} {count}\n").as_bytes());
        for entry in &entries[index..end] {
            out.extend_from_slice(format!("{:010} {:05} n \n", entry.2, entry.1).as_bytes());
        }
        index = end;
    }

    let mut trailer = Dictionary::new();
    trailer.set("Size", Object::Integer(i64::from(last_obj_no) + 1));
    trailer.set("Root", root.clone());
    trailer.set("Info", info.clone());
    trailer.set("Prev", Object::Integer(previous as i64));
    if let Some(id) = id {
        trailer.set("ID", id.clone());
    }
    out.extend_from_slice(b"trailer\n");
    let mut dict_bytes = Vec::new();
    super::serializer::write_dictionary(&mut dict_bytes, &trailer);
    out.extend_from_slice(&dict_bytes);
    out.push(b'\n');
}

#[allow(clippy::too_many_arguments)]
fn write_xref_stream(
    out: &mut Vec<u8>,
    xref_id: ObjectId,
    written: &BTreeMap<u32, (u16, u64)>,
    last_obj_no: u32,
    previous: u64,
    root: &Object,
    info: &Object,
    id: Option<&Object>,
) -> Result<(), IncrementalError> {
    let entries: Vec<(u32, u16, u64)> = written
        .iter()
        .map(|(id, (generation, offset))| (*id, *generation, *offset))
        .collect();
    let mut index_entries: Vec<Object> = Vec::new();
    let mut data: Vec<u8> = Vec::with_capacity(entries.len() * 11);
    let mut cursor = 0;
    while cursor < entries.len() {
        let start = entries[cursor].0;
        let mut end = cursor + 1;
        while end < entries.len() && entries[end].0 == entries[end - 1].0 + 1 {
            end += 1;
        }
        index_entries.push(Object::Integer(i64::from(start)));
        index_entries.push(Object::Integer((end - cursor) as i64));
        for entry in &entries[cursor..end] {
            data.push(1); // type 1: in-use, uncompressed
            data.extend_from_slice(&entry.2.to_be_bytes());
            data.extend_from_slice(&entry.1.to_be_bytes());
        }
        cursor = end;
    }

    let compressed = {
        use flate2::write::ZlibEncoder;
        use flate2::Compression;
        let mut encoder = ZlibEncoder::new(Vec::new(), Compression::fast());
        encoder.write_all(&data)?;
        encoder.finish()?
    };

    let mut dict = Dictionary::new();
    dict.set("Type", Object::Name(b"XRef".to_vec()));
    dict.set(
        "W",
        Object::Array(vec![
            Object::Integer(1),
            Object::Integer(8),
            Object::Integer(2),
        ]),
    );
    dict.set("Index", Object::Array(index_entries));
    dict.set("Size", Object::Integer(i64::from(last_obj_no) + 1));
    dict.set("Filter", Object::Name(b"FlateDecode".to_vec()));
    dict.set("Prev", Object::Integer(previous as i64));
    dict.set("Root", root.clone());
    dict.set("Info", info.clone());
    if let Some(id) = id {
        dict.set("ID", id.clone());
    }
    let stream = Object::Stream(lopdf::Stream::new(dict, compressed));
    write_indirect(out, xref_id, &stream);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pdf::ink_geom::InkPoint;

    fn fixture(path: &Path) {
        use lopdf::{dictionary, Stream};
        let mut doc = Document::with_version("1.7");
        let pages_id = doc.new_object_id();
        let page_id = doc.new_object_id();
        let content_id = doc.add_object(Stream::new(
            dictionary! {},
            b"BT /F1 24 Tf 72 720 Td (InkLayer fixture) Tj ET".to_vec(),
        ));
        let font_id = doc.add_object(dictionary! {
            "Type" => "Font",
            "Subtype" => "Type1",
            "BaseFont" => "Helvetica",
        });
        doc.objects.insert(
            page_id,
            Object::Dictionary(dictionary! {
                "Type" => "Page",
                "Parent" => pages_id,
                "MediaBox" => vec![0.into(), 0.into(), 612.into(), 792.into()],
                "Contents" => content_id,
                "Resources" => dictionary! {
                    "Font" => dictionary! { "F1" => font_id },
                },
            }),
        );
        doc.objects.insert(
            pages_id,
            Object::Dictionary(dictionary! {
                "Type" => "Pages",
                "Kids" => vec![page_id.into()],
                "Count" => 1,
            }),
        );
        let catalog_id = doc.add_object(dictionary! {
            "Type" => "Catalog",
            "Pages" => pages_id,
        });
        doc.trailer.set("Root", catalog_id);
        doc.save(path).expect("save fixture");
    }

    fn stroke(id: &str) -> StrokeRecord {
        StrokeRecord {
            id: id.to_string(),
            page: 1,
            tool: crate::pdf::appearance::Tool::Pen,
            color_rgba: 0x112233FF,
            width_pt: 2.0,
            points: vec![
                InkPoint::new(100.0, 100.0, 0.4, 0),
                InkPoint::new(140.0, 130.0, 0.9, 16),
                InkPoint::new(180.0, 100.0, 0.6, 32),
            ],
            bbox: [100.0, 100.0, 180.0, 130.0],
            created_ms: 1_796_947_200_000,
            author: "test".to_string(),
        }
    }

    #[test]
    fn appends_and_erases_by_nm() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("doc.pdf");
        fixture(&path);
        let original = std::fs::read(&path).unwrap();

        let adds = vec![
            stroke("0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b71"),
            stroke("0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b72"),
        ];
        let options = AppendOptions {
            doc_id_hex: &"ab".repeat(32),
            ink_rev: 1,
            now_ms: 1_796_947_200_000,
        };
        let outcome = append(&path, &adds, &[], &[], &options).expect("append");
        assert_eq!(outcome.added.len(), 2);

        let after = std::fs::read(&path).unwrap();
        assert!(
            after.starts_with(&original),
            "original bytes must be untouched"
        );

        let doc = Document::load(&path).unwrap();
        let scanned = scan_ink_annotations(&doc);
        assert_eq!(scanned.len(), 2);
        assert!(scanned.iter().all(|a| a.nm.starts_with(NM_PREFIX)));

        let remove = vec!["0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b71".to_string()];
        let outcome2 = append(&path, &[], &[], &remove, &options).expect("erase");
        assert_eq!(outcome2.removed.len(), 1);

        let doc = Document::load(&path).unwrap();
        let scanned = scan_ink_annotations(&doc);
        assert_eq!(scanned.len(), 1);
        assert_eq!(
            scanned[0].stroke_id.as_deref(),
            Some("0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b72")
        );

        let page_dict = doc
            .get_object(doc.get_pages()[&1])
            .unwrap()
            .as_dict()
            .unwrap();
        let annots = page_dict.get(b"Annots").unwrap().as_array().unwrap();
        assert_eq!(annots.len(), 1);
    }

    #[test]
    fn second_append_keeps_previous_annotations() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("doc.pdf");
        fixture(&path);
        let options = AppendOptions {
            doc_id_hex: &"cd".repeat(32),
            ink_rev: 1,
            now_ms: 1_796_947_200_000,
        };
        append(
            &path,
            &[stroke("aaaaaaaa-0000-7000-8000-000000000001")],
            &[],
            &[],
            &options,
        )
        .unwrap();
        append(
            &path,
            &[stroke("aaaaaaaa-0000-7000-8000-000000000002")],
            &[],
            &[],
            &options,
        )
        .unwrap();
        let doc = Document::load(&path).unwrap();
        assert_eq!(scan_ink_annotations(&doc).len(), 2);
    }
}

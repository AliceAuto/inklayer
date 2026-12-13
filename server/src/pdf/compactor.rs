//! Compaction: full rewrite while idle, used to reclaim the space consumed by
//! orphaned annotation objects and repeated incremental sections.
//!
//! Compaction is the *only* path allowed to rewrite the whole file. It runs
//! only when the document has been quiet for at least 60 s and no client is
//! writing; identity markers are preserved and the epoch is bumped afterwards.

use super::appearance::{
    appearance_object, build_annotation, StrokeRecord, INFO_DOC_ID_KEY, INFO_REV_KEY,
    INFO_SCHEMA_KEY, NM_PREFIX,
};
use super::geometry::extract_pages;
use super::text::{build_text_annotation, TextRecord};
use lopdf::{Dictionary, Document, Object};
use std::path::Path;

#[derive(Debug, thiserror::Error)]
pub enum CompactError {
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("pdf error: {0}")]
    Pdf(#[from] lopdf::Error),
    #[error("geometry error: {0}")]
    Geometry(#[from] super::geometry::GeometryError),
    #[error("page {0} missing while compacting")]
    PageMissing(u32),
}

#[derive(Debug, Clone)]
pub struct CompactOutcome {
    pub new_size: u64,
    pub annotations: usize,
}

pub fn compact(
    path: &Path,
    doc_id_hex: &str,
    ink_rev: u64,
    live_strokes: &[StrokeRecord],
    live_texts: &[TextRecord],
) -> Result<CompactOutcome, CompactError> {
    let bytes = std::fs::read(path)?;
    let mut doc = Document::load_mem(&bytes)?;
    let pages = extract_pages(&doc)?;
    let page_map: std::collections::BTreeMap<u32, _> = pages
        .iter()
        .map(|page| (page.index, page.clone()))
        .collect();

    // Remove our annotations; foreign annotations are preserved.
    for page in &pages {
        let object = doc.get_object(page.object_id)?;
        let Some(dict) = object.as_dict().ok() else {
            continue;
        };
        let refs = match dict.get(b"Annots") {
            Ok(Object::Reference(id)) => doc
                .get_object(*id)
                .and_then(|object| object.as_array())
                .cloned()
                .unwrap_or_default(),
            Ok(Object::Array(items)) => items.clone(),
            _ => Vec::new(),
        };
        let mut kept = Vec::with_capacity(refs.len());
        for reference in refs {
            let is_ours = match &reference {
                Object::Reference(id) => doc
                    .get_object(*id)
                    .ok()
                    .and_then(|object| object.as_dict().ok())
                    .and_then(|dict| dict.get(b"NM").ok())
                    .and_then(|nm| nm.as_str().ok())
                    .map(|nm| nm.starts_with(NM_PREFIX.as_bytes()))
                    .unwrap_or(false),
                _ => false,
            };
            if !is_ours {
                kept.push(reference);
            }
        }
        let Some(dict) = doc.get_object_mut(page.object_id)?.as_dict_mut().ok() else {
            continue;
        };
        dict.set("Annots", Object::Array(kept));
    }

    // Rebuild one annotation per live stroke.
    let mut counts: std::collections::BTreeMap<u32, Vec<Object>> =
        std::collections::BTreeMap::new();
    for stroke in live_strokes {
        let Some(page) = page_map.get(&stroke.page) else {
            return Err(CompactError::PageMissing(stroke.page));
        };
        let page_ref = Object::Reference(page.object_id);
        let Some(built) = build_annotation(stroke, page, page_ref, super::appearance::now_ms())
        else {
            continue;
        };
        let appearance_id = doc.add_object(appearance_object(built.appearance));
        let mut annot = built.annot;
        let mut ap = Dictionary::new();
        ap.set("N", Object::Reference(appearance_id));
        annot.set("AP", Object::Dictionary(ap));
        let annot_id = doc.add_object(Object::Dictionary(annot));
        counts
            .entry(stroke.page)
            .or_default()
            .push(Object::Reference(annot_id));
    }
    for text in live_texts {
        let Some(page) = page_map.get(&text.page) else {
            return Err(CompactError::PageMissing(text.page));
        };
        let page_ref = Object::Reference(page.object_id);
        let Some(built) = build_text_annotation(text, page, page_ref, super::appearance::now_ms())
        else {
            continue;
        };
        let appearance_id = doc.add_object(appearance_object(built.appearance));
        let mut annot = built.annot;
        let mut ap = Dictionary::new();
        ap.set("N", Object::Reference(appearance_id));
        annot.set("AP", Object::Dictionary(ap));
        let annot_id = doc.add_object(Object::Dictionary(annot));
        counts
            .entry(text.page)
            .or_default()
            .push(Object::Reference(annot_id));
    }
    for (page_no, refs) in counts {
        let Some(page) = page_map.get(&page_no) else {
            continue;
        };
        let Some(dict) = doc.get_object_mut(page.object_id)?.as_dict_mut().ok() else {
            continue;
        };
        let existing = match dict.get(b"Annots") {
            Ok(Object::Array(items)) => items.clone(),
            _ => Vec::new(),
        };
        let mut all = existing;
        all.extend(refs);
        dict.set("Annots", Object::Array(all));
    }

    // Preserve identity markers.
    let info_ref = match doc.trailer.get(b"Info") {
        Ok(Object::Reference(id)) => Some(*id),
        _ => None,
    };
    let mut info = match info_ref {
        Some(id) => match doc.get_object(id) {
            Ok(Object::Dictionary(dict)) => dict.clone(),
            _ => Dictionary::new(),
        },
        None => Dictionary::new(),
    };
    info.set(
        INFO_DOC_ID_KEY,
        Object::String(doc_id_hex.as_bytes().to_vec(), lopdf::StringFormat::Literal),
    );
    info.set(INFO_REV_KEY, Object::Integer(ink_rev as i64));
    info.set(INFO_SCHEMA_KEY, Object::Integer(1));
    if !info.has(b"Producer") {
        info.set(
            "Producer",
            Object::String(b"Vessel PDF".to_vec(), lopdf::StringFormat::Literal),
        );
    }
    let info_id = match info_ref {
        Some(id) => {
            doc.objects.insert(id, Object::Dictionary(info));
            id
        }
        None => doc.add_object(Object::Dictionary(info)),
    };
    doc.trailer.set("Info", info_id);

    // The parsed trailer may still carry an incremental xref-stream trailer
    // (/Prev, /Type /XRef, /W, /Index, /Filter, /Length). A full rewrite must
    // not keep a /Prev pointing into the old byte stream.
    for key in [
        b"Prev".as_slice(),
        b"XRefStm".as_slice(),
        b"Type".as_slice(),
        b"W".as_slice(),
        b"Index".as_slice(),
        b"Filter".as_slice(),
        b"DecodeParms".as_slice(),
        b"Length".as_slice(),
    ] {
        doc.trailer.remove(key);
    }

    let temp_path = path.with_extension("inklayer-compact.tmp");
    doc.save(&temp_path)?;
    let new_size = std::fs::metadata(&temp_path)?.len();
    std::fs::rename(&temp_path, path)?;

    Ok(CompactOutcome {
        new_size,
        annotations: live_strokes.len() + live_texts.len(),
    })
}

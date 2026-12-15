//! Single read path for "host PDF bytes + page geometry".
//!
//! Manifest refresh, tile fallback and sync-hub open/reload all need the same
//! two facts about a file. Keeping the `read` → `load_mem` → `extract_pages`
//! order here means the error taxonomy (io / parse / geometry) is identical at
//! every call site and image streams are never retained longer than one parse.

use super::geometry::{extract_pages, GeometryError, PageBox};
use lopdf::Document;
use std::path::Path;

/// Bytes of a host PDF together with its parsed page boxes.
#[derive(Debug, Clone)]
pub struct LoadedPdf {
    pub bytes: Vec<u8>,
    pub pages: Vec<PageBox>,
}

#[derive(Debug, thiserror::Error)]
pub enum PdfSourceError {
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("pdf parse error: {0}")]
    Parse(#[from] lopdf::Error),
    #[error("page geometry error: {0}")]
    Geometry(#[from] GeometryError),
}

/// Read a PDF from disk and extract its page boxes in one blocking-friendly
/// call. Callers that run on a Tokio worker should wrap this in
/// `spawn_blocking`.
pub fn read(path: &Path) -> Result<LoadedPdf, PdfSourceError> {
    let bytes = std::fs::read(path)?;
    let pages = pages_from_bytes(&bytes)?;
    Ok(LoadedPdf { bytes, pages })
}

/// Parse page geometry from bytes that are already in memory.
pub fn pages_from_bytes(bytes: &[u8]) -> Result<Vec<PageBox>, PdfSourceError> {
    let doc = Document::load_mem(bytes)?;
    Ok(extract_pages(&doc)?)
}

//! Bake orchestration: reconcile CRDT state against the PDF, then append.
//!
//! The diff is computed inside `incremental::append` (it scans `/NM` and skips
//! strokes already present), so every bake is a full reconciliation of the
//! document's live stroke set. That is O(annotations) per bake and makes the
//! pipeline self-healing after external overwrites.

use crate::doc_index;
use crate::pdf::appearance::{now_ms, StrokeRecord};
use crate::pdf::geometry::{extract_pages, page_box_sig};
use crate::pdf::incremental::{self, AppendOptions, AppendOutcome};
use crate::pdf::text::TextRecord;
use crate::store::baked;
use crate::watcher_guard::{ObservedSignature, WatcherGuard};
use lopdf::Document;
use sqlx::SqlitePool;
use std::path::PathBuf;

#[derive(Debug, Clone)]
pub struct BakeInput {
    pub doc_id: String,
    pub path: PathBuf,
    pub epoch: u32,
    pub ink_rev: u64,
    pub strokes: Vec<StrokeRecord>,
    pub texts: Vec<TextRecord>,
    pub tombstones: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct BakeOutcome {
    pub append: AppendOutcome,
    pub page_count: u32,
    pub page_box_sig: String,
    pub byte_size: u64,
}

#[derive(Debug, thiserror::Error)]
pub enum BakeError {
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("pdf error: {0}")]
    Pdf(#[from] lopdf::Error),
    #[error("incremental error: {0}")]
    Incremental(#[from] incremental::IncrementalError),
    #[error("geometry error: {0}")]
    Geometry(#[from] crate::pdf::geometry::GeometryError),
    #[error("database error: {0}")]
    Db(#[from] sqlx::Error),
    #[error("blocking task failed: {0}")]
    Join(String),
}

/// Run one incremental bake. The caller must serialize bakes per document
/// (SyncHub's per-doc mutex) and own the epoch.
pub async fn bake(
    pool: &SqlitePool,
    guard: &WatcherGuard,
    input: BakeInput,
) -> Result<BakeOutcome, BakeError> {
    let pre_size = std::fs::metadata(&input.path)?.len();
    let pre_tail = ObservedSignature::from_path(&input.path)
        .map(|signature| signature.tail_hash_hex())
        .unwrap_or_default();

    sqlx::query(
        "INSERT INTO bake_txn(doc_id, pre_size, expected_size, pre_tail_hash, started_at, epoch)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT(doc_id) DO UPDATE SET
           pre_size = excluded.pre_size,
           expected_size = excluded.expected_size,
           pre_tail_hash = excluded.pre_tail_hash,
           started_at = excluded.started_at,
           epoch = excluded.epoch",
    )
    .bind(&input.doc_id)
    .bind(pre_size as i64)
    .bind(0i64)
    .bind(&pre_tail)
    .bind(now_ms())
    .bind(input.epoch as i64)
    .execute(pool)
    .await?;

    let path = input.path.clone();
    let doc_id_hex = input.doc_id.clone();
    let ink_rev = input.ink_rev;
    let strokes = input.strokes;
    let texts = input.texts;
    let tombstones = input.tombstones;

    let append_result = tokio::task::spawn_blocking(move || {
        incremental::append(
            &path,
            &strokes,
            &texts,
            &tombstones,
            &AppendOptions {
                doc_id_hex: &doc_id_hex,
                ink_rev,
                now_ms: now_ms(),
            },
        )
    })
    .await
    .map_err(|error| BakeError::Join(error.to_string()))?;

    let append = match append_result {
        Ok(outcome) => {
            // Arm WatcherGuard immediately after fsync (before DB work) so the
            // OS event for our own append is classified as a self-write.
            let _ = guard.record_write(&input.path, input.epoch);
            outcome
        }
        Err(error) => {
            // Best-effort rollback to the pre-append size if the writer failed
            // after touching the file.
            if let Ok(metadata) = std::fs::metadata(&input.path) {
                if metadata.len() > pre_size {
                    let file = std::fs::OpenOptions::new().write(true).open(&input.path)?;
                    let _ = file.set_len(pre_size);
                    let _ = file.sync_all();
                }
            }
            let _ = sqlx::query("DELETE FROM bake_txn WHERE doc_id = ?1")
                .bind(&input.doc_id)
                .execute(pool)
                .await;
            return Err(BakeError::Incremental(error));
        }
    };

    // Re-read the appended document once: page geometry for the manifest and
    // the annotation set for the ledger.
    let bytes = std::fs::read(&input.path)?;
    let doc = Document::load_mem(&bytes)?;
    let pages = extract_pages(&doc)?;
    let sig = page_box_sig(&pages);
    let annotations = incremental::scan_ink_annotations(&doc);

    doc_index::record_bake(pool, &input.doc_id, input.ink_rev, append.new_size, &sig).await?;
    baked::replace_from_scan(pool, &input.doc_id, &annotations, input.ink_rev).await?;
    let _ = doc_index::replace_pages(pool, &input.doc_id, &pages).await;

    sqlx::query("DELETE FROM bake_txn WHERE doc_id = ?1")
        .bind(&input.doc_id)
        .execute(pool)
        .await?;

    Ok(BakeOutcome {
        append,
        page_count: pages.len() as u32,
        page_box_sig: sig,
        byte_size: bytes.len() as u64,
    })
}

/// Full rewrite; only call while idle with no connected writers.
#[allow(clippy::too_many_arguments)]
pub async fn compact(
    pool: &SqlitePool,
    guard: &WatcherGuard,
    doc_id: &str,
    path: &std::path::Path,
    epoch: u32,
    ink_rev: u64,
    strokes: Vec<StrokeRecord>,
    texts: Vec<TextRecord>,
) -> Result<u64, BakeError> {
    let path = path.to_path_buf();
    let doc_id = doc_id.to_string();
    let closure_path = path.clone();
    let closure_doc_id = doc_id.clone();
    let size = tokio::task::spawn_blocking(move || {
        crate::pdf::compactor::compact(&closure_path, &closure_doc_id, ink_rev, &strokes, &texts)
    })
    .await
    .map_err(|error| BakeError::Join(error.to_string()))?
    .map_err(|error| BakeError::Io(std::io::Error::other(error.to_string())))?;

    let _ = guard.record_write(&path, epoch);
    let _ = doc_index::record_bake(pool, &doc_id, ink_rev, size.new_size, "").await;
    Ok(size.new_size)
}

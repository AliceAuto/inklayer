//! Document index: content-anchored identity + SQLite metadata.
//!
//! Identity resolution order (Invariant 4, ADR-0001):
//!   1. `/Info /InkLayerDocId` embedded in the PDF (survives every bake),
//!   2. the on-disk index keyed by canonical path,
//!   3. baseline content hash of the pristine file,
//!   4. new document.

use crate::pdf::appearance::{now_ms, INFO_DOC_ID_KEY};
use crate::pdf::geometry::{extract_pages, page_box_sig};
use anyhow::Context;
use lopdf::{Document, Object};
use serde::Serialize;
use sqlx::SqlitePool;
use std::path::{Path, PathBuf};

pub const DEFAULT_HEAD_BYTES: usize = 65_536;
pub const DEFAULT_TAIL_BYTES: usize = 65_536;

#[derive(Debug, Clone, Serialize, sqlx::FromRow)]
pub struct DocRow {
    pub doc_id: String,
    pub baseline_hash: String,
    pub current_hash: String,
    pub path: String,
    pub byte_size: i64,
    pub page_count: i64,
    pub page_box_sig: String,
    pub epoch: i64,
    pub ink_rev: i64,
    pub next_obj_no: i64,
    pub status: String,
    pub quarantined_reason: Option<String>,
    pub last_seen_at: i64,
    pub created_at: i64,
}

#[derive(Debug, Clone)]
pub struct InspectedFile {
    pub doc_id: String,
    pub content_hash: String,
    pub path: PathBuf,
    pub byte_size: u64,
    pub page_count: u32,
    pub page_box_sig: String,
    /// Page geometry parsed during inspection; persisted with the index so the
    /// first manifest request does not need to reparse the PDF.
    pub pages: Vec<crate::pdf::geometry::PageBox>,
}

#[derive(Debug, Default, Serialize)]
pub struct ScanReport {
    pub added: usize,
    pub updated: usize,
    pub skipped: usize,
    pub errors: Vec<String>,
}

#[derive(Debug, thiserror::Error)]
pub enum IdentityError {
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("pdf parse error: {0}")]
    Pdf(#[from] lopdf::Error),
    #[error("geometry error: {0}")]
    Geometry(#[from] crate::pdf::geometry::GeometryError),
    #[error("file exceeds max_pdf_bytes ({0})")]
    TooLarge(u64),
}

/// BLAKE3 of `head64K ‖ tail64K ‖ size_le`. For files smaller than 128 KiB the
/// two windows overlap by design (deterministic, cheap, and stable).
pub fn content_hash(bytes: &[u8]) -> String {
    let head_len = bytes.len().min(DEFAULT_HEAD_BYTES);
    let tail_len = bytes.len().min(DEFAULT_TAIL_BYTES);
    let mut hasher = blake3::Hasher::new();
    hasher.update(&bytes[..head_len]);
    hasher.update(&bytes[bytes.len() - tail_len..]);
    hasher.update(&(bytes.len() as u64).to_le_bytes());
    hasher.finalize().to_hex().to_string()
}

pub fn embedded_doc_id(doc: &Document) -> Option<String> {
    let info = doc.trailer.get(b"Info").ok()?;
    let dict = match info {
        Object::Reference(id) => doc.get_object(*id).ok()?.as_dict().ok()?,
        Object::Dictionary(dict) => dict,
        _ => return None,
    };
    let bytes = dict.get(INFO_DOC_ID_KEY.as_bytes()).ok()?.as_str().ok()?;
    let text = String::from_utf8_lossy(bytes).trim().to_string();
    if text.len() == 64 && text.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        Some(text.to_ascii_lowercase())
    } else {
        None
    }
}

pub fn inspect_file(path: &Path, max_bytes: u64) -> Result<InspectedFile, IdentityError> {
    let metadata = std::fs::metadata(path)?;
    if metadata.len() > max_bytes {
        return Err(IdentityError::TooLarge(metadata.len()));
    }
    let bytes = std::fs::read(path)?;
    let doc = Document::load_mem(&bytes)?;
    let pages = extract_pages(&doc)?;
    let hash = content_hash(&bytes);
    let doc_id = embedded_doc_id(&doc).unwrap_or_else(|| hash.clone());
    let page_count = pages.len() as u32;
    let page_box_sig = page_box_sig(&pages);
    Ok(InspectedFile {
        doc_id,
        content_hash: hash,
        path: path.to_path_buf(),
        byte_size: metadata.len(),
        page_count,
        page_box_sig,
        pages,
    })
}

/// Canonicalize a path and verify it is inside one of the configured roots.
pub fn validate_root(path: &Path, roots: &[PathBuf]) -> anyhow::Result<PathBuf> {
    let canonical = path
        .canonicalize()
        .with_context(|| format!("resolving {}", path.display()))?;
    let allowed = roots.iter().any(|root| canonical.starts_with(root));
    anyhow::ensure!(allowed, "path escapes configured watch roots");
    Ok(canonical)
}

/// Canonicalize any host path the server can read. Unlike [`validate_root`],
/// this is not restricted to watch roots: `watch_roots` only controls which
/// trees are auto-discovered, not which documents can be opened on demand.
pub fn canonical_pdf_path(path: &Path) -> anyhow::Result<PathBuf> {
    let canonical = path
        .canonicalize()
        .with_context(|| format!("resolving {}", path.display()))?;
    anyhow::ensure!(
        canonical.is_file(),
        "path is not a regular file: {}",
        canonical.display()
    );
    Ok(canonical)
}

pub fn discover_pdfs(roots: &[PathBuf]) -> Vec<PathBuf> {
    fn walk(dir: &Path, out: &mut Vec<PathBuf>, depth: usize) {
        if depth > 32 {
            return;
        }
        let Ok(entries) = std::fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if name.starts_with('.') || name == "node_modules" || name == "target" {
                continue;
            }
            let Ok(file_type) = entry.file_type() else {
                continue;
            };
            if file_type.is_dir() {
                walk(&path, out, depth + 1);
            } else if file_type.is_file()
                && path
                    .extension()
                    .map(|ext| ext.eq_ignore_ascii_case("pdf"))
                    .unwrap_or(false)
            {
                out.push(path);
            }
        }
    }
    let mut out = Vec::new();
    for root in roots {
        walk(root, &mut out, 0);
    }
    out.sort();
    out
}

pub async fn get_doc(pool: &SqlitePool, doc_id: &str) -> sqlx::Result<Option<DocRow>> {
    sqlx::query_as::<_, DocRow>("SELECT * FROM docs WHERE doc_id = ?1")
        .bind(doc_id)
        .fetch_optional(pool)
        .await
}

pub async fn get_doc_by_path(pool: &SqlitePool, path: &Path) -> sqlx::Result<Option<DocRow>> {
    let path = path.to_string_lossy().to_string();
    sqlx::query_as::<_, DocRow>("SELECT * FROM docs WHERE path = ?1")
        .bind(path)
        .fetch_optional(pool)
        .await
}

pub async fn list_docs(
    pool: &SqlitePool,
    query: Option<&str>,
    limit: i64,
    offset: i64,
) -> sqlx::Result<Vec<DocRow>> {
    match query {
        Some(query) if !query.trim().is_empty() => {
            let pattern = format!("%{}%", query.trim());
            sqlx::query_as::<_, DocRow>(
                "SELECT * FROM docs WHERE path LIKE ?1 ORDER BY last_seen_at DESC LIMIT ?2 OFFSET ?3",
            )
            .bind(pattern)
            .bind(limit)
            .bind(offset)
            .fetch_all(pool)
            .await
        }
        _ => {
            sqlx::query_as::<_, DocRow>(
                "SELECT * FROM docs ORDER BY last_seen_at DESC LIMIT ?1 OFFSET ?2",
            )
            .bind(limit)
            .bind(offset)
            .fetch_all(pool)
            .await
        }
    }
}

pub async fn upsert_doc(pool: &SqlitePool, inspected: &InspectedFile) -> sqlx::Result<DocRow> {
    let now = now_ms();
    let path = inspected.path.to_string_lossy().to_string();
    // A different doc occupying the same path is an external replacement; keep
    // its alias for diagnostics but release the UNIQUE(path) slot.
    sqlx::query("DELETE FROM docs WHERE path = ?1 AND doc_id <> ?2")
        .bind(&path)
        .bind(&inspected.doc_id)
        .execute(pool)
        .await?;

    // A scan may be the first thing that notices an external save (for example
    // while the server was stopped). Bump the render epoch when the content
    // hash changed so immutable tile URLs from the previous bytes are not
    // reused after a restart.
    let existing: Option<(String, i64)> =
        sqlx::query_as("SELECT current_hash, epoch FROM docs WHERE doc_id = ?1")
            .bind(&inspected.doc_id)
            .fetch_optional(pool)
            .await?;
    let epoch = match existing {
        Some((hash, epoch)) if hash != inspected.content_hash => epoch.saturating_add(1),
        Some((_, epoch)) => epoch,
        None => 0,
    };

    sqlx::query(
        "INSERT INTO docs
           (doc_id, baseline_hash, current_hash, path, byte_size, page_count, page_box_sig,
            epoch, ink_rev, next_obj_no, status, last_seen_at, created_at)
         VALUES (?1, ?2, ?2, ?3, ?4, ?5, ?6, ?7, 0, 0, 'live', ?8, ?8)
         ON CONFLICT(doc_id) DO UPDATE SET
           current_hash = excluded.current_hash,
           path = excluded.path,
           byte_size = excluded.byte_size,
           page_count = excluded.page_count,
           page_box_sig = excluded.page_box_sig,
           epoch = MAX(docs.epoch, excluded.epoch),
           last_seen_at = excluded.last_seen_at",
    )
    .bind(&inspected.doc_id)
    .bind(&inspected.content_hash)
    .bind(&path)
    .bind(inspected.byte_size as i64)
    .bind(inspected.page_count as i64)
    .bind(&inspected.page_box_sig)
    .bind(epoch)
    .bind(now)
    .execute(pool)
    .await?;

    sqlx::query(
        "INSERT INTO doc_aliases(doc_id, path, seen_at) VALUES (?1, ?2, ?3)
         ON CONFLICT(doc_id, path) DO UPDATE SET seen_at = excluded.seen_at",
    )
    .bind(&inspected.doc_id)
    .bind(&path)
    .bind(now)
    .execute(pool)
    .await?;

    if !inspected.pages.is_empty() {
        replace_pages(pool, &inspected.doc_id, &inspected.pages).await?;
    }
    get_doc(pool, &inspected.doc_id)
        .await?
        .context("doc disappeared after upsert")
        .map_err(|error| sqlx::Error::Protocol(error.to_string()))
}

pub async fn record_bake(
    pool: &SqlitePool,
    doc_id: &str,
    ink_rev: u64,
    byte_size: u64,
    page_box_sig: &str,
) -> sqlx::Result<()> {
    sqlx::query(
        "UPDATE docs SET ink_rev = ?2, byte_size = ?3, page_box_sig = ?4, last_seen_at = ?5
         WHERE doc_id = ?1",
    )
    .bind(doc_id)
    .bind(ink_rev as i64)
    .bind(byte_size as i64)
    .bind(page_box_sig)
    .bind(now_ms())
    .execute(pool)
    .await?;
    Ok(())
}

/// Persist the render epoch after an external file change. Tiles are cache
/// keyed by epoch, so losing this on restart would serve stale pixels.
pub async fn set_epoch(pool: &SqlitePool, doc_id: &str, epoch: u32) -> sqlx::Result<()> {
    sqlx::query("UPDATE docs SET epoch = ?2 WHERE doc_id = ?1")
        .bind(doc_id)
        .bind(epoch as i64)
        .execute(pool)
        .await?;
    Ok(())
}

pub async fn set_status(
    pool: &SqlitePool,
    doc_id: &str,
    status: &str,
    reason: Option<&str>,
) -> sqlx::Result<()> {
    sqlx::query("UPDATE docs SET status = ?2, quarantined_reason = ?3 WHERE doc_id = ?1")
        .bind(doc_id)
        .bind(status)
        .bind(reason)
        .execute(pool)
        .await?;
    Ok(())
}

pub async fn pages_for_doc(
    pool: &SqlitePool,
    doc_id: &str,
) -> sqlx::Result<Vec<crate::pdf::geometry::PageBox>> {
    let rows: Vec<(i64, f64, f64, f64, f64, i64)> = sqlx::query_as(
        "SELECT page_no, x0, y0, x1, y1, rotation FROM pages
         WHERE doc_id = ?1 ORDER BY page_no",
    )
    .bind(doc_id)
    .fetch_all(pool)
    .await?;
    Ok(rows
        .into_iter()
        .map(
            |(page_no, x0, y0, x1, y1, rotation)| crate::pdf::geometry::PageBox {
                index: page_no as u32,
                object_id: (0, 0),
                crop: [x0 as f32, y0 as f32, x1 as f32, y1 as f32],
                rotation: rotation as u16,
            },
        )
        .collect())
}

pub async fn replace_pages(
    pool: &SqlitePool,
    doc_id: &str,
    pages: &[crate::pdf::geometry::PageBox],
) -> sqlx::Result<()> {
    let mut tx = pool.begin().await?;
    sqlx::query("DELETE FROM pages WHERE doc_id = ?1")
        .bind(doc_id)
        .execute(&mut *tx)
        .await?;
    for page in pages {
        sqlx::query(
            "INSERT INTO pages(doc_id, page_no, x0, y0, x1, y1, rotation)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        )
        .bind(doc_id)
        .bind(page.index as i64)
        .bind(page.crop[0] as f64)
        .bind(page.crop[1] as f64)
        .bind(page.crop[2] as f64)
        .bind(page.crop[3] as f64)
        .bind(page.rotation as i64)
        .execute(&mut *tx)
        .await?;
    }
    tx.commit().await?;
    Ok(())
}

pub async fn scan_roots(pool: &SqlitePool, roots: &[PathBuf], max_bytes: u64) -> ScanReport {
    let mut report = ScanReport::default();
    let walk_roots = roots.to_vec();
    let paths = tokio::task::spawn_blocking(move || discover_pdfs(&walk_roots))
        .await
        .unwrap_or_default();
    for path in paths {
        let inspect_path = path.clone();
        let inspected = tokio::task::spawn_blocking(move || inspect_file(&inspect_path, max_bytes))
            .await
            .unwrap_or_else(|error| {
                Err(IdentityError::Io(std::io::Error::other(error.to_string())))
            });
        match inspected {
            Ok(inspected) => {
                let existed = get_doc(pool, &inspected.doc_id)
                    .await
                    .ok()
                    .flatten()
                    .is_some();
                match upsert_doc(pool, &inspected).await {
                    Ok(_) => {
                        if existed {
                            report.updated += 1;
                        } else {
                            report.added += 1;
                        }
                    }
                    Err(error) => report.errors.push(format!("{}: {error}", path.display())),
                }
            }
            Err(IdentityError::TooLarge(_)) => report.skipped += 1,
            Err(error) => report.errors.push(format!("{}: {error}", path.display())),
        }
    }
    report
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hash_is_stable_and_size_sensitive() {
        let a = vec![0u8; 1024];
        let mut b = a.clone();
        b.push(0);
        assert_eq!(content_hash(&a), content_hash(&a));
        assert_ne!(content_hash(&a), content_hash(&b));
        assert_eq!(content_hash(&a).len(), 64);
    }

    #[test]
    fn discovery_ignores_hidden_and_target() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("a.pdf"), b"%PDF-1.7").unwrap();
        std::fs::write(dir.path().join("b.PDF"), b"%PDF-1.7").unwrap();
        std::fs::write(dir.path().join("c.txt"), b"nope").unwrap();
        std::fs::create_dir(dir.path().join("target")).unwrap();
        std::fs::write(dir.path().join("target").join("d.pdf"), b"%PDF-1.7").unwrap();
        let found = discover_pdfs(&[dir.path().to_path_buf()]);
        assert_eq!(found.len(), 2);
    }

    #[test]
    fn canonical_path_accepts_files_outside_roots() {
        let root = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let file = outside.path().join("report.pdf");
        std::fs::write(&file, b"%PDF-1.7").unwrap();

        let canonical = canonical_pdf_path(&file).unwrap();
        assert_eq!(canonical, file.canonicalize().unwrap());
        assert!(validate_root(&file, &[root.path().to_path_buf()]).is_err());
        assert!(canonical_pdf_path(outside.path()).is_err());
    }

    #[tokio::test]
    async fn changed_content_bumps_epoch_once() {
        let dir = tempfile::tempdir().unwrap();
        let pool = crate::store::db::init(dir.path()).await.unwrap();
        let original = InspectedFile {
            doc_id: "a".repeat(64),
            content_hash: "hash-a".to_string(),
            path: dir.path().join("a.pdf"),
            byte_size: 10,
            page_count: 1,
            page_box_sig: "sig".to_string(),
            pages: Vec::new(),
        };
        let first = upsert_doc(&pool, &original).await.unwrap();
        assert_eq!(first.epoch, 0);

        let mut changed = original.clone();
        changed.content_hash = "hash-b".to_string();
        let bumped = upsert_doc(&pool, &changed).await.unwrap();
        assert_eq!(bumped.epoch, 1);

        let unchanged = upsert_doc(&pool, &changed).await.unwrap();
        assert_eq!(unchanged.epoch, 1);
    }
}

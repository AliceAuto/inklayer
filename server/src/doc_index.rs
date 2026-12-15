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

/// A vault-scoped listing shows the vault-relative binding path, not the
/// global physical path (the same document may live in several vaults).
const SCOPED_DOC_COLUMNS: &str = "docs.doc_id, docs.baseline_hash, \
    docs.current_hash, vault_docs.path AS path, vault_docs.path AS vault_path, \
    docs.byte_size, \
    docs.page_count, docs.page_box_sig, docs.epoch, docs.ink_rev, \
    docs.next_obj_no, docs.status, docs.quarantined_reason, \
    docs.last_seen_at, docs.created_at, docs.owner_id";

#[derive(Debug, Clone, Serialize, sqlx::FromRow)]
pub struct DocRow {
    pub doc_id: String,
    pub baseline_hash: String,
    pub current_hash: String,
    pub path: String,
    /// Logical vault-relative path. Independent of the host filesystem path.
    #[sqlx(default)]
    pub vault_path: Option<String>,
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
    pub owner_id: String,
}

/// Optional vault binding written after a document is indexed.
#[derive(Debug, Clone, Copy)]
pub struct DocBinding<'a> {
    pub vault_id: &'a str,
    pub path: &'a str,
    pub local_hash: Option<&'a str>,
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
    /// Bound documents whose host file is currently absent. They are not
    /// deleted: CRDT/history must survive a temporary unmount or deletion.
    pub missing: usize,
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
    normalize_doc_id(&String::from_utf8_lossy(bytes))
}

/// Canonical public document id: 64 lowercase hex characters. Shared by every
/// entry point that accepts a doc id from a client or URL.
pub fn normalize_doc_id(raw: &str) -> Option<String> {
    let value = raw.trim().to_ascii_lowercase();
    (value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_hexdigit())).then_some(value)
}

/// Same digest as [`content_hash`] but reads only the head/tail windows.
fn content_hash_path(path: &Path) -> std::io::Result<String> {
    use std::io::{Read, Seek, SeekFrom};

    let mut file = std::fs::File::open(path)?;
    let size = file.metadata()?.len();
    let head_len = size.min(DEFAULT_HEAD_BYTES as u64) as usize;
    let tail_len = size.min(DEFAULT_TAIL_BYTES as u64) as usize;
    let mut head = vec![0u8; head_len];
    if head_len > 0 {
        file.read_exact(&mut head)?;
    }
    let mut tail = vec![0u8; tail_len];
    if tail_len > 0 {
        file.seek(SeekFrom::End(-(tail_len as i64)))?;
        file.read_exact(&mut tail)?;
    }
    let mut hasher = blake3::Hasher::new();
    hasher.update(&head);
    hasher.update(&tail);
    hasher.update(&size.to_le_bytes());
    Ok(hasher.finalize().to_hex().to_string())
}

/// Drop image XObjects while parsing. Page geometry and `/Info` never need
/// them, and a 500 MB PDF otherwise materializes another full copy of every
/// image stream in the document graph.
///
/// lopdf ignores the returned object for direct objects but stores it for
/// objects inside `/ObjStm`. Returning a clone (rather than moving the value
/// out with `mem::replace`) is required: replacing would turn every direct
/// object, including `/Info`, into null.
fn skip_image_streams(
    (object_id, generation): (u32, u16),
    object: &mut Object,
) -> Option<((u32, u16), Object)> {
    if let Object::Stream(stream) = object {
        if stream
            .dict
            .get(b"Subtype")
            .ok()
            .and_then(|value| value.as_name().ok())
            .is_some_and(|name| name == b"Image")
        {
            return None;
        }
    }
    Some(((object_id, generation), object.clone()))
}

/// Content identity for a document first seen through a vault. Including the
/// vault keeps identical bytes in two vaults as two independent documents, so
/// baking one never silently rewrites the other's file.
pub fn scoped_doc_id(owner_id: &str, vault_id: &str, content_hash: &str) -> String {
    let mut hasher = blake3::Hasher::new();
    hasher.update(owner_id.as_bytes());
    hasher.update(b"\0");
    hasher.update(vault_id.as_bytes());
    hasher.update(b"\0");
    hasher.update(content_hash.as_bytes());
    hasher.finalize().to_hex().to_string()
}

pub fn inspect_file(path: &Path, max_bytes: u64) -> Result<InspectedFile, IdentityError> {
    inspect_file_scoped(path, max_bytes, None)
}

/// Inspect a PDF, optionally anchoring a brand-new document to an owner/vault.
/// An embedded `/InkLayerDocId` always wins so a baked copy keeps its identity
/// when it moves back into the vault.
pub fn inspect_file_scoped(
    path: &Path,
    max_bytes: u64,
    scope: Option<(&str, &str)>,
) -> Result<InspectedFile, IdentityError> {
    let metadata = std::fs::metadata(path)?;
    if metadata.len() > max_bytes {
        return Err(IdentityError::TooLarge(metadata.len()));
    }
    // `load_filtered` still streams the file once, but skipping image
    // XObjects keeps the retained object graph small. The old `load_mem`
    // held the raw 500 MB buffer plus every image stream at the same time.
    let doc = Document::load_filtered(path, skip_image_streams)?;
    let pages = extract_pages(&doc)?;
    let hash = content_hash_path(path)?;
    let doc_id = embedded_doc_id(&doc).unwrap_or_else(|| match scope {
        Some((owner_id, vault_id)) => scoped_doc_id(owner_id, vault_id, &hash),
        None => hash.clone(),
    });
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

/// A baked PDF copied from another user carries that user's embedded
/// `/InkLayerDocId`. Reusing it would share (or leak) another user's history, so
/// assign a fresh owner/vault-scoped identity. The next bake rewrites the Info
/// id to the new value.
pub async fn reassign_foreign_identity(
    pool: &SqlitePool,
    inspected: &mut InspectedFile,
    owner_id: &str,
    vault_id: &str,
) -> sqlx::Result<()> {
    if let Some(row) = get_doc(pool, &inspected.doc_id).await? {
        let mut reassign = row.owner_id != owner_id;
        if !reassign && !vault_id.is_empty() {
            // An embedded /InkLayerDocId from another vault is still a foreign
            // identity for this vault: the same bytes copied into a second
            // vault must not share one host path or one CRDT history.
            let bound: Option<(String,)> = sqlx::query_as(
                "SELECT path FROM vault_docs WHERE vault_id = ?1 AND doc_id = ?2 LIMIT 1",
            )
            .bind(vault_id)
            .bind(&inspected.doc_id)
            .fetch_optional(pool)
            .await?;
            reassign = bound.is_none();
        }
        if reassign {
            inspected.doc_id = scoped_doc_id(owner_id, vault_id, &inspected.content_hash);
        }
    }
    Ok(())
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

pub async fn get_doc_by_path_scoped(
    pool: &SqlitePool,
    owner_id: &str,
    path: &Path,
) -> sqlx::Result<Option<DocRow>> {
    let path = path.to_string_lossy().to_string();
    sqlx::query_as::<_, DocRow>("SELECT * FROM docs WHERE path = ?1 AND owner_id = ?2")
        .bind(path)
        .bind(owner_id)
        .fetch_optional(pool)
        .await
}

pub async fn list_docs(
    pool: &SqlitePool,
    query: Option<&str>,
    limit: i64,
    offset: i64,
) -> sqlx::Result<Vec<DocRow>> {
    list_docs_scoped(pool, "local", None, query, limit, offset).await
}

pub async fn list_docs_scoped(
    pool: &SqlitePool,
    owner_id: &str,
    vault_id: Option<&str>,
    query: Option<&str>,
    limit: i64,
    offset: i64,
) -> sqlx::Result<Vec<DocRow>> {
    let query = query.map(str::trim).filter(|value| !value.is_empty());
    match (vault_id, query) {
        (Some(vault_id), Some(query)) => {
            let pattern = format!("%{query}%");
            let sql = format!(
                "SELECT {SCOPED_DOC_COLUMNS} FROM docs
                 JOIN vault_docs ON vault_docs.doc_id = docs.doc_id
                 WHERE docs.owner_id = ?1 AND vault_docs.vault_id = ?2
                   AND vault_docs.path NOT LIKE '.%' AND vault_docs.path NOT LIKE '%/.*'
                   AND vault_docs.path LIKE ?3
                 ORDER BY docs.last_seen_at DESC LIMIT ?4 OFFSET ?5"
            );
            sqlx::query_as::<_, DocRow>(&sql)
                .bind(owner_id)
                .bind(vault_id)
                .bind(pattern)
                .bind(limit)
                .bind(offset)
                .fetch_all(pool)
                .await
        }
        (Some(vault_id), None) => {
            let sql = format!(
                "SELECT {SCOPED_DOC_COLUMNS} FROM docs
                 JOIN vault_docs ON vault_docs.doc_id = docs.doc_id
                 WHERE docs.owner_id = ?1 AND vault_docs.vault_id = ?2
                   AND vault_docs.path NOT LIKE '.%' AND vault_docs.path NOT LIKE '%/.*'
                 ORDER BY docs.last_seen_at DESC LIMIT ?3 OFFSET ?4"
            );
            sqlx::query_as::<_, DocRow>(&sql)
                .bind(owner_id)
                .bind(vault_id)
                .bind(limit)
                .bind(offset)
                .fetch_all(pool)
                .await
        }
        (None, Some(query)) => {
            let pattern = format!("%{query}%");
            sqlx::query_as::<_, DocRow>(
                "SELECT docs.*, (SELECT path FROM vault_docs WHERE vault_docs.doc_id = docs.doc_id
                 ORDER BY updated_at DESC LIMIT 1) AS vault_path
                 FROM docs WHERE owner_id = ?1 AND docs.path LIKE ?2
                 ORDER BY last_seen_at DESC LIMIT ?3 OFFSET ?4",
            )
            .bind(owner_id)
            .bind(pattern)
            .bind(limit)
            .bind(offset)
            .fetch_all(pool)
            .await
        }
        (None, None) => {
            sqlx::query_as::<_, DocRow>(
                "SELECT docs.*, (SELECT path FROM vault_docs WHERE vault_docs.doc_id = docs.doc_id
                 ORDER BY updated_at DESC LIMIT 1) AS vault_path
                 FROM docs WHERE owner_id = ?1
                 ORDER BY last_seen_at DESC LIMIT ?2 OFFSET ?3",
            )
            .bind(owner_id)
            .bind(limit)
            .bind(offset)
            .fetch_all(pool)
            .await
        }
    }
}

/// Modification time of a path as unix milliseconds, if it exists.
pub fn file_modified_ms(path: &Path) -> Option<i64> {
    let modified = std::fs::metadata(path).ok()?.modified().ok()?;
    let duration = modified.duration_since(std::time::UNIX_EPOCH).ok()?;
    i64::try_from(duration.as_millis()).ok()
}

/// Single-user multi-device LWW for the same doc_id appearing at two paths
/// (for example a Syncthing/Obsidian Sync conflict copy). The candidate wins
/// only when it is strictly newer than the current canonical file; a small
/// tolerance absorbs filesystem timestamp granularity and copy skew.
pub fn candidate_is_newer(existing: &Path, candidate: &Path) -> bool {
    let Some(candidate_ms) = file_modified_ms(candidate) else {
        return false;
    };
    let Some(existing_ms) = file_modified_ms(existing) else {
        return true;
    };
    candidate_ms > existing_ms.saturating_add(1_000)
}

pub async fn upsert_doc(pool: &SqlitePool, inspected: &InspectedFile) -> sqlx::Result<DocRow> {
    upsert_doc_scoped(pool, inspected, "local", None).await
}

/// Index a document under one owner, optionally binding it to a vault.
pub async fn upsert_doc_scoped(
    pool: &SqlitePool,
    inspected: &InspectedFile,
    owner_id: &str,
    binding: Option<DocBinding<'_>>,
) -> sqlx::Result<DocRow> {
    let now = now_ms();
    let scan_path = inspected.path.to_string_lossy().to_string();
    let mut path = scan_path.clone();
    // A watch-root scan must not steal a document that a vault already owns.
    // The vault binding is the user-visible path; the scan copy is only an
    // alias (for example `.demo/vault` vs an Obsidian vault copy).
    if binding.is_none() {
        let bound: Option<(String,)> =
            sqlx::query_as("SELECT path FROM vault_docs WHERE doc_id = ?1 LIMIT 1")
                .bind(&inspected.doc_id)
                .fetch_optional(pool)
                .await?;
        let existing_path: Option<(String,)> =
            sqlx::query_as("SELECT path FROM docs WHERE doc_id = ?1")
                .bind(&inspected.doc_id)
                .fetch_optional(pool)
                .await?;
        if let Some((existing_path,)) = existing_path {
            if bound.is_some() {
                path = existing_path;
            } else if existing_path != scan_path
                && !candidate_is_newer(Path::new(&existing_path), &inspected.path)
            {
                // The doc_id is shared by two synced copies; the newer file
                // stays canonical and the stale duplicate is only an alias.
                sqlx::query(
                    "INSERT INTO doc_aliases(doc_id, path, seen_at) VALUES (?1, ?2, ?3)
                     ON CONFLICT(doc_id, path) DO UPDATE SET seen_at = excluded.seen_at",
                )
                .bind(&inspected.doc_id)
                .bind(&scan_path)
                .bind(now)
                .execute(pool)
                .await?;
                if let Some(row) = get_doc(pool, &inspected.doc_id).await? {
                    if row.owner_id != owner_id {
                        return Err(sqlx::Error::Protocol(format!(
                            "doc {} belongs to another owner",
                            inspected.doc_id
                        )));
                    }
                    return Ok(row);
                }
            }
        }
    }
    // A different doc occupying the same path is an external replacement; keep
    // its alias for diagnostics but release the UNIQUE(path) slot.
    sqlx::query("DELETE FROM docs WHERE path = ?1 AND doc_id <> ?2")
        .bind(&scan_path)
        .bind(&inspected.doc_id)
        .execute(pool)
        .await?;

    // A scan may be the first thing that notices an external save (for example
    // while the server was stopped). Bump the render epoch when the content
    // hash changed so immutable tile URLs from the previous bytes are not
    // reused after a restart.
    let existing: Option<(String, i64, String)> =
        sqlx::query_as("SELECT current_hash, epoch, owner_id FROM docs WHERE doc_id = ?1")
            .bind(&inspected.doc_id)
            .fetch_optional(pool)
            .await?;
    if let Some((_, _, existing_owner)) = &existing {
        if existing_owner != owner_id {
            return Err(sqlx::Error::Protocol(format!(
                "doc {} belongs to another owner",
                inspected.doc_id
            )));
        }
    }
    let epoch = match existing {
        Some((hash, epoch, _)) if hash != inspected.content_hash => epoch.saturating_add(1),
        Some((_, epoch, _)) => epoch,
        None => 0,
    };

    sqlx::query(
        "INSERT INTO docs
           (doc_id, baseline_hash, current_hash, path, byte_size, page_count, page_box_sig,
            epoch, ink_rev, next_obj_no, status, last_seen_at, created_at, owner_id)
         VALUES (?1, ?2, ?2, ?3, ?4, ?5, ?6, ?7, 0, 0, 'live', ?8, ?8, ?9)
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
    .bind(owner_id)
    .execute(pool)
    .await?;

    sqlx::query(
        "INSERT INTO doc_aliases(doc_id, path, seen_at) VALUES (?1, ?2, ?3)
         ON CONFLICT(doc_id, path) DO UPDATE SET seen_at = excluded.seen_at",
    )
    .bind(&inspected.doc_id)
    .bind(&scan_path)
    .bind(now)
    .execute(pool)
    .await?;

    if !inspected.pages.is_empty() {
        replace_pages(pool, &inspected.doc_id, &inspected.pages).await?;
    }
    if let Some(binding) = binding {
        crate::vaults::bind_doc(
            pool,
            binding.vault_id,
            &inspected.doc_id,
            binding.path,
            binding.local_hash,
        )
        .await?;
    }
    get_doc(pool, &inspected.doc_id)
        .await?
        .context("doc disappeared after upsert")
        .map_err(|error| sqlx::Error::Protocol(error.to_string()))
}

/// Point a document at a new canonical host path without changing its CRDT
/// identity. Used when a vault binding resolves to a different copy than the
/// path stored by an earlier watch-root scan.
pub async fn set_path(pool: &SqlitePool, doc_id: &str, path: &str) -> sqlx::Result<()> {
    sqlx::query("UPDATE docs SET path = ?2, last_seen_at = ?3 WHERE doc_id = ?1")
        .bind(doc_id)
        .bind(path)
        .bind(now_ms())
        .execute(pool)
        .await?;
    Ok(())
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

pub async fn scan_roots(
    pool: &SqlitePool,
    roots: &[PathBuf],
    max_bytes: u64,
    owner_id: &str,
) -> ScanReport {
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
                match upsert_doc_scoped(pool, &inspected, owner_id, None).await {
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
    async fn vault_scope_reassigns_embedded_identity_from_another_vault() {
        let dir = tempfile::tempdir().unwrap();
        let pool = crate::store::db::init(dir.path()).await.unwrap();
        crate::vaults::ensure_user_with_token(&pool, "local", "Local", "token", "admin")
            .await
            .unwrap();
        crate::vaults::register(&pool, "local", "vault-a", "A", None)
            .await
            .unwrap()
            .unwrap();
        crate::vaults::register(&pool, "local", "vault-b", "B", None)
            .await
            .unwrap()
            .unwrap();
        let original = InspectedFile {
            doc_id: "a".repeat(64),
            content_hash: "hash-a".to_string(),
            path: dir.path().join("a.pdf"),
            byte_size: 10,
            page_count: 1,
            page_box_sig: "sig".to_string(),
            pages: Vec::new(),
        };
        upsert_doc(&pool, &original).await.unwrap();
        crate::vaults::bind_doc(&pool, "vault-a", &original.doc_id, "a.pdf", None)
            .await
            .unwrap();

        // Same baked PDF copied into another vault must get its own identity.
        let mut second = original.clone();
        second.path = dir.path().join("b.pdf");
        reassign_foreign_identity(&pool, &mut second, "local", "vault-b")
            .await
            .unwrap();
        assert_ne!(second.doc_id, original.doc_id);
        upsert_doc(&pool, &second).await.unwrap();

        // Once bound, re-opening the same vault keeps that identity.
        crate::vaults::bind_doc(&pool, "vault-b", &second.doc_id, "b.pdf", None)
            .await
            .unwrap();
        let mut reopened = second.clone();
        reassign_foreign_identity(&pool, &mut reopened, "local", "vault-b")
            .await
            .unwrap();
        assert_eq!(reopened.doc_id, second.doc_id);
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

    fn set_mtime(path: &Path, time: std::time::SystemTime) {
        let file = std::fs::OpenOptions::new().write(true).open(path).unwrap();
        file.set_times(std::fs::FileTimes::new().set_modified(time))
            .unwrap();
    }

    #[test]
    fn candidate_is_newer_compares_file_mtime() {
        let dir = tempfile::tempdir().unwrap();
        let newer = dir.path().join("newer.pdf");
        let older = dir.path().join("older.pdf");
        std::fs::write(&newer, b"%PDF-1.7").unwrap();
        std::fs::write(&older, b"%PDF-1.7").unwrap();
        let now = std::time::SystemTime::now();
        set_mtime(&newer, now);
        set_mtime(&older, now - std::time::Duration::from_secs(30));
        assert!(!candidate_is_newer(&newer, &older));
        assert!(candidate_is_newer(&older, &newer));
        assert!(candidate_is_newer(&dir.path().join("missing.pdf"), &newer));
        assert!(!candidate_is_newer(&newer, &dir.path().join("missing.pdf")));
    }

    #[tokio::test]
    async fn stale_duplicate_scan_keeps_newer_canonical_path() {
        let dir = tempfile::tempdir().unwrap();
        let pool = crate::store::db::init(dir.path()).await.unwrap();
        let newer_path = dir.path().join("newer.pdf");
        let older_path = dir.path().join("older.pdf");
        std::fs::write(&newer_path, b"%PDF-1.7").unwrap();
        std::fs::write(&older_path, b"%PDF-1.7").unwrap();
        let now = std::time::SystemTime::now();
        set_mtime(&newer_path, now);
        set_mtime(&older_path, now - std::time::Duration::from_secs(30));
        let make = |path: &Path, hash: &str| InspectedFile {
            doc_id: "b".repeat(64),
            content_hash: hash.to_string(),
            path: path.to_path_buf(),
            byte_size: 8,
            page_count: 1,
            page_box_sig: "sig".to_string(),
            pages: Vec::new(),
        };
        let first = upsert_doc(&pool, &make(&newer_path, "hash-new"))
            .await
            .unwrap();
        assert_eq!(first.path, newer_path.to_string_lossy());
        let stale = upsert_doc(&pool, &make(&older_path, "hash-old"))
            .await
            .unwrap();
        assert_eq!(stale.path, newer_path.to_string_lossy());
        assert_eq!(stale.current_hash, "hash-new");
    }
}

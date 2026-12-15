use crate::auth::AuthUser;
use crate::doc_index::{self, DocRow};
use crate::error::ApiError;
use crate::pdf::appearance::{now_ms, StrokeRecord, Tool};
use crate::pdf::geometry::{page_box_sig, PageBox};
use crate::pdf::ink_geom::InkPoint;
use crate::pdf::source;
use crate::state::AppState;
use crate::vaults;
use axum::body::Body;
use axum::extract::{Extension, Path, Query, State};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::Response;
use axum::Json;
use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine as _;
use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::AsyncWriteExt;

use super::common::{apply_and_publish, load_owned_doc, open_doc_slot, open_owned_slot};

/// Clock-skew / request-latency tolerance for last-write-wins arbitration.
/// A candidate older than the server revision by more than this is superseded.
const LWW_GRACE_MS: i64 = 2_000;

#[derive(Debug, Deserialize)]
pub struct ListQuery {
    pub q: Option<String>,
    pub limit: Option<i64>,
    pub offset: Option<i64>,
}

#[derive(Debug, Deserialize)]
pub struct PathQuery {
    pub path: String,
}

#[derive(Debug, Deserialize)]
pub struct FlushQuery {
    pub wait: Option<u8>,
}

#[derive(Debug, Deserialize, Default)]
pub struct StrokesQuery {
    /// Include full point arrays for offline rendering.
    pub points: Option<u8>,
}

#[derive(Debug, Deserialize)]
pub struct StateUpdate {
    /// Base64 Yjs v1 update (full state or delta).
    pub update: String,
}

#[derive(Debug, Deserialize)]
pub struct StrokeInput {
    pub page: u32,
    pub tool: Option<u8>,
    pub color: Option<u32>,
    pub width: Option<f32>,
    /// `[x, y, pressure, t_ms]` in canonical PDF points.
    pub points: Vec<[f64; 4]>,
    pub author: Option<String>,
    pub id: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct ImportQuery {
    /// Original filename, currently advisory; the managed file is named by doc_id.
    pub name: Option<String>,
    /// Replace an existing managed PDF with the same doc_id (external revision).
    pub replace: Option<u8>,
    /// Client-side file modification time (unix ms). Used only for single-user
    /// last-write-wins: a replace older than the server revision is rejected.
    pub modified_ms: Option<i64>,
}

/// Wire shape for `GET /docs`. A typed DTO keeps list/detail fields in sync and
/// makes an added column impossible to expose in one endpoint only.
#[derive(Debug, Serialize)]
struct DocSummary<'a> {
    doc_id: &'a str,
    path: &'a str,
    vault_path: Option<&'a str>,
    byte_size: i64,
    page_count: i64,
    epoch: i64,
    ink_rev: i64,
    status: &'a str,
    last_seen_at: i64,
}

impl<'a> From<&'a DocRow> for DocSummary<'a> {
    fn from(row: &'a DocRow) -> Self {
        Self {
            doc_id: &row.doc_id,
            path: &row.path,
            vault_path: row.vault_path.as_deref(),
            byte_size: row.byte_size,
            page_count: row.page_count,
            epoch: row.epoch,
            ink_rev: row.ink_rev,
            status: &row.status,
            last_seen_at: row.last_seen_at,
        }
    }
}

#[derive(Debug, Serialize)]
struct DocDetail<'a> {
    doc_id: &'a str,
    path: &'a str,
    byte_size: i64,
    page_count: i64,
    epoch: i64,
    ink_rev: i64,
    status: &'a str,
    page_box_sig: &'a str,
    quarantined_reason: Option<&'a str>,
    created_at: i64,
    last_seen_at: i64,
    replicas: Vec<Value>,
}

impl<'a> From<&'a DocRow> for DocDetail<'a> {
    fn from(row: &'a DocRow) -> Self {
        Self {
            doc_id: &row.doc_id,
            path: &row.path,
            byte_size: row.byte_size,
            page_count: row.page_count,
            epoch: row.epoch,
            ink_rev: row.ink_rev,
            status: &row.status,
            page_box_sig: &row.page_box_sig,
            quarantined_reason: row.quarantined_reason.as_deref(),
            created_at: row.created_at,
            last_seen_at: row.last_seen_at,
            replicas: Vec::new(),
        }
    }
}

/// One manifest page entry. Cached rows have no lopdf object id yet, so the
/// field is a JSON value: `""` for cache hits, the object number after a parse.
#[derive(Debug, Serialize)]
struct PageEntry {
    index: u32,
    width: f32,
    height: f32,
    display_width: f32,
    display_height: f32,
    #[serde(rename = "cropbox")]
    crop: [f32; 4],
    rotation: u16,
    object_id: Value,
}

impl PageEntry {
    fn new(page: &PageBox, object_id: Value) -> Self {
        let (display_width, display_height) = page.display_size();
        Self {
            index: page.index,
            width: page.width(),
            height: page.height(),
            display_width,
            display_height,
            crop: page.crop,
            rotation: page.rotation,
            object_id,
        }
    }
}

#[derive(Debug, Serialize)]
struct ManifestResponse<'a> {
    doc_id: &'a str,
    path: &'a str,
    page_count: usize,
    pages: Vec<PageEntry>,
    page_box_sig: &'a str,
    content_hash: &'a str,
    epoch: i64,
    ink_rev: i64,
    pdf_size: u64,
    status: &'a str,
}

pub async fn list(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Query(query): Query<ListQuery>,
    headers: HeaderMap,
) -> Result<Json<Value>, ApiError> {
    let limit = query.limit.unwrap_or(50).clamp(1, 200);
    let offset = query.offset.unwrap_or(0).max(0);
    let vault = super::vaults::resolve_optional(&state, &auth.user_id, &headers).await?;
    let rows = doc_index::list_docs_scoped(
        &state.pool,
        &auth.user_id,
        vault.as_ref().map(|row| row.vault_id.as_str()),
        query.q.as_deref(),
        limit,
        offset,
    )
    .await?;
    let docs: Vec<DocSummary> = rows.iter().map(DocSummary::from).collect();
    Ok(Json(json!({
        "docs": docs,
        "limit": limit,
        "offset": offset,
        "vault_id": vault.as_ref().map(|row| row.vault_id.as_str()),
    })))
}

pub async fn get(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(doc_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let row = load_owned_doc(&state, &auth.user_id, &doc_id).await?;
    Ok(Json(doc_detail(&row)))
}

pub async fn manifest(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(doc_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let row = load_owned_doc(&state, &auth.user_id, &doc_id).await?;
    let cached_pages = crate::doc_index::pages_for_doc(&state.pool, &doc_id).await?;
    if !cached_pages.is_empty() && cached_pages.len() as i64 == row.page_count {
        let pages = cached_pages
            .iter()
            .map(|page| PageEntry::new(page, json!("")))
            .collect();
        return Ok(Json(json!(ManifestResponse {
            doc_id: &row.doc_id,
            path: &row.path,
            page_count: cached_pages.len(),
            pages,
            page_box_sig: &row.page_box_sig,
            content_hash: &row.current_hash,
            epoch: row.epoch,
            ink_rev: row.ink_rev,
            pdf_size: row.byte_size as u64,
            status: &row.status,
        })));
    }

    let file = PathBuf::from(&row.path);
    let pool = state.pool.clone();
    let loaded = tokio::task::spawn_blocking(move || source::read(&file))
        .await
        .map_err(|error| ApiError::Internal(error.into()))??;
    let pages = loaded.pages;
    let sig = page_box_sig(&pages);
    let response = ManifestResponse {
        doc_id: &row.doc_id,
        path: &row.path,
        page_count: pages.len(),
        pages: pages
            .iter()
            .map(|page| PageEntry::new(page, json!(page.object_id.0)))
            .collect(),
        page_box_sig: &sig,
        content_hash: &row.current_hash,
        epoch: row.epoch,
        ink_rev: row.ink_rev,
        pdf_size: loaded.bytes.len() as u64,
        status: &row.status,
    };
    let manifest = json!(response);
    let _ = crate::doc_index::replace_pages(&pool, &doc_id, &pages).await;
    Ok(Json(manifest))
}

pub async fn path(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(doc_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let row = load_owned_doc(&state, &auth.user_id, &doc_id).await?;
    let exists = std::path::Path::new(&row.path).exists();
    Ok(Json(json!({
        "doc_id": row.doc_id,
        "path": row.path,
        "exists": exists,
        "status": row.status,
    })))
}

/// Compare host paths without Windows verbatim prefixes, slash style, or case.
fn same_host_path(a: &str, b: &str) -> bool {
    fn norm(value: &str) -> String {
        let mut text = value.replace('\\', "/");
        if let Some(rest) = text.strip_prefix("//?/") {
            text = rest.to_string();
        }
        text.trim_end_matches('/').to_ascii_lowercase()
    }
    norm(a) == norm(b)
}

/// After `by-path` changes a document's canonical file, a loaded sync slot
/// still points at the old path. Rebind it and force one reconciliation bake so
/// the new host file receives the current CRDT annotations.
async fn schedule_rebind_bake(state: &Arc<AppState>, prior_path: Option<&str>, row: &DocRow) {
    if prior_path
        .map(|path| same_host_path(path, &row.path))
        .unwrap_or(false)
    {
        return;
    }
    state
        .hub
        .rebind_path(&row.doc_id, std::path::Path::new(&row.path));
    let hub = state.hub.clone();
    let doc_id = row.doc_id.clone();
    tokio::spawn(async move {
        if let Err(error) = hub.flush(&doc_id, true).await {
            tracing::warn!(%doc_id, %error, "rebind bake failed");
        }
    });
}

pub async fn by_path(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Query(query): Query<PathQuery>,
    headers: HeaderMap,
) -> Result<Json<Value>, ApiError> {
    let path = PathBuf::from(&query.path);
    // Watch roots drive auto-discovery, not access control: an authenticated
    // caller may index any PDF the server process can read. Deployments that
    // want the old confinement can set INKLAYER_RESTRICT_TO_WATCH_ROOTS=1.
    let canonical = if state.config.restrict_to_watch_roots {
        doc_index::validate_root(&path, &state.config.watch_roots)
    } else {
        doc_index::canonical_pdf_path(&path)
    }
    .map_err(|error| ApiError::BadRequest(error.to_string()))?;

    if let Some(vault) = super::vaults::resolve_optional(&state, &auth.user_id, &headers).await? {
        let binding =
            vaults::relative_binding(vault.root.as_deref(), &canonical).ok_or_else(|| {
                ApiError::BadRequest(
                    "path is outside the registered vault root; use import for managed copies"
                        .to_string(),
                )
            })?;
        if let Some(mut row) = vaults::doc_for_path(&state.pool, &vault.vault_id, &binding).await? {
            let canonical_text = canonical.to_string_lossy().to_string();
            if !same_host_path(&row.path, &canonical_text) {
                tracing::debug!(doc_id = %row.doc_id, stored = %row.path, canonical = %canonical_text, "vault path rebind");
                doc_index::set_path(&state.pool, &row.doc_id, &canonical_text).await?;
                state
                    .hub
                    .rebind_path(&row.doc_id, std::path::Path::new(&canonical_text));
                row.path = canonical_text;
                // Even when the slot was not loaded yet, force one bake so the
                // vault host file receives the authoritative annotations.
                let hub = state.hub.clone();
                let doc_id = row.doc_id.clone();
                tokio::spawn(async move {
                    if let Err(error) = hub.flush(&doc_id, true).await {
                        tracing::warn!(%doc_id, %error, "vault path rebind bake failed");
                    }
                });
            }
            return Ok(Json(doc_detail(&row)));
        }
        let mut inspected = doc_index::inspect_file_scoped(
            &canonical,
            state.config.max_file_bytes,
            Some((&auth.user_id, &vault.vault_id)),
        )
        .map_err(|error| ApiError::BadRequest(error.to_string()))?;
        let prior_path = doc_index::get_doc(&state.pool, &inspected.doc_id)
            .await?
            .map(|row| row.path);
        doc_index::reassign_foreign_identity(
            &state.pool,
            &mut inspected,
            &auth.user_id,
            &vault.vault_id,
        )
        .await?;
        let row = doc_index::upsert_doc_scoped(
            &state.pool,
            &inspected,
            &auth.user_id,
            Some(doc_index::DocBinding {
                vault_id: &vault.vault_id,
                path: &binding,
                local_hash: None,
            }),
        )
        .await?;
        schedule_rebind_bake(&state, prior_path.as_deref(), &row).await;
        return Ok(Json(doc_detail(&row)));
    }

    if let Some(row) =
        doc_index::get_doc_by_path_scoped(&state.pool, &auth.user_id, &canonical).await?
    {
        return Ok(Json(doc_detail(&row)));
    }
    let scope = if auth.is_admin() {
        None
    } else {
        Some((auth.user_id.as_str(), ""))
    };
    let mut inspected =
        doc_index::inspect_file_scoped(&canonical, state.config.max_file_bytes, scope)
            .map_err(|error| ApiError::BadRequest(error.to_string()))?;
    let prior_path = doc_index::get_doc(&state.pool, &inspected.doc_id)
        .await?
        .map(|row| row.path);
    doc_index::reassign_foreign_identity(&state.pool, &mut inspected, &auth.user_id, "").await?;
    let row = doc_index::upsert_doc_scoped(&state.pool, &inspected, &auth.user_id, None).await?;
    schedule_rebind_bake(&state, prior_path.as_deref(), &row).await;
    Ok(Json(doc_detail(&row)))
}

/// Import a PDF into server-managed storage.
///
/// The uploaded bytes live under `INKLAYER_DATA_DIR/managed/<doc_id>.pdf`, so
/// the server no longer needs filesystem access to the original vault path.
/// This is the OneNote-style managed-copy counterpart to `by-path`.
pub async fn import(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Query(query): Query<ImportQuery>,
    headers: HeaderMap,
    body: Body,
) -> Result<Json<Value>, ApiError> {
    let vault = super::vaults::resolve_optional(&state, &auth.user_id, &headers).await?;
    if let Some(length) = headers
        .get(header::CONTENT_LENGTH)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.parse::<u64>().ok())
    {
        if length > state.config.max_file_bytes {
            return Err(ApiError::BadRequest(format!(
                "uploaded PDF exceeds max_file_bytes ({})",
                state.config.max_file_bytes
            )));
        }
    }

    let uploads = state.config.data_dir.join("uploads");
    tokio::fs::create_dir_all(&uploads)
        .await
        .map_err(|error| ApiError::Internal(error.into()))?;
    let temp = uploads.join(format!("upload-{}.pdf", uuid::Uuid::new_v4()));
    let mut file = tokio::fs::File::create(&temp)
        .await
        .map_err(|error| ApiError::Internal(error.into()))?;
    let mut stream = body.into_data_stream();
    let mut size = 0u64;
    let mut prefix = Vec::with_capacity(5);
    while let Some(chunk) = stream.next().await {
        let chunk = match chunk {
            Ok(chunk) => chunk,
            Err(error) => {
                let _ = tokio::fs::remove_file(&temp).await;
                return Err(ApiError::BadRequest(format!(
                    "upload stream failed: {error}"
                )));
            }
        };
        size = size.saturating_add(chunk.len() as u64);
        if size > state.config.max_file_bytes {
            drop(file);
            let _ = tokio::fs::remove_file(&temp).await;
            return Err(ApiError::BadRequest(format!(
                "uploaded PDF exceeds max_file_bytes ({})",
                state.config.max_file_bytes
            )));
        }
        if prefix.len() < 5 {
            let take = (5 - prefix.len()).min(chunk.len());
            prefix.extend_from_slice(&chunk[..take]);
        }
        if let Err(error) = file.write_all(&chunk).await {
            drop(file);
            let _ = tokio::fs::remove_file(&temp).await;
            return Err(ApiError::Internal(error.into()));
        }
    }
    if let Err(error) = file.flush().await {
        let _ = tokio::fs::remove_file(&temp).await;
        return Err(ApiError::Internal(error.into()));
    }
    drop(file);
    if size == 0 {
        let _ = tokio::fs::remove_file(&temp).await;
        return Err(ApiError::BadRequest("uploaded PDF is empty".to_string()));
    }
    if prefix.as_slice() != b"%PDF-" {
        let _ = tokio::fs::remove_file(&temp).await;
        return Err(ApiError::BadRequest(
            "uploaded bytes are not a PDF".to_string(),
        ));
    }

    finalize_import(
        &state,
        temp,
        query.name.as_deref(),
        query.replace.unwrap_or(0) != 0,
        query.modified_ms,
        &auth.user_id,
        vault.as_ref(),
    )
    .await
}

/// Finalize an uploaded temp file into managed storage and return doc detail.
pub(crate) async fn finalize_import(
    state: &Arc<AppState>,
    temp: PathBuf,
    name: Option<&str>,
    replace: bool,
    modified_ms: Option<i64>,
    owner_id: &str,
    vault: Option<&vaults::VaultRow>,
) -> Result<Json<Value>, ApiError> {
    let size = tokio::fs::metadata(&temp)
        .await
        .map(|meta| meta.len())
        .unwrap_or(0);
    let mut inspected = match doc_index::inspect_file_scoped(
        &temp,
        state.config.max_file_bytes,
        Some((
            owner_id,
            vault.map(|vault| vault.vault_id.as_str()).unwrap_or(""),
        )),
    ) {
        Ok(value) => value,
        Err(error) => {
            let _ = tokio::fs::remove_file(&temp).await;
            return Err(ApiError::BadRequest(error.to_string()));
        }
    };
    doc_index::reassign_foreign_identity(
        &state.pool,
        &mut inspected,
        owner_id,
        vault.map(|vault| vault.vault_id.as_str()).unwrap_or(""),
    )
    .await?;
    let binding_path = vaults::import_binding_path(name, &inspected.doc_id);
    let managed = state.config.data_dir.join("managed");
    tokio::fs::create_dir_all(&managed)
        .await
        .map_err(|error| ApiError::Internal(error.into()))?;
    let target = managed.join(format!("{}.pdf", inspected.doc_id));
    let existing = doc_index::get_doc(&state.pool, &inspected.doc_id).await?;
    if let Some(row) = existing {
        if row.owner_id != owner_id {
            return Err(ApiError::Forbidden(
                "document belongs to another user".to_string(),
            ));
        }
        if !replace {
            let _ = tokio::fs::remove_file(&temp).await;
            if let Some(vault) = vault {
                vaults::bind_doc(
                    &state.pool,
                    &vault.vault_id,
                    &row.doc_id,
                    &binding_path,
                    None,
                )
                .await?;
            }
            return Ok(Json(doc_detail(&row)));
        }
        // Single-user multi-device conflicts resolve by time: a local file
        // whose mtime predates the server's last bake/import is stale and must
        // not overwrite the newer server revision. Return the current detail
        // with `superseded: true` so the client can pull instead.
        if stale_replace(modified_ms, row.last_seen_at) {
            let _ = tokio::fs::remove_file(&temp).await;
            if let Some(vault) = vault {
                vaults::bind_doc(
                    &state.pool,
                    &vault.vault_id,
                    &row.doc_id,
                    &binding_path,
                    None,
                )
                .await?;
            }
            tracing::info!(
                doc_id = %row.doc_id,
                incoming_ms = modified_ms.unwrap_or_default(),
                server_ms = row.last_seen_at,
                "superseded stale managed PDF by timestamp"
            );
            return Ok(Json(superseded_detail(&row)));
        }
    }
    if target.exists() {
        tokio::fs::remove_file(&target)
            .await
            .map_err(|error| ApiError::Internal(error.into()))?;
    }
    tokio::fs::rename(&temp, &target)
        .await
        .map_err(|error| ApiError::Internal(error.into()))?;

    let canonical = tokio::fs::canonicalize(&target)
        .await
        .map_err(|error| ApiError::Internal(error.into()))?;
    let inspected = doc_index::InspectedFile {
        path: canonical,
        ..inspected
    };
    let binding = vault.map(|vault| doc_index::DocBinding {
        vault_id: &vault.vault_id,
        path: &binding_path,
        local_hash: None,
    });
    let row = doc_index::upsert_doc_scoped(&state.pool, &inspected, owner_id, binding).await?;
    tracing::info!(
        doc_id = %row.doc_id,
        bytes = size,
        name = name.unwrap_or(""),
        vault_id = vault.map(|vault| vault.vault_id.as_str()).unwrap_or(""),
        "imported managed PDF"
    );
    Ok(Json(doc_detail(&row)))
}

/// Download the current baked PDF, flushing pending CRDT edits first.
pub async fn download(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(doc_id): Path<String>,
) -> Result<Response, ApiError> {
    // Never force a bake here: managed clients poll this endpoint, and a
    // forced bake would bump ink_rev on every download, creating a permanent
    // download -> bake -> download loop.
    let _ = tokio::time::timeout(Duration::from_secs(6), state.hub.flush(&doc_id, false)).await;
    let row = load_owned_doc(&state, &auth.user_id, &doc_id).await?;
    let bytes = tokio::fs::read(&row.path)
        .await
        .map_err(|error| ApiError::NotFound(error.to_string()))?;
    let file_name = std::path::Path::new(&row.path)
        .file_name()
        .and_then(|value| value.to_str())
        .unwrap_or("document.pdf")
        .replace('"', "_");
    let mut response = Response::new(Body::from(bytes));
    *response.status_mut() = StatusCode::OK;
    let headers = response.headers_mut();
    headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/pdf"),
    );
    headers.insert(
        header::CONTENT_DISPOSITION,
        HeaderValue::from_str(&format!("attachment; filename=\"{file_name}\""))
            .unwrap_or_else(|_| HeaderValue::from_static("attachment")),
    );
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    headers.insert(
        "x-ink-rev",
        HeaderValue::from_str(&row.ink_rev.to_string())
            .unwrap_or_else(|_| HeaderValue::from_static("0")),
    );
    Ok(response)
}

pub async fn flush(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(doc_id): Path<String>,
    Query(query): Query<FlushQuery>,
) -> Result<Json<Value>, ApiError> {
    let wait = query.wait.unwrap_or(0) != 0;
    let started = std::time::Instant::now();
    if wait {
        let meta = tokio::time::timeout(Duration::from_secs(6), state.hub.flush(&doc_id, true))
            .await
            .map_err(|_| ApiError::Locked("bake did not finish within 6 s".to_string()))?
            .map_err(|error| ApiError::Conflict(error.to_string()))?;
        return Ok(Json(json!({
            "doc_id": doc_id,
            "ink_rev": meta.ink_rev,
            "pdf_size": meta.pdf_size,
            "waited_ms": started.elapsed().as_millis() as u64,
        })));
    }
    state.hub.trigger_bake(&doc_id);
    let row = load_owned_doc(&state, &auth.user_id, &doc_id).await?;
    Ok(Json(json!({
        "doc_id": doc_id,
        "ink_rev": row.ink_rev,
        "pdf_size": row.byte_size,
        "waited_ms": started.elapsed().as_millis() as u64,
        "queued": true,
    })))
}

pub async fn reindex(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(doc_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let row = load_owned_doc(&state, &auth.user_id, &doc_id).await?;
    let mut inspected =
        doc_index::inspect_file(std::path::Path::new(&row.path), state.config.max_file_bytes)
            .map_err(|error| ApiError::BadRequest(error.to_string()))?;
    // Reindex must keep the existing identity even when the file is pristine
    // and has no embedded doc id.
    inspected.doc_id = row.doc_id.clone();
    let row = doc_index::upsert_doc_scoped(&state.pool, &inspected, &auth.user_id, None).await?;
    state.hub.trigger_bake(&doc_id);
    Ok(Json(doc_detail(&row)))
}

pub async fn strokes(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(doc_id): Path<String>,
    Query(query): Query<StrokesQuery>,
) -> Result<Json<Value>, ApiError> {
    let slot = open_owned_slot(&state, &auth.user_id, &doc_id).await?;
    let (strokes, texts, tombstones) = {
        let doc = slot.doc.read().await;
        (
            crate::crdt::schema::read_live_strokes(&doc),
            crate::crdt::schema::read_live_texts(&doc),
            crate::crdt::schema::read_tombstones(&doc),
        )
    };
    let include_points = query.points.unwrap_or(0) != 0;
    let items: Vec<Value> = strokes
        .iter()
        .map(|stroke| {
            let mut value = json!({
                "id": stroke.id,
                "page": stroke.page,
                "tool": stroke.tool.code(),
                "color": stroke.color_rgba,
                "width": stroke.width_pt,
                "bbox": stroke.bbox,
                "created": stroke.created_ms,
                "author": stroke.author,
                "points": stroke.points.len(),
            });
            if include_points {
                let points: Vec<Value> = stroke
                    .points
                    .iter()
                    .map(|point| json!([point.x, point.y, point.pressure, point.t_ms]))
                    .collect();
                if let Some(object) = value.as_object_mut() {
                    object.insert("point_data".to_string(), Value::Array(points));
                }
            }
            value
        })
        .collect();
    let text_items: Vec<Value> = texts
        .iter()
        .map(|text| {
            json!({
                "id": text.id,
                "page": text.page,
                "x": text.x,
                "y": text.y,
                "width": text.width_pt,
                "font": text.font_size,
                "color": text.color_rgba,
                "text": text.text,
                "created": text.created_ms,
                "author": text.author,
                "rot": text.rotation,
            })
        })
        .collect();
    Ok(Json(json!({
        "doc_id": doc_id,
        "count": items.len(),
        "texts": texts.len(),
        "text_items": text_items,
        "tombstones": tombstones.len(),
        "strokes": items,
    })))
}

/// Append one stroke from a host editor (Obsidian overlay). The server inserts
/// it into the authoritative yrs document, broadcasts the update to connected
/// clients, and schedules the normal debounced PDF bake.
pub async fn add_stroke(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(doc_id): Path<String>,
    Json(body): Json<StrokeInput>,
) -> Result<Json<Value>, ApiError> {
    let row = load_owned_doc(&state, &auth.user_id, &doc_id).await?;
    if body.page == 0 || body.page as i64 > row.page_count {
        return Err(ApiError::BadRequest(format!(
            "page {} is out of range (document has {} pages)",
            body.page, row.page_count
        )));
    }
    if body.points.len() < 2 {
        return Err(ApiError::BadRequest(
            "a stroke needs at least 2 points".to_string(),
        ));
    }
    if body.points.len() > 8192 {
        return Err(ApiError::BadRequest(
            "a stroke cannot exceed 8192 points".to_string(),
        ));
    }
    let mut points = Vec::with_capacity(body.points.len());
    let (mut min_x, mut min_y) = (f32::INFINITY, f32::INFINITY);
    let (mut max_x, mut max_y) = (f32::NEG_INFINITY, f32::NEG_INFINITY);
    for (index, point) in body.points.iter().enumerate() {
        let [x, y, pressure, t_ms] = *point;
        if !x.is_finite() || !y.is_finite() {
            return Err(ApiError::BadRequest(format!(
                "stroke point {index} has a non-finite coordinate"
            )));
        }
        let x = x as f32;
        let y = y as f32;
        let pressure = pressure.clamp(0.0, 1.0) as f32;
        let t_ms = t_ms.clamp(0.0, u16::MAX as f64) as u32;
        min_x = min_x.min(x);
        min_y = min_y.min(y);
        max_x = max_x.max(x);
        max_y = max_y.max(y);
        points.push(InkPoint::new(x, y, pressure, t_ms));
    }
    let width = body.width.unwrap_or(2.2).clamp(0.1, 64.0);
    let tool = Tool::from_code(body.tool.unwrap_or(0));
    let color = body.color.unwrap_or(0x111827FF);
    let author = body
        .author
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or("obsidian")
        .chars()
        .take(64)
        .collect::<String>();
    let stroke = StrokeRecord {
        id: body
            .id
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty() && value.len() <= 96)
            .map(str::to_string)
            .unwrap_or_else(|| uuid::Uuid::now_v7().to_string()),
        page: body.page,
        tool,
        color_rgba: color,
        width_pt: width,
        points,
        bbox: [min_x, min_y, max_x, max_y],
        created_ms: now_ms(),
        author,
    };
    let stroke_id = stroke.id.clone();
    let slot = open_doc_slot(&state, &row).await?;
    apply_and_publish(&state, &slot, &doc_id, |doc| {
        crate::crdt::schema::insert_stroke(doc, &stroke);
        Ok(())
    })
    .await?;
    let meta = slot.meta.read().await.clone();
    Ok(Json(json!({
        "doc_id": doc_id,
        "stroke_id": stroke_id,
        "page": body.page,
        "ink_rev": meta.ink_rev,
        "queued": true,
    })))
}

/// Tombstone one stroke (source eraser in the host editor).
pub async fn delete_stroke(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path((doc_id, stroke_id)): Path<(String, String)>,
) -> Result<Json<Value>, ApiError> {
    let slot = open_owned_slot(&state, &auth.user_id, &doc_id).await?;
    apply_and_publish(&state, &slot, &doc_id, |doc| {
        crate::crdt::schema::mark_tombstone(doc, &stroke_id);
        Ok(())
    })
    .await?;
    Ok(Json(json!({
        "doc_id": doc_id,
        "stroke_id": stroke_id,
        "deleted": true,
        "queued": true,
    })))
}

/// Undo a tombstone (source undo in the host editor).
pub async fn restore_stroke(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path((doc_id, stroke_id)): Path<(String, String)>,
) -> Result<Json<Value>, ApiError> {
    let slot = open_owned_slot(&state, &auth.user_id, &doc_id).await?;
    apply_and_publish(&state, &slot, &doc_id, |doc| {
        crate::crdt::schema::clear_tombstone(doc, &stroke_id);
        Ok(())
    })
    .await?;
    Ok(Json(json!({
        "doc_id": doc_id,
        "stroke_id": stroke_id,
        "restored": true,
        "queued": true,
    })))
}

/// Export the editable CRDT state so a client can keep an offline replica.
pub async fn state(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(doc_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let slot = open_owned_slot(&state, &auth.user_id, &doc_id).await?;
    let (full_state, state_vector) = {
        let doc = slot.doc.read().await;
        (
            crate::crdt::schema::encode_full_state(&doc),
            crate::crdt::schema::state_vector(&doc),
        )
    };
    let meta = slot.meta.read().await;
    Ok(Json(json!({
        "doc_id": doc_id,
        "format": "yjs-update-v1",
        "state": BASE64.encode(full_state),
        "state_vector": BASE64.encode(state_vector),
        "epoch": meta.epoch,
        "ink_rev": meta.ink_rev,
        "page_count": meta.page_count,
        "pdf_size": meta.pdf_size,
        "status": meta.status,
    })))
}

/// Merge a local Yjs update (for example one produced offline by the plugin).
pub async fn apply_state(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(doc_id): Path<String>,
    Json(body): Json<StateUpdate>,
) -> Result<Json<Value>, ApiError> {
    let slot = open_owned_slot(&state, &auth.user_id, &doc_id).await?;
    if body.update.trim().is_empty() {
        return Err(ApiError::BadRequest("update is empty".to_string()));
    }
    if body.update.len() > 64 * 1024 * 1024 {
        return Err(ApiError::BadRequest("update is too large".to_string()));
    }
    let bytes = BASE64
        .decode(body.update.trim())
        .map_err(|error| ApiError::BadRequest(format!("invalid base64 update: {error}")))?;
    slot.apply_update(&bytes)
        .await
        .map_err(ApiError::Conflict)?;
    state.hub.trigger_bake(&doc_id);
    let state_vector = {
        let doc = slot.doc.read().await;
        crate::crdt::schema::state_vector(&doc)
    };
    Ok(Json(json!({
        "doc_id": doc_id,
        "ok": true,
        "state_vector": BASE64.encode(state_vector),
        "queued_bake": true,
    })))
}

pub async fn scan(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    headers: HeaderMap,
) -> Result<Json<Value>, ApiError> {
    let vault = super::vaults::resolve_optional(&state, &auth.user_id, &headers).await?;
    let report = if let Some(vault) = vault {
        vaults::scan(
            &state.pool,
            &auth.user_id,
            &vault,
            state.config.max_file_bytes,
        )
        .await
    } else {
        if !auth.is_admin() {
            return Err(ApiError::Forbidden(
                "vault header required for non-admin scans".to_string(),
            ));
        }
        doc_index::scan_roots(
            &state.pool,
            &state.config.watch_roots,
            state.config.max_file_bytes,
            &auth.user_id,
        )
        .await
    };
    Ok(Json(
        serde_json::to_value(report).unwrap_or_else(|_| json!({})),
    ))
}

fn doc_detail(row: &DocRow) -> Value {
    json!(DocDetail::from(row))
}

/// Doc detail returned when a stale replace lost the timestamp comparison.
fn superseded_detail(row: &DocRow) -> Value {
    let mut value = doc_detail(row);
    if let Some(object) = value.as_object_mut() {
        object.insert("superseded".to_string(), Value::Bool(true));
        object.insert("server_updated_at".to_string(), json!(row.last_seen_at));
    }
    value
}

/// Single-user LWW: a replace candidate older than the server revision wins
/// nothing and is rejected (beyond the small clock-skew tolerance).
fn stale_replace(incoming_ms: Option<i64>, server_updated_at: i64) -> bool {
    incoming_ms.is_some_and(|incoming| incoming.saturating_add(LWW_GRACE_MS) < server_updated_at)
}

#[cfg(test)]
mod path_tests {
    use super::same_host_path;

    #[test]
    fn compares_windows_paths_without_verbatim_prefix() {
        let bs = char::from(92);
        let verbatim = format!("{bs}{bs}?{bs}D:{bs}Projects{bs}vault{bs}a.pdf");
        assert!(same_host_path(&verbatim, "D:/Projects/vault/a.pdf"));
        assert!(same_host_path(
            "D:/Projects/vault/a.pdf",
            "d:/projects/VAULT/A.PDF"
        ));
        assert!(!same_host_path(
            "D:/Projects/vault/a.pdf",
            "D:/Projects/other/a.pdf"
        ));
    }

    #[test]
    fn stale_replace_uses_timestamp_with_grace() {
        use super::stale_replace;
        assert!(stale_replace(Some(1_000), 10_000));
        assert!(!stale_replace(Some(9_000), 10_000));
        // Within the grace window the incoming copy still wins.
        assert!(!stale_replace(Some(9_500), 10_000));
        // No timestamp keeps the legacy replace path.
        assert!(!stale_replace(None, 10_000));
    }
}

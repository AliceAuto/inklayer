use crate::doc_index::{self, DocRow};
use crate::error::ApiError;
use crate::pdf::geometry::{extract_pages, page_box_sig};
use crate::state::AppState;
use axum::body::Body;
use axum::extract::{Path, Query, State};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::Response;
use axum::Json;
use futures_util::StreamExt;
use lopdf::Document;
use serde::Deserialize;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::AsyncWriteExt;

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

#[derive(Debug, Deserialize)]
pub struct ImportQuery {
    /// Original filename, currently advisory; the managed file is named by doc_id.
    pub name: Option<String>,
    /// Replace an existing managed PDF with the same doc_id (external revision).
    pub replace: Option<u8>,
}

pub async fn list(
    State(state): State<Arc<AppState>>,
    Query(query): Query<ListQuery>,
) -> Result<Json<Value>, ApiError> {
    let limit = query.limit.unwrap_or(50).clamp(1, 200);
    let offset = query.offset.unwrap_or(0).max(0);
    let rows = doc_index::list_docs(&state.pool, query.q.as_deref(), limit, offset).await?;
    let docs: Vec<Value> = rows.iter().map(doc_summary).collect();
    Ok(Json(
        json!({ "docs": docs, "limit": limit, "offset": offset }),
    ))
}

pub async fn get(
    State(state): State<Arc<AppState>>,
    Path(doc_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let row = load_row(&state, &doc_id).await?;
    Ok(Json(doc_detail(&row)))
}

pub async fn manifest(
    State(state): State<Arc<AppState>>,
    Path(doc_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let row = load_row(&state, &doc_id).await?;
    let cached_pages = crate::doc_index::pages_for_doc(&state.pool, &doc_id).await?;
    if !cached_pages.is_empty() && cached_pages.len() as i64 == row.page_count {
        let pages_json: Vec<Value> = cached_pages
            .iter()
            .map(|page| {
                let (display_w, display_h) = page.display_size();
                json!({
                    "index": page.index,
                    "width": page.width(),
                    "height": page.height(),
                    "display_width": display_w,
                    "display_height": display_h,
                    "cropbox": page.crop,
                    "rotation": page.rotation,
                    "object_id": "",
                })
            })
            .collect();
        return Ok(Json(json!({
            "doc_id": row.doc_id,
            "path": row.path,
            "page_count": cached_pages.len(),
            "pages": pages_json,
            "page_box_sig": row.page_box_sig,
            "content_hash": row.current_hash,
            "epoch": row.epoch,
            "ink_rev": row.ink_rev,
            "pdf_size": row.byte_size,
            "status": row.status,
        })));
    }
    let path = PathBuf::from(&row.path);
    let file = path.clone();
    let pool = state.pool.clone();
    let manifest = tokio::task::spawn_blocking(
        move || -> Result<(Value, Vec<crate::pdf::geometry::PageBox>), ApiError> {
            let bytes = std::fs::read(&file).map_err(ApiError::from)?;
            let doc = Document::load_mem(&bytes)
                .map_err(|error| ApiError::BadRequest(format!("pdf parse failed: {error}")))?;
            let pages = extract_pages(&doc)
                .map_err(|error| ApiError::BadRequest(format!("page geometry failed: {error}")))?;
            let pages_json: Vec<Value> = pages
                .iter()
                .map(|page| {
                    let (display_w, display_h) = page.display_size();
                    json!({
                        "index": page.index,
                        "width": page.width(),
                        "height": page.height(),
                        "display_width": display_w,
                        "display_height": display_h,
                        "cropbox": page.crop,
                        "rotation": page.rotation,
                        "object_id": page.object_id.0,
                    })
                })
                .collect();
            Ok((
                json!({
                    "doc_id": row.doc_id,
                    "path": row.path,
                    "page_count": pages.len(),
                    "pages": pages_json,
                    "page_box_sig": page_box_sig(&pages),
                    "content_hash": row.current_hash,
                    "epoch": row.epoch,
                    "ink_rev": row.ink_rev,
                    "pdf_size": bytes.len(),
                    "status": row.status,
                }),
                pages,
            ))
        },
    )
    .await
    .map_err(|error| ApiError::Internal(error.into()))??;
    let (manifest, pages) = manifest;
    let _ = crate::doc_index::replace_pages(&pool, &doc_id, &pages).await;
    Ok(Json(manifest))
}

pub async fn path(
    State(state): State<Arc<AppState>>,
    Path(doc_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let row = load_row(&state, &doc_id).await?;
    let exists = std::path::Path::new(&row.path).exists();
    Ok(Json(json!({
        "doc_id": row.doc_id,
        "path": row.path,
        "exists": exists,
        "status": row.status,
    })))
}

pub async fn by_path(
    State(state): State<Arc<AppState>>,
    Query(query): Query<PathQuery>,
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
    if let Some(row) = doc_index::get_doc_by_path(&state.pool, &canonical).await? {
        return Ok(Json(doc_detail(&row)));
    }
    let inspected = doc_index::inspect_file(&canonical, state.config.max_file_bytes)
        .map_err(|error| ApiError::BadRequest(error.to_string()))?;
    let row = doc_index::upsert_doc(&state.pool, &inspected).await?;
    Ok(Json(doc_detail(&row)))
}

/// Import a PDF into server-managed storage.
///
/// The uploaded bytes live under `INKLAYER_DATA_DIR/managed/<doc_id>.pdf`, so
/// the server no longer needs filesystem access to the original vault path.
/// This is the OneNote-style managed-copy counterpart to `by-path`.
pub async fn import(
    State(state): State<Arc<AppState>>,
    Query(query): Query<ImportQuery>,
    headers: HeaderMap,
    body: Body,
) -> Result<Json<Value>, ApiError> {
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
    )
    .await
}

/// Finalize an uploaded temp file into managed storage and return doc detail.
pub(crate) async fn finalize_import(
    state: &Arc<AppState>,
    temp: PathBuf,
    name: Option<&str>,
    replace: bool,
) -> Result<Json<Value>, ApiError> {
    let size = tokio::fs::metadata(&temp)
        .await
        .map(|meta| meta.len())
        .unwrap_or(0);
    let inspected = match doc_index::inspect_file(&temp, state.config.max_file_bytes) {
        Ok(value) => value,
        Err(error) => {
            let _ = tokio::fs::remove_file(&temp).await;
            return Err(ApiError::BadRequest(error.to_string()));
        }
    };
    let managed = state.config.data_dir.join("managed");
    tokio::fs::create_dir_all(&managed)
        .await
        .map_err(|error| ApiError::Internal(error.into()))?;
    let target = managed.join(format!("{}.pdf", inspected.doc_id));
    let existing = doc_index::get_doc(&state.pool, &inspected.doc_id).await?;
    if let Some(row) = existing {
        if !replace {
            let _ = tokio::fs::remove_file(&temp).await;
            return Ok(Json(doc_detail(&row)));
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
    let row = doc_index::upsert_doc(&state.pool, &inspected).await?;
    tracing::info!(
        doc_id = %row.doc_id,
        bytes = size,
        name = name.unwrap_or(""),
        "imported managed PDF"
    );
    Ok(Json(doc_detail(&row)))
}

/// Download the current baked PDF, flushing pending CRDT edits first.
pub async fn download(
    State(state): State<Arc<AppState>>,
    Path(doc_id): Path<String>,
) -> Result<Response, ApiError> {
    let _ = tokio::time::timeout(Duration::from_secs(6), state.hub.flush(&doc_id, true)).await;
    let row = load_row(&state, &doc_id).await?;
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
    let row = load_row(&state, &doc_id).await?;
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
    Path(doc_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let row = load_row(&state, &doc_id).await?;
    let inspected =
        doc_index::inspect_file(std::path::Path::new(&row.path), state.config.max_file_bytes)
            .map_err(|error| ApiError::BadRequest(error.to_string()))?;
    let row = doc_index::upsert_doc(&state.pool, &inspected).await?;
    state.hub.trigger_bake(&doc_id);
    Ok(Json(doc_detail(&row)))
}

pub async fn strokes(
    State(state): State<Arc<AppState>>,
    Path(doc_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let slot = state
        .hub
        .open_doc(&doc_id)
        .await
        .map_err(|error| ApiError::NotFound(error.to_string()))?;
    let (strokes, texts, tombstones) = {
        let doc = slot.doc.read().await;
        (
            crate::crdt::schema::read_live_strokes(&doc),
            crate::crdt::schema::read_live_texts(&doc),
            crate::crdt::schema::read_tombstones(&doc),
        )
    };
    let items: Vec<Value> = strokes
        .iter()
        .map(|stroke| {
            json!({
                "id": stroke.id,
                "page": stroke.page,
                "tool": stroke.tool.code(),
                "color": stroke.color_rgba,
                "width": stroke.width_pt,
                "bbox": stroke.bbox,
                "created": stroke.created_ms,
                "author": stroke.author,
                "points": stroke.points.len(),
            })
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

pub async fn scan(State(state): State<Arc<AppState>>) -> Result<Json<Value>, ApiError> {
    let report = doc_index::scan_roots(
        &state.pool,
        &state.config.watch_roots,
        state.config.max_file_bytes,
    )
    .await;
    Ok(Json(
        serde_json::to_value(report).unwrap_or_else(|_| json!({})),
    ))
}

async fn load_row(state: &Arc<AppState>, doc_id: &str) -> Result<DocRow, ApiError> {
    doc_index::get_doc(&state.pool, doc_id)
        .await?
        .ok_or_else(|| ApiError::NotFound(format!("doc {doc_id} not indexed")))
}

fn doc_summary(row: &DocRow) -> Value {
    json!({
        "doc_id": row.doc_id,
        "path": row.path,
        "byte_size": row.byte_size,
        "page_count": row.page_count,
        "epoch": row.epoch,
        "ink_rev": row.ink_rev,
        "status": row.status,
        "last_seen_at": row.last_seen_at,
    })
}

fn doc_detail(row: &DocRow) -> Value {
    json!({
        "doc_id": row.doc_id,
        "path": row.path,
        "byte_size": row.byte_size,
        "page_count": row.page_count,
        "epoch": row.epoch,
        "ink_rev": row.ink_rev,
        "status": row.status,
        "page_box_sig": row.page_box_sig,
        "quarantined_reason": row.quarantined_reason,
        "created_at": row.created_at,
        "last_seen_at": row.last_seen_at,
        "replicas": [],
    })
}

use crate::doc_index::{self, DocRow};
use crate::error::ApiError;
use crate::pdf::geometry::{extract_pages, page_box_sig};
use crate::state::AppState;
use axum::extract::{Path, Query, State};
use axum::Json;
use lopdf::Document;
use serde::Deserialize;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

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
    let path = PathBuf::from(&row.path);
    let file = path.clone();
    let manifest = tokio::task::spawn_blocking(move || -> Result<Value, ApiError> {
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
        Ok(json!({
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
        }))
    })
    .await
    .map_err(|error| ApiError::Internal(error.into()))??;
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

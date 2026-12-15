//! Resumable chunked uploads for managed PDFs.
//!
//! Large PDFs should not be buffered as one request body. A client creates an
//! upload, appends bounded chunks at explicit offsets, then completes it. The
//! state is in memory for the duration of one upload; a server restart simply
//! makes the client start a new upload.

use crate::error::ApiError;
use crate::state::AppState;
use axum::body::Bytes;
use axum::extract::{Path, Query, State};
use axum::Json;
use dashmap::DashMap;
use serde::Deserialize;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};
use tokio::io::AsyncWriteExt;
use tokio::sync::Mutex;

pub const CHUNK_SIZE: usize = 4 * 1024 * 1024;
pub const MAX_CHUNK_BYTES: usize = 16 * 1024 * 1024;
const UPLOAD_TTL: Duration = Duration::from_secs(3600);

struct UploadState {
    name: Option<String>,
    temp: PathBuf,
    total: u64,
    received: u64,
    replace: bool,
    created: Instant,
}

type UploadMap = DashMap<String, Arc<Mutex<UploadState>>>;

fn uploads() -> &'static UploadMap {
    static UPLOADS: OnceLock<UploadMap> = OnceLock::new();
    UPLOADS.get_or_init(DashMap::new)
}

#[derive(Debug, Deserialize)]
pub struct InitUpload {
    pub name: Option<String>,
    pub total_bytes: u64,
    pub replace: Option<bool>,
}

#[derive(Debug, Deserialize)]
pub struct OffsetQuery {
    pub offset: u64,
}

pub async fn init(
    State(state): State<Arc<AppState>>,
    Json(body): Json<InitUpload>,
) -> Result<Json<Value>, ApiError> {
    if body.total_bytes == 0 {
        return Err(ApiError::BadRequest(
            "total_bytes must be positive".to_string(),
        ));
    }
    if body.total_bytes > state.config.max_file_bytes {
        return Err(ApiError::BadRequest(format!(
            "upload exceeds max_file_bytes ({})",
            state.config.max_file_bytes
        )));
    }
    cleanup_expired().await;
    let uploads_dir = state.config.data_dir.join("uploads");
    tokio::fs::create_dir_all(&uploads_dir)
        .await
        .map_err(|error| ApiError::Internal(error.into()))?;
    let id = uuid::Uuid::new_v4().to_string();
    let temp = uploads_dir.join(format!("{id}.part"));
    tokio::fs::File::create(&temp)
        .await
        .map_err(|error| ApiError::Internal(error.into()))?;
    uploads().insert(
        id.clone(),
        Arc::new(Mutex::new(UploadState {
            name: body.name,
            temp,
            total: body.total_bytes,
            received: 0,
            replace: body.replace.unwrap_or(false),
            created: Instant::now(),
        })),
    );
    Ok(Json(json!({
        "upload_id": id,
        "chunk_size": CHUNK_SIZE,
        "received": 0,
        "total_bytes": body.total_bytes,
    })))
}

pub async fn status(Path(upload_id): Path<String>) -> Result<Json<Value>, ApiError> {
    let entry = uploads()
        .get(&upload_id)
        .map(|entry| entry.value().clone())
        .ok_or_else(|| ApiError::NotFound(format!("upload {upload_id} not found")))?;
    let state = entry.lock().await;
    Ok(Json(json!({
        "upload_id": upload_id,
        "received": state.received,
        "total_bytes": state.total,
        "chunk_size": CHUNK_SIZE,
    })))
}

pub async fn append(
    Path(upload_id): Path<String>,
    Query(query): Query<OffsetQuery>,
    body: Bytes,
) -> Result<Json<Value>, ApiError> {
    if body.is_empty() {
        return Err(ApiError::BadRequest("empty chunk".to_string()));
    }
    if body.len() > MAX_CHUNK_BYTES {
        return Err(ApiError::BadRequest("chunk too large".to_string()));
    }
    let entry = uploads()
        .get(&upload_id)
        .map(|entry| entry.value().clone())
        .ok_or_else(|| ApiError::NotFound(format!("upload {upload_id} not found")))?;
    let mut state = entry.lock().await;
    if query.offset != state.received {
        return Err(ApiError::Conflict(format!(
            "offset mismatch: expected {}, received {}",
            state.received, query.offset
        )));
    }
    let next = state
        .received
        .checked_add(body.len() as u64)
        .ok_or_else(|| ApiError::BadRequest("upload size overflow".to_string()))?;
    if next > state.total {
        return Err(ApiError::BadRequest(
            "chunk exceeds declared total_bytes".to_string(),
        ));
    }
    if query.offset == 0 && body.len() >= 5 && !body.starts_with(b"%PDF-") {
        return Err(ApiError::BadRequest(
            "uploaded bytes are not a PDF".to_string(),
        ));
    }
    let mut file = tokio::fs::OpenOptions::new()
        .append(true)
        .open(&state.temp)
        .await
        .map_err(|error| ApiError::Internal(error.into()))?;
    file.write_all(&body)
        .await
        .map_err(|error| ApiError::Internal(error.into()))?;
    file.flush()
        .await
        .map_err(|error| ApiError::Internal(error.into()))?;
    state.received = next;
    Ok(Json(json!({
        "upload_id": upload_id,
        "received": state.received,
        "total_bytes": state.total,
    })))
}

pub async fn complete(
    State(state): State<Arc<AppState>>,
    Path(upload_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let entry = uploads()
        .remove(&upload_id)
        .map(|(_, entry)| entry)
        .ok_or_else(|| ApiError::NotFound(format!("upload {upload_id} not found")))?;
    let (name, temp, total, received, replace) = {
        let guard = entry.lock().await;
        (
            guard.name.clone(),
            guard.temp.clone(),
            guard.total,
            guard.received,
            guard.replace,
        )
    };
    if received != total {
        let _ = tokio::fs::remove_file(&temp).await;
        return Err(ApiError::BadRequest(format!(
            "upload incomplete: received {received} of {total}"
        )));
    }
    match super::docs::finalize_import(&state, temp.clone(), name.as_deref(), replace).await {
        Ok(result) => Ok(result),
        Err(error) => {
            let _ = tokio::fs::remove_file(&temp).await;
            Err(error)
        }
    }
}

pub async fn abort(Path(upload_id): Path<String>) -> Result<Json<Value>, ApiError> {
    let entry = uploads()
        .remove(&upload_id)
        .map(|(_, entry)| entry)
        .ok_or_else(|| ApiError::NotFound(format!("upload {upload_id} not found")))?;
    let temp = entry.lock().await.temp.clone();
    let _ = tokio::fs::remove_file(&temp).await;
    Ok(Json(json!({ "upload_id": upload_id, "aborted": true })))
}

async fn cleanup_expired() {
    let now = Instant::now();
    let expired: Vec<(String, PathBuf)> = uploads()
        .iter()
        .filter_map(|entry| {
            entry
                .value()
                .try_lock()
                .ok()
                .filter(|state| now.duration_since(state.created) > UPLOAD_TTL)
                .map(|state| (entry.key().clone(), state.temp.clone()))
        })
        .collect();
    for (id, temp) in expired {
        uploads().remove(&id);
        let _ = tokio::fs::remove_file(&temp).await;
    }
}

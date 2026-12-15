//! Minimal explicit edit-session HTTP API.
//!
//! The session is a lease/presence handle, not a document lock. It exists so a
//! client can confirm that `EDIT_END(flush=true)` actually baked the final
//! strokes and saved a CRDT snapshot.

use crate::auth::AuthUser;
use crate::crdt::schema;
use crate::error::ApiError;
use crate::state::AppState;
use axum::extract::{Extension, Path, Query, State};
use axum::Json;
use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine as _;
use serde::Deserialize;
use serde_json::{json, Value};
use std::sync::Arc;

use super::common::{map_hub_error, normalize_doc_id};

#[derive(Debug, Deserialize, Default)]
pub struct CreateSessionRequest {
    #[serde(default)]
    pub client_id: Option<String>,
}

#[derive(Debug, Deserialize, Default)]
pub struct EndSessionQuery {
    #[serde(default)]
    pub flush: Option<u8>,
}

fn normalize_client_id(raw: Option<&str>) -> String {
    raw.unwrap_or("unknown")
        .trim()
        .chars()
        .filter(|ch| !ch.is_control())
        .take(120)
        .collect::<String>()
}

pub async fn create(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(doc_id): Path<String>,
    Json(request): Json<CreateSessionRequest>,
) -> Result<Json<Value>, ApiError> {
    let doc_id = normalize_doc_id(&doc_id)?;
    if !state.doc_owned(&auth.user_id, &doc_id).await {
        return Err(ApiError::NotFound(format!("doc {doc_id} not indexed")));
    }
    let slot = state.hub.open_doc(&doc_id).await.map_err(map_hub_error)?;
    let client_id = normalize_client_id(request.client_id.as_deref());
    let session = state.sessions.create(&doc_id, &client_id);
    let (epoch, ink_rev) = {
        let meta = slot.meta.read().await;
        (meta.epoch, meta.ink_rev)
    };
    let state_vector = {
        let doc = slot.doc.read().await;
        BASE64.encode(schema::state_vector(&doc))
    };
    tracing::info!(
        %doc_id,
        session_id = %session.session_id,
        client = %client_id,
        "edit session opened"
    );
    Ok(Json(json!({
        "session_id": session.session_id,
        "doc_id": doc_id,
        "client_id": client_id,
        "epoch": epoch,
        "ink_rev": ink_rev,
        "state_vector": state_vector,
        "lease_ms": crate::sessions::SESSION_TTL.as_millis() as u64,
    })))
}

pub async fn list(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(doc_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let doc_id = normalize_doc_id(&doc_id)?;
    if !state.doc_owned(&auth.user_id, &doc_id).await {
        return Err(ApiError::NotFound(format!("doc {doc_id} not indexed")));
    }
    let sessions = state
        .sessions
        .for_doc(&doc_id, crate::sessions::SESSION_TTL)
        .into_iter()
        .map(|session| {
            json!({
                "session_id": session.session_id,
                "client_id": session.client_id,
                "created_ms": session.created_ms,
            })
        })
        .collect::<Vec<_>>();
    Ok(Json(json!({ "sessions": sessions })))
}

pub async fn heartbeat(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(session_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let session = state
        .sessions
        .touch(&session_id)
        .ok_or_else(|| ApiError::NotFound("edit session is missing or expired".to_string()))?;
    if !state.doc_owned(&auth.user_id, &session.doc_id).await {
        return Err(ApiError::NotFound(
            "edit session is missing or expired".to_string(),
        ));
    }
    Ok(Json(json!({
        "session_id": session.session_id,
        "doc_id": session.doc_id,
        "ok": true,
        "lease_ms": crate::sessions::SESSION_TTL.as_millis() as u64,
    })))
}

pub async fn end(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(session_id): Path<String>,
    Query(query): Query<EndSessionQuery>,
) -> Result<Json<Value>, ApiError> {
    let session = state
        .sessions
        .get(&session_id)
        .ok_or_else(|| ApiError::NotFound("edit session is missing or expired".to_string()))?;
    if !state.doc_owned(&auth.user_id, &session.doc_id).await {
        return Err(ApiError::NotFound(
            "edit session is missing or expired".to_string(),
        ));
    }
    let flush = query.flush.unwrap_or(1) != 0;
    let meta = if flush {
        Some(
            state
                .hub
                .flush(&session.doc_id, true)
                .await
                .map_err(map_hub_error)?,
        )
    } else {
        None
    };
    state.sessions.remove(&session_id);
    tracing::info!(
        session_id = %session_id,
        doc_id = %session.doc_id,
        flush,
        ink_rev = meta.as_ref().map(|value| value.ink_rev),
        "edit session ended"
    );
    Ok(Json(json!({
        "session_id": session_id,
        "doc_id": session.doc_id,
        "flushed": flush,
        "epoch": meta.as_ref().map(|value| value.epoch),
        "ink_rev": meta.as_ref().map(|value| value.ink_rev),
    })))
}

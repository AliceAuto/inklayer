use crate::error::ApiError;
use crate::state::AppState;
use axum::extract::State;
use axum::Json;
use serde_json::{json, Value};
use std::sync::Arc;

pub async fn health(State(state): State<Arc<AppState>>) -> Result<Json<Value>, ApiError> {
    let (doc_count,): (i64,) = sqlx::query_as("SELECT COUNT(*) FROM docs")
        .fetch_one(&state.pool)
        .await?;
    let (quarantined,): (i64,) =
        sqlx::query_as("SELECT COUNT(*) FROM docs WHERE status = 'quarantined'")
            .fetch_one(&state.pool)
            .await?;
    Ok(Json(json!({
        "status": "ok",
        "version": state.config.server_version,
        "docs": doc_count,
        "quarantined": quarantined,
        "active_docs": state.hub.docs().len(),
        "render_available": state.render.is_available(),
        "uptime_ms": state.started_at.elapsed().as_millis() as u64,
        "watch_roots": state.config.watch_roots.iter().map(|p| p.display().to_string()).collect::<Vec<_>>(),
    })))
}

//! Vault registry endpoint. The plugin registers its stable `vault_id` once and
//! sends it as `X-InkLayer-Vault` on every request; document listings and
//! imports are scoped to that binding.

use crate::auth::AuthUser;
use crate::error::ApiError;
use crate::state::AppState;
use crate::vaults::{self, RegisterVault, VaultRow};
use axum::extract::{Extension, Path, State};
use axum::http::HeaderMap;
use axum::Json;
use serde_json::{json, Value};
use std::sync::Arc;

/// Resolve the optional vault header for a document request.
pub async fn resolve_optional(
    state: &Arc<AppState>,
    user_id: &str,
    headers: &HeaderMap,
) -> Result<Option<VaultRow>, ApiError> {
    let Some(raw) = headers.get(vaults::VAULT_HEADER) else {
        return Ok(None);
    };
    let raw = raw
        .to_str()
        .map_err(|_| ApiError::BadRequest("invalid vault header".to_string()))?;
    let vault_id = vaults::normalize_vault_id(raw)
        .ok_or_else(|| ApiError::BadRequest("invalid vault id".to_string()))?;
    let row = vaults::get(&state.pool, user_id, &vault_id)
        .await?
        .ok_or_else(|| {
            ApiError::NotFound(format!(
                "vault {vault_id} is not registered for this server"
            ))
        })?;
    Ok(Some(row))
}

pub async fn list(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
) -> Result<Json<Value>, ApiError> {
    let rows = vaults::list(&state.pool, &auth.user_id).await?;
    let display_name = vaults::get_user(&state.pool, &auth.user_id)
        .await?
        .map(|user| user.display_name)
        .unwrap_or_default();
    Ok(Json(json!({
        "owner_id": &auth.user_id,
        "owner_name": display_name,
        "vaults": rows,
    })))
}

pub async fn register(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Json(body): Json<RegisterVault>,
) -> Result<Json<Value>, ApiError> {
    let vault_id = vaults::normalize_vault_id(&body.vault_id)
        .ok_or_else(|| ApiError::BadRequest("invalid vault id".to_string()))?;
    let name = vaults::normalize_name(&body.name);
    let root = vaults::normalize_root(body.root.as_deref());
    let row = vaults::register(
        &state.pool,
        &auth.user_id,
        &vault_id,
        &name,
        root.as_deref(),
    )
    .await?
    .ok_or_else(|| ApiError::Conflict(format!("vault {vault_id} is owned by another user")))?;
    tracing::info!(
        vault_id = %row.vault_id,
        name = %row.name,
        root = row.root.as_deref().unwrap_or(""),
        "registered vault"
    );
    Ok(Json(json!({
        "vault": row,
        "owner_id": &auth.user_id,
    })))
}

pub async fn get(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(vault_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let vault_id = vaults::normalize_vault_id(&vault_id)
        .ok_or_else(|| ApiError::BadRequest("invalid vault id".to_string()))?;
    let row = vaults::get(&state.pool, &auth.user_id, &vault_id)
        .await?
        .ok_or_else(|| ApiError::NotFound(format!("vault {vault_id} not found")))?;
    let (doc_count,): (i64,) =
        sqlx::query_as("SELECT COUNT(*) FROM vault_docs WHERE vault_id = ?1")
            .bind(&vault_id)
            .fetch_one(&state.pool)
            .await?;
    Ok(Json(json!({
        "vault": row,
        "doc_count": doc_count,
    })))
}

pub async fn scan(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Path(vault_id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let vault_id = vaults::normalize_vault_id(&vault_id)
        .ok_or_else(|| ApiError::BadRequest("invalid vault id".to_string()))?;
    let vault = vaults::get(&state.pool, &auth.user_id, &vault_id)
        .await?
        .ok_or_else(|| ApiError::NotFound(format!("vault {vault_id} not found")))?;
    let report = vaults::scan(
        &state.pool,
        &auth.user_id,
        &vault,
        state.config.max_file_bytes,
    )
    .await;
    Ok(Json(
        serde_json::to_value(report).unwrap_or_else(|_| json!({})),
    ))
}

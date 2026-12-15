//! Admin-only user provisioning.
//!
//! The bootstrap admin comes from `INKLAYER_TOKEN`; additional users are created
//! here and then register their own vaults under their own token. Every
//! document/vault query is scoped by the authenticated `user_id`.

use crate::auth::AuthUser;
use crate::error::ApiError;
use crate::state::AppState;
use crate::vaults;
use axum::extract::{Extension, State};
use axum::Json;
use serde::Deserialize;
use serde_json::{json, Value};
use std::sync::Arc;

#[derive(Debug, Deserialize)]
pub struct CreateUser {
    pub user_id: String,
    pub display_name: Option<String>,
    pub token: String,
    pub role: Option<String>,
}

fn require_admin(auth: &AuthUser) -> Result<(), ApiError> {
    if auth.is_admin() {
        Ok(())
    } else {
        Err(ApiError::Forbidden(
            "administrator role required".to_string(),
        ))
    }
}

pub async fn list(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
) -> Result<Json<Value>, ApiError> {
    require_admin(&auth)?;
    let users = vaults::list_users(&state.pool).await?;
    Ok(Json(json!({ "users": users })))
}

pub async fn create(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Json(body): Json<CreateUser>,
) -> Result<Json<Value>, ApiError> {
    require_admin(&auth)?;
    let user_id = vaults::normalize_user_id(&body.user_id)
        .ok_or_else(|| ApiError::BadRequest("invalid user id".to_string()))?;
    let name = body
        .display_name
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or(&user_id)
        .chars()
        .take(128)
        .collect::<String>();
    let token = body.token.trim();
    if !(16..=512).contains(&token.len()) {
        return Err(ApiError::BadRequest(
            "token must be 16..=512 characters".to_string(),
        ));
    }
    if token.chars().any(char::is_control) {
        return Err(ApiError::BadRequest(
            "token must not contain control characters".to_string(),
        ));
    }
    if crate::state::token_eq(&state.config.token, token) {
        return Err(ApiError::Conflict(
            "token is already used by the bootstrap admin".to_string(),
        ));
    }
    let role = match body.role.as_deref().unwrap_or("user") {
        "user" => "user",
        "admin" => "admin",
        _ => {
            return Err(ApiError::BadRequest(
                "role must be user or admin".to_string(),
            ))
        }
    };
    let user = vaults::create_user(&state.pool, &user_id, &name, token, role)
        .await?
        .ok_or_else(|| ApiError::Conflict("user id or token already exists".to_string()))?;
    state.auth_cache.invalidate(&crate::auth::hash_token(token));
    tracing::info!(user_id = %user.user_id, role = %user.role, "created user");
    Ok(Json(json!({ "user": user })))
}

pub mod crop;
pub mod docs;
pub mod health;
pub mod links;
pub mod open_page;
pub mod releases;
pub mod sessions;
pub mod tiles;
pub mod uploads;
pub mod users;
pub mod vaults;

pub(crate) mod common;

use crate::auth::AuthUser;
use crate::error::ApiError;
use crate::state::{token_eq, AppState};
use axum::extract::{DefaultBodyLimit, Request, State};
use axum::http::{header, HeaderValue};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post, put};
use axum::Router;
use std::sync::Arc;
use tower_http::cors::{AllowOrigin, Any, CorsLayer};
use tower_http::trace::TraceLayer;

pub fn router(state: Arc<AppState>) -> Router {
    let router = Router::new()
        .route("/api/v1/health", get(health::health))
        .route("/open", get(open_page::open))
        .route("/edit", get(links::open_edit))
        .route("/api/v1/control/links", post(links::create))
        .route("/api/v1/users", get(users::list).post(users::create))
        .route("/api/v1/docs", get(docs::list))
        .route("/api/v1/vaults", get(vaults::list).post(vaults::register))
        .route("/api/v1/vaults/{vault_id}", get(vaults::get))
        .route("/api/v1/vaults/{vault_id}/scan", post(vaults::scan))
        .route("/api/v1/docs/scan", axum::routing::post(docs::scan))
        .route("/api/v1/docs/by-path", get(docs::by_path))
        .route(
            "/api/v1/docs/import",
            post(docs::import).layer(DefaultBodyLimit::max(
                state.config.max_file_bytes.min(usize::MAX as u64) as usize,
            )),
        )
        .route("/api/v1/docs/{doc_id}/download", get(docs::download))
        .route("/api/v1/uploads", post(uploads::init))
        .route(
            "/api/v1/uploads/{upload_id}",
            get(uploads::status).delete(uploads::abort),
        )
        .route(
            "/api/v1/uploads/{upload_id}/chunk",
            put(uploads::append).layer(DefaultBodyLimit::max(uploads::MAX_CHUNK_BYTES)),
        )
        .route(
            "/api/v1/uploads/{upload_id}/complete",
            post(uploads::complete),
        )
        .route("/api/v1/docs/{doc_id}", get(docs::get))
        .route("/api/v1/docs/{doc_id}/manifest", get(docs::manifest))
        .route(
            "/api/v1/docs/{doc_id}/strokes",
            get(docs::strokes).post(docs::add_stroke),
        )
        .route(
            "/api/v1/docs/{doc_id}/strokes/{stroke_id}",
            delete(docs::delete_stroke),
        )
        .route(
            "/api/v1/docs/{doc_id}/strokes/{stroke_id}/restore",
            post(docs::restore_stroke),
        )
        .route(
            "/api/v1/docs/{doc_id}/state",
            get(docs::state).post(docs::apply_state),
        )
        .route("/api/v1/docs/{doc_id}/path", get(docs::path))
        .route(
            "/api/v1/docs/{doc_id}/flush",
            axum::routing::post(docs::flush),
        )
        .route(
            "/api/v1/docs/{doc_id}/reindex",
            axum::routing::post(docs::reindex),
        )
        .route("/api/v1/docs/{doc_id}/pages/{page}/tile", get(tiles::tile))
        .route("/api/v1/docs/{doc_id}/crop", get(crop::crop))
        .route("/api/v1/docs/{doc_id}/ws", get(crate::ws::handler))
        .route(
            "/api/v1/docs/{doc_id}/sessions",
            get(sessions::list).post(sessions::create),
        )
        .route(
            "/api/v1/sessions/{session_id}/heartbeat",
            post(sessions::heartbeat),
        )
        .route("/api/v1/sessions/{session_id}/end", post(sessions::end))
        .route("/api/v1/control/open", post(crate::control::open))
        .route("/api/v1/control/ws", get(crate::control::ws))
        .route("/api/v1/control/clients", get(crate::control::clients))
        .route(
            "/api/v1/control/requests/{request_id}",
            get(crate::control::request_status),
        )
        .route(
            "/api/v1/control/requests/{request_id}/status",
            post(crate::control::update_request_status),
        )
        .route(
            "/api/v1/releases/{channel}/latest",
            get(releases::latest_channel),
        )
        .route(
            "/api/v1/releases/{channel}/download/{name}",
            get(releases::download_channel),
        )
        .with_state(state.clone());

    let origins: Vec<HeaderValue> = state
        .config
        .allowed_origins
        .iter()
        .filter_map(|origin| HeaderValue::from_str(origin).ok())
        .collect();
    let cors = CorsLayer::new()
        .allow_origin(AllowOrigin::list(origins))
        .allow_methods(Any)
        .allow_headers(Any);

    // Order matters: auth is inner, CORS is outer so 401 responses also carry
    // CORS headers (otherwise the browser reports "Failed to fetch" instead of
    // the real authentication error).
    router
        .layer(middleware::from_fn_with_state(state.clone(), require_token))
        .layer(cors)
        .layer(TraceLayer::new_for_http())
}

async fn require_token(
    State(state): State<Arc<AppState>>,
    mut request: Request,
    next: Next,
) -> Response {
    if request.uri().path() == "/api/v1/health"
        || request.uri().path() == "/open"
        || request.uri().path() == "/edit"
        || request.method() == axum::http::Method::OPTIONS
    {
        return next.run(request).await;
    }
    let provided = extract_token(request.headers(), request.uri().query());
    let user = match provided {
        Some(token) if token_eq(state.auth_token(), &token) => AuthUser {
            user_id: state.config.owner_id.clone(),
            role: "admin".to_string(),
        },
        Some(token) => match state.authenticate(&token).await {
            Some(user) => user,
            None => return ApiError::Unauthorized.into_response(),
        },
        None => return ApiError::Unauthorized.into_response(),
    };
    request.extensions_mut().insert(user);
    next.run(request).await
}

fn extract_token(headers: &header::HeaderMap, query: Option<&str>) -> Option<String> {
    if let Some(value) = headers.get(header::AUTHORIZATION) {
        if let Ok(text) = value.to_str() {
            if let Some(token) = text.strip_prefix("Bearer ") {
                return Some(token.trim().to_string());
            }
        }
    }
    let query = query?;
    for pair in query.split('&') {
        let mut parts = pair.splitn(2, '=');
        let key = parts.next()?;
        if key == "token" {
            let value = parts.next().unwrap_or_default();
            return Some(
                percent_encoding::percent_decode_str(value)
                    .decode_utf8_lossy()
                    .to_string(),
            );
        }
    }
    None
}

//! HTTP error model (RFC 7807-ish JSON envelope, see ARCHITECTURE §11.1).

use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::Json;
use serde_json::json;

#[derive(Debug)]
pub enum ApiError {
    NotFound(String),
    BadRequest(String),
    Unauthorized,
    Forbidden(String),
    Conflict(String),
    Locked(String),
    Unsupported(String),
    RenderUnavailable(String),
    Internal(anyhow::Error),
}

impl ApiError {
    fn parts(&self) -> (StatusCode, &'static str, String) {
        match self {
            ApiError::NotFound(message) => {
                (StatusCode::NOT_FOUND, "E_DOC_NOT_FOUND", message.clone())
            }
            ApiError::BadRequest(message) => (StatusCode::BAD_REQUEST, "E_PROTO", message.clone()),
            ApiError::Unauthorized => (
                StatusCode::UNAUTHORIZED,
                "E_UNAUTHORIZED",
                "missing or invalid bearer token".to_string(),
            ),
            ApiError::Forbidden(message) => (StatusCode::FORBIDDEN, "E_FORBIDDEN", message.clone()),
            ApiError::Conflict(message) => (StatusCode::CONFLICT, "E_CONFLICT", message.clone()),
            ApiError::Locked(message) => (StatusCode::LOCKED, "E_DOC_LOCKED", message.clone()),
            ApiError::Unsupported(message) => (
                StatusCode::UNPROCESSABLE_ENTITY,
                "E_ENCRYPTED",
                message.clone(),
            ),
            ApiError::RenderUnavailable(message) => (
                StatusCode::SERVICE_UNAVAILABLE,
                "E_RENDER_UNAVAILABLE",
                message.clone(),
            ),
            ApiError::Internal(error) => (
                StatusCode::INTERNAL_SERVER_ERROR,
                "E_INTERNAL",
                format!("{error:#}"),
            ),
        }
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let (status, code, message) = self.parts();
        if status.is_server_error() {
            tracing::error!(code, %message, "request failed");
        }
        (
            status,
            Json(json!({
                "error": {
                    "code": code,
                    "message": message
                }
            })),
        )
            .into_response()
    }
}

impl From<anyhow::Error> for ApiError {
    fn from(error: anyhow::Error) -> Self {
        ApiError::Internal(error)
    }
}

impl From<std::io::Error> for ApiError {
    fn from(error: std::io::Error) -> Self {
        ApiError::Internal(error.into())
    }
}

impl From<sqlx::Error> for ApiError {
    fn from(error: sqlx::Error) -> Self {
        ApiError::Internal(error.into())
    }
}

impl From<crate::pdf::source::PdfSourceError> for ApiError {
    fn from(error: crate::pdf::source::PdfSourceError) -> Self {
        use crate::pdf::source::PdfSourceError;
        match error {
            PdfSourceError::Io(error) => ApiError::Internal(error.into()),
            PdfSourceError::Parse(error) => {
                ApiError::BadRequest(format!("pdf parse failed: {error}"))
            }
            PdfSourceError::Geometry(error) => {
                ApiError::BadRequest(format!("page geometry failed: {error}"))
            }
        }
    }
}

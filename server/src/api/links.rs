//! Signed HTTPS edit links.
//!
//! `POST /api/v1/control/links` creates a short-lived `/edit?...` capability
//! URL. `GET /edit` verifies the signature and enqueues the control request;
//! no local client is needed on the machine that opens the link.

use crate::control::{normalize_intent, normalize_target};
use crate::doc_index;
use crate::error::ApiError;
use crate::link_signing;
use crate::state::AppState;
use axum::extract::{Query, State};
use axum::http::{header, HeaderValue};
use axum::response::{Html, IntoResponse, Response};
use axum::Json;
use percent_encoding::{utf8_percent_encode, NON_ALPHANUMERIC};
use serde::Deserialize;
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};
use uuid::Uuid;

const DEFAULT_TTL_SECONDS: u64 = 3600;
const MAX_TTL_SECONDS: u64 = 86_400;

#[derive(Debug, Deserialize)]
pub struct CreateLinkRequest {
    pub doc_id: String,
    #[serde(default = "default_page")]
    pub page: u32,
    #[serde(default)]
    pub target: String,
    #[serde(default)]
    pub intent: Option<String>,
    #[serde(default)]
    pub ttl_seconds: Option<u64>,
    /// Absolute public server URL, used to build the `vesselpdf://` form.
    #[serde(default)]
    pub base_url: Option<String>,
}

fn default_page() -> u32 {
    1
}

fn now_seconds() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

fn normalize_base_url(raw: Option<&str>) -> Option<String> {
    let value = raw?.trim().trim_end_matches('/');
    if !(value.starts_with("http://") || value.starts_with("https://"))
        || value.len() > 300
        || value.chars().any(char::is_control)
    {
        return None;
    }
    Some(value.to_string())
}

fn valid_doc(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_hexdigit())
}

fn escape(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

pub async fn create(
    State(state): State<Arc<AppState>>,
    Json(request): Json<CreateLinkRequest>,
) -> Result<Json<Value>, ApiError> {
    let doc_id = request.doc_id.trim().to_ascii_lowercase();
    if !valid_doc(&doc_id) {
        return Err(ApiError::BadRequest(
            "doc_id must be 64 hexadecimal characters".to_string(),
        ));
    }
    let row = doc_index::get_doc(&state.pool, &doc_id)
        .await?
        .ok_or_else(|| ApiError::NotFound(format!("doc {doc_id} not indexed")))?;
    if row.status != "live" {
        return Err(ApiError::Conflict(format!(
            "document {doc_id} is {}",
            row.status
        )));
    }
    let page = request.page.max(1);
    if row.page_count > 0 && page > row.page_count as u32 {
        return Err(ApiError::BadRequest(format!(
            "page {page} is out of range (document has {} pages)",
            row.page_count
        )));
    }
    let target = normalize_target(&request.target)?;
    let intent = normalize_intent(request.intent.as_deref())?;
    let ttl = request
        .ttl_seconds
        .unwrap_or(DEFAULT_TTL_SECONDS)
        .clamp(60, MAX_TTL_SECONDS);
    let expires_at = now_seconds() + ttl;
    let signature = link_signing::sign(
        state.auth_token(),
        &doc_id,
        page,
        &target,
        &intent,
        expires_at,
    );
    let path = format!(
        "/edit?doc={doc_id}&page={page}&target={target}&intent={intent}&exp={expires_at}&sig={signature}"
    );
    let vesselpdf_url = normalize_base_url(request.base_url.as_deref()).map(|base| {
        let server = utf8_percent_encode(&base, NON_ALPHANUMERIC).to_string();
        format!(
            "vesselpdf://edit?doc={doc_id}&page={page}&target={target}&intent={intent}&server={server}&exp={expires_at}&sig={signature}"
        )
    });
    Ok(Json(json!({
        "ok": true,
        "path": path,
        "vesselpdf_url": vesselpdf_url,
        "expires_at": expires_at,
        "doc_id": doc_id,
        "page": page,
        "target": target,
        "intent": intent,
    })))
}

#[derive(Debug, Deserialize, Default)]
pub struct EditQuery {
    pub doc: Option<String>,
    pub page: Option<u32>,
    pub target: Option<String>,
    pub intent: Option<String>,
    pub exp: Option<u64>,
    pub sig: Option<String>,
}

pub async fn open_edit(
    State(state): State<Arc<AppState>>,
    Query(query): Query<EditQuery>,
) -> Response {
    let Some(doc_id) = query.doc.as_deref().map(str::to_ascii_lowercase) else {
        return bad_request("缺少 doc 参数");
    };
    if !valid_doc(&doc_id) {
        return bad_request("doc_id 无效");
    }
    let Some(page) = query.page.filter(|value| *value >= 1) else {
        return bad_request("page 无效");
    };
    let target = match normalize_target(query.target.as_deref().unwrap_or("")) {
        Ok(target) => target,
        Err(_) => return bad_request("target 无效"),
    };
    let intent = match normalize_intent(query.intent.as_deref()) {
        Ok(intent) => intent,
        Err(_) => return bad_request("intent 无效"),
    };
    let Some(expires_at) = query.exp else {
        return bad_request("链接缺少 exp");
    };
    let Some(signature) = query.sig.as_deref() else {
        return bad_request("链接缺少签名");
    };
    if expires_at <= now_seconds() {
        return bad_request("链接已过期");
    }
    if !link_signing::verify(
        state.auth_token(),
        &doc_id,
        page,
        &target,
        &intent,
        expires_at,
        signature,
    ) {
        return bad_request("链接签名无效");
    }
    let row = match doc_index::get_doc(&state.pool, &doc_id).await {
        Ok(Some(row)) => row,
        Ok(None) => return bad_request("文档不存在"),
        Err(_) => return bad_request("读取文档失败"),
    };
    if row.status != "live" || (row.page_count > 0 && page > row.page_count as u32) {
        return bad_request("文档或页码不可用");
    }
    let request_id = Uuid::now_v7().to_string();
    let (delivered, queued) = state.control.publish(
        &request_id,
        &doc_id,
        page,
        &target,
        &intent,
        None,
        Some("signed-link"),
    );
    tracing::info!(%request_id, %doc_id, page, target = %target, intent = %intent, delivered, queued, "signed edit link opened");
    let state_text = if delivered > 0 {
        format!("已发送到 {target}")
    } else {
        format!("目标 {target} 不在线，已排队 5 分钟")
    };
    let html = format!(
        r#"<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Vessel PDF · 请求编辑</title>
<style>body{{font-family:system-ui,-apple-system,"Segoe UI",sans-serif;display:grid;place-items:center;min-height:100vh;margin:0;background:#e9e5dc;color:#172033}}main{{max-width:460px;padding:28px;border-radius:20px;background:#fff;box-shadow:0 18px 50px #17203322}}h1{{font-size:22px;margin:0 0 10px}}p{{line-height:1.6;color:#536079}}code{{font-size:11px;word-break:break-all}}@media(prefers-color-scheme:dark){{body{{background:#0b132b;color:#eef2ff}}main{{background:#121d3a}}p{{color:#aab6d4}}}}</style></head>
<body><main><h1>{state_text}</h1><p>请求已进入控制面。目标设备打开后即可继续编辑。</p><p><code>request_id: {request_id}</code></p><p><code>doc: {doc_id}</code></p></main></body></html>"#,
        state_text = escape(&state_text),
        request_id = escape(&request_id),
        doc_id = escape(&doc_id),
    );
    let mut response = Html(html).into_response();
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

fn bad_request(message: &str) -> Response {
    (
        axum::http::StatusCode::BAD_REQUEST,
        [(header::CONTENT_TYPE, "text/plain; charset=utf-8")],
        message.to_string(),
    )
        .into_response()
}

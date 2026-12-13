//! Public, token-free landing page for `https://<server>/open?doc=...&page=...`.
//!
//! It never returns PDF bytes or a document path. Its only job is to try the
//! local `vesselpdf://` handler and show a download/fallback page when the app
//! is not installed. Works for local and remote links without leaking a token.

use axum::extract::Query;
use axum::http::{header, HeaderValue};
use axum::response::{Html, IntoResponse, Response};
use serde::Deserialize;

#[derive(Debug, Deserialize, Default)]
pub struct OpenQuery {
    pub doc: Option<String>,
    pub page: Option<u32>,
    pub rect: Option<String>,
    pub target: Option<String>,
    pub intent: Option<String>,
}

fn valid_doc(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_hexdigit())
}

fn valid_target(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 80
        && value
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.' | '*'))
}

fn valid_rect(value: &str) -> bool {
    let parts = value.split(',').collect::<Vec<_>>();
    parts.len() == 4
        && parts
            .iter()
            .all(|part| part.trim().parse::<f64>().is_ok_and(f64::is_finite))
}

fn escape(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

pub async fn open(Query(query): Query<OpenQuery>) -> Response {
    let Some(doc) = query.doc.as_deref().filter(|value| valid_doc(value)) else {
        return bad_request("链接缺少有效的 doc_id。");
    };
    let page = query.page.unwrap_or(1).max(1);
    let rect = query
        .rect
        .as_deref()
        .filter(|value| valid_rect(value))
        .map(str::to_string);
    let target = query.target.as_deref().filter(|value| valid_target(value));
    let intent = match query.intent.as_deref() {
        Some("view") | Some("read") => "view",
        _ => "edit",
    };
    let mut native = format!("vesselpdf://open?doc={doc}&page={page}&intent={intent}");
    if let Some(rect) = &rect {
        native.push_str("&rect=");
        native.push_str(rect);
    }
    if let Some(target) = target {
        native.push_str("&target=");
        native.push_str(target);
    }
    let native_attr = escape(&native);
    let html = format!(
        r#"<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Vessel PDF · P.{page}</title>
<style>
:root{{color-scheme:light dark}}
body{{font-family:system-ui,-apple-system,"Segoe UI",sans-serif;margin:0;min-height:100vh;display:grid;place-items:center;background:#e9e5dc;color:#172033}}
main{{width:min(92vw,460px);background:#fff;border-radius:20px;padding:28px;box-shadow:0 18px 50px #17203322}}
h1{{font-size:22px;margin:0 0 6px}} p{{line-height:1.6;color:#536079}}
a.button{{display:block;text-align:center;text-decoration:none;background:#1e40af;color:#fff;padding:13px 18px;border-radius:12px;font-weight:650;margin:18px 0 10px}}
.small{{font-size:12px;color:#7b879c;word-break:break-all}}
@media(prefers-color-scheme:dark){{body{{background:#0b132b;color:#eef2ff}}main{{background:#121d3a}}p{{color:#aab6d4}}.small{{color:#7f8db0}}}}
</style>
</head>
<body><main>
<h1>Vessel PDF</h1>
<p>正在尝试打开第 {page} 页。若没有自动唤起，请点击下面的按钮。</p>
<a class="button" href="{native_attr}">在 Vessel PDF 中打开</a>
<p class="small">没有安装客户端？<a href="https://github.com/AliceAuto/vessel-pdf/releases/latest">下载 Vessel PDF</a></p>
<p class="small">doc_id: {doc}</p>
</main>
<script>setTimeout(function(){{location.href={native_json};}},250);</script>
</body></html>"#,
        page = page,
        native_attr = native_attr,
        doc = doc,
        native_json = serde_json::to_string(&native).unwrap_or_else(|_| "\"\"".to_string()),
    );
    let mut response = Html(html).into_response();
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response.headers_mut().insert(
        header::CONTENT_SECURITY_POLICY,
        HeaderValue::from_static(
            "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; base-uri 'none'; form-action 'none'",
        ),
    );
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_doc_and_rect() {
        assert!(valid_doc(&"a".repeat(64)));
        assert!(!valid_doc("abc"));
        assert!(valid_rect("10,20,30,40"));
        assert!(valid_target("android"));
        assert!(valid_target("device-abc_1"));
        assert!(!valid_target("bad target"));
        assert!(!valid_rect("1,2,3"));
        assert!(!valid_rect("1,2,3,NaN"));
    }

    #[test]
    fn escapes_html() {
        assert_eq!(escape("<x&\"'"), "&lt;x&amp;&quot;&#39;");
    }
}

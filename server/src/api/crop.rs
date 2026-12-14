use crate::error::ApiError;
use crate::state::AppState;
use axum::extract::{Path, Query, State};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use serde::Deserialize;
use std::sync::Arc;

#[derive(Debug, Deserialize)]
pub struct CropQuery {
    pub page: u32,
    pub rect: String,
    pub scale: Option<f32>,
    pub pad: Option<f32>,
    pub format: Option<String>,
    pub ink: Option<u8>,
    pub annotations: Option<u8>,
    pub bg: Option<String>,
}

pub async fn crop(
    State(state): State<Arc<AppState>>,
    Path(doc_id): Path<String>,
    Query(query): Query<CropQuery>,
    headers: HeaderMap,
) -> Result<Response, ApiError> {
    let page_info = super::tiles::load_page(&state, &doc_id, query.page).await?;
    let rect = parse_rect(&query.rect)?;
    let scale = query.scale.unwrap_or(2.0).clamp(0.5, 6.0);
    let pad_ratio = query.pad.unwrap_or(0.04).clamp(0.0, 0.2);
    let format = query.format.as_deref().unwrap_or("png");
    if format != "png" && format != "webp" {
        return Err(ApiError::BadRequest(
            "format must be png or webp".to_string(),
        ));
    }
    let transparent = query.bg.as_deref().unwrap_or("transparent") != "white";
    let wait_for_bake = query.ink.unwrap_or(1) != 0;
    let annotations = query.annotations.unwrap_or(1) != 0;

    if wait_for_bake {
        let _ = tokio::time::timeout(
            std::time::Duration::from_millis(2000),
            state.hub.flush(&doc_id, false),
        )
        .await;
    }

    let row = crate::doc_index::get_doc(&state.pool, &doc_id)
        .await?
        .ok_or_else(|| ApiError::NotFound(format!("doc {doc_id} not indexed")))?;
    let epoch = row.epoch as u32;
    let ink_rev = row.ink_rev as u64;
    let content_tag = row.current_hash.chars().take(16).collect::<String>();
    let (display_w, display_h) = page_info.display_size();

    // Canonical rect -> display rect, then flip y for image coordinates.
    let (dx1, dy1) = page_info.to_display(rect[0], rect[1]);
    let (dx2, dy2) = page_info.to_display(rect[0] + rect[2], rect[1] + rect[3]);
    let left = dx1.min(dx2);
    let right = dx1.max(dx2);
    let bottom = dy1.min(dy2);
    let top = dy1.max(dy2);
    let pad = (pad_ratio * (right - left).max(top - bottom)).clamp(0.0, 24.0);
    let img_left = (left - pad).max(0.0);
    let img_right = (right + pad).min(display_w);
    let img_top = (display_h - top - pad).max(0.0);
    let img_bottom = (display_h - bottom + pad).min(display_h);
    if img_right <= img_left || img_bottom <= img_top {
        return Err(ApiError::BadRequest("crop rect is empty".to_string()));
    }
    let display_rect = [
        img_left,
        img_top,
        img_right - img_left,
        img_bottom - img_top,
    ];

    let etag = format!(
        "\"{}-{}-{}-{}-{:.2},{:.2},{:.2},{:.2}-{:.2}-{}-{}-{}\"",
        content_tag,
        epoch,
        ink_rev,
        query.page,
        display_rect[0],
        display_rect[1],
        display_rect[2],
        display_rect[3],
        scale,
        format,
        transparent,
        annotations
    );
    if let Some(if_none_match) = headers.get(header::IF_NONE_MATCH) {
        if if_none_match.to_str().ok() == Some(etag.as_str()) {
            return Ok(StatusCode::NOT_MODIFIED.into_response());
        }
    }

    let pool = state.render_or_unavailable()?;
    let path = std::path::PathBuf::from(&row.path);
    let fmt = format.to_string();
    let bytes = tokio::task::spawn_blocking(move || {
        let image = pool.render_crop(
            &path,
            query.page,
            epoch,
            ink_rev,
            display_w,
            display_h,
            display_rect,
            scale,
            transparent,
            annotations,
        )?;
        if fmt == "webp" {
            crate::render_pool::encode_webp(&image)
        } else {
            crate::render_pool::encode_png(&image)
        }
    })
    .await
    .map_err(|error| ApiError::Internal(error.into()))?
    .map_err(|error| ApiError::RenderUnavailable(error.to_string()))?;

    let mut response = bytes.into_response();
    let headers = response.headers_mut();
    headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static(if format == "webp" {
            "image/webp"
        } else {
            "image/png"
        }),
    );
    headers.insert(
        header::ETAG,
        HeaderValue::from_str(&etag).unwrap_or_else(|_| HeaderValue::from_static("")),
    );
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-cache"));
    headers.insert(
        "x-ink-rev",
        HeaderValue::from_str(&ink_rev.to_string())
            .unwrap_or_else(|_| HeaderValue::from_static("0")),
    );
    headers.insert(
        "x-bake-wait-ms",
        HeaderValue::from_static(if wait_for_bake { "2000" } else { "0" }),
    );
    headers.insert(
        "x-rect-abs",
        HeaderValue::from_str(&format!(
            "{:.2},{:.2},{:.2},{:.2}",
            rect[0],
            rect[1],
            rect[2] + pad * 2.0,
            rect[3] + pad * 2.0
        ))
        .unwrap_or_else(|_| HeaderValue::from_static("")),
    );
    Ok(response)
}

fn parse_rect(input: &str) -> Result<[f32; 4], ApiError> {
    let parts: Vec<f32> = input
        .split(',')
        .map(|part| part.trim().parse::<f32>())
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| ApiError::BadRequest("rect must be x,y,w,h in points".to_string()))?;
    if parts.len() != 4 || parts.iter().any(|value| !value.is_finite()) {
        return Err(ApiError::BadRequest(
            "rect must contain four finite numbers".to_string(),
        ));
    }
    if parts[2] <= 0.0 || parts[3] <= 0.0 {
        return Err(ApiError::BadRequest(
            "rect width and height must be positive".to_string(),
        ));
    }
    Ok([parts[0], parts[1], parts[2], parts[3]])
}

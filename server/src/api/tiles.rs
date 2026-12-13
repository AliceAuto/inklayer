use crate::error::ApiError;
use crate::state::AppState;
use axum::extract::{Path, Query, State};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use serde::Deserialize;
use std::sync::Arc;

#[derive(Debug, Deserialize)]
pub struct TileQuery {
    pub z: Option<u32>,
    pub x: u32,
    pub y: u32,
    pub e: Option<u32>,
    /// Accepted for wire compatibility. Tiles intentionally exclude baked
    /// annotations, so ink revisions must not invalidate them.
    pub v: Option<u64>,
    /// Client's content tag (manifest `content_hash` prefix); ETag is derived
    /// from the server-side row, so this is informational only.
    pub c: Option<String>,
}

pub async fn tile(
    State(state): State<Arc<AppState>>,
    Path((doc_id, page)): Path<(String, u32)>,
    Query(query): Query<TileQuery>,
    headers: HeaderMap,
) -> Result<Response, ApiError> {
    let z = query.z.unwrap_or(2);
    if z > 10 {
        return Err(ApiError::BadRequest("z must be within 0..=10".to_string()));
    }
    let pool = state.render_or_unavailable()?;
    let page_info = load_page(&state, &doc_id, page).await?;
    let scale = 0.5f32 * 2.0f32.powf(z as f32 / 2.0);
    let (display_w, display_h) = page_info.display_size();
    let px_w = (display_w * scale).ceil().max(1.0) as u32;
    let px_h = (display_h * scale).ceil().max(1.0) as u32;
    let cols = px_w.div_ceil(512);
    let rows = px_h.div_ceil(512);
    if query.x >= cols || query.y >= rows {
        return Err(ApiError::BadRequest(format!(
            "tile out of range (cols={cols}, rows={rows})"
        )));
    }

    let row = crate::doc_index::get_doc(&state.pool, &doc_id)
        .await?
        .ok_or_else(|| ApiError::NotFound(format!("doc {doc_id} not indexed")))?;
    let epoch = row.epoch as u32;
    let ink_rev = row.ink_rev as u64;
    let content_tag = row.current_hash.chars().take(16).collect::<String>();
    let etag = format!(
        "\"{}-{}-{}-{}-{}-{}-{}\"",
        content_tag, epoch, page, z, query.x, query.y, 82
    );
    if let Some(if_none_match) = headers.get(header::IF_NONE_MATCH) {
        if if_none_match.to_str().ok() == Some(etag.as_str()) {
            return Ok(StatusCode::NOT_MODIFIED.into_response());
        }
    }

    let cache_key = format!(
        "{}:{}:{}:{}:{}:{}",
        doc_id, epoch, page, z, query.x, query.y
    );
    let path = std::path::PathBuf::from(&row.path);
    let bytes = if let Some(cached) = state.tile_cache.get(&cache_key) {
        (*cached).clone()
    } else {
        let rendered = tokio::task::spawn_blocking(move || {
            pool.render_tile(
                &path, page, epoch, display_w, display_h, scale, query.x, query.y,
            )
        })
        .await
        .map_err(|error| ApiError::Internal(error.into()))?
        .map_err(|error| match error {
            crate::render_pool::RenderError::PageNotFound(_) => {
                ApiError::NotFound(format!("page {page} not found"))
            }
            crate::render_pool::RenderError::InvalidRect => {
                ApiError::BadRequest("invalid tile rectangle".to_string())
            }
            other => ApiError::RenderUnavailable(other.to_string()),
        })?;
        state
            .tile_cache
            .insert(cache_key, std::sync::Arc::new(rendered.clone()));
        rendered
    };

    let mut response = bytes.into_response();
    let headers = response.headers_mut();
    headers.insert(header::CONTENT_TYPE, HeaderValue::from_static("image/webp"));
    headers.insert(
        header::ETAG,
        HeaderValue::from_str(&etag).unwrap_or_else(|_| HeaderValue::from_static("")),
    );
    let immutable = query.e == Some(epoch);
    headers.insert(
        header::CACHE_CONTROL,
        if immutable {
            HeaderValue::from_static("public, max-age=31536000, immutable")
        } else {
            HeaderValue::from_static("no-cache")
        },
    );
    headers.insert(
        "x-ink-rev",
        HeaderValue::from_str(&ink_rev.to_string())
            .unwrap_or_else(|_| HeaderValue::from_static("0")),
    );
    Ok(response)
}

pub async fn load_page(
    state: &Arc<AppState>,
    doc_id: &str,
    page: u32,
) -> Result<crate::pdf::geometry::PageBox, ApiError> {
    let row: Option<(f64, f64, f64, f64, i64)> = sqlx::query_as(
        "SELECT x0, y0, x1, y1, rotation FROM pages WHERE doc_id = ?1 AND page_no = ?2",
    )
    .bind(doc_id)
    .bind(page as i64)
    .fetch_optional(&state.pool)
    .await?;

    if let Some((x0, y0, x1, y1, rotation)) = row {
        return Ok(crate::pdf::geometry::PageBox {
            index: page,
            object_id: (0, 0),
            crop: [x0 as f32, y0 as f32, x1 as f32, y1 as f32],
            rotation: rotation as u16,
        });
    }

    let doc_row = crate::doc_index::get_doc(&state.pool, doc_id)
        .await?
        .ok_or_else(|| ApiError::NotFound(format!("doc {doc_id} not indexed")))?;
    let path = std::path::PathBuf::from(&doc_row.path);
    let pages = tokio::task::spawn_blocking(
        move || -> Result<Vec<crate::pdf::geometry::PageBox>, ApiError> {
            let bytes = std::fs::read(&path).map_err(ApiError::from)?;
            let doc = lopdf::Document::load_mem(&bytes)
                .map_err(|error| ApiError::BadRequest(format!("pdf parse failed: {error}")))?;
            crate::pdf::geometry::extract_pages(&doc)
                .map_err(|error| ApiError::BadRequest(error.to_string()))
        },
    )
    .await
    .map_err(|error| ApiError::Internal(error.into()))??;

    let _ = crate::doc_index::replace_pages(&state.pool, doc_id, &pages).await;
    pages
        .into_iter()
        .find(|candidate| candidate.index == page)
        .ok_or_else(|| ApiError::NotFound(format!("page {page} not found")))
}

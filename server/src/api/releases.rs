//! Self-hosted client release channels.
//!
//! `latest.json` is the desktop/Tauri channel; `latest-flutter.json` is the
//! native Flutter client channel. Keeping them separate prevents a Tauri
//! client from offering a Flutter installer (and vice versa). Clients poll the
//! matching `/latest` endpoint and the server also announces changes over the
//! document WebSocket.

use crate::config::Config;
use axum::body::Body;
use axum::extract::{Path, State};
use axum::http::{header, HeaderValue, StatusCode};
use axum::response::Response;
use axum::Json;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::{Path as FsPath, PathBuf};
use std::sync::Arc;

use crate::state::AppState;

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ReleaseFile {
    pub platform: String,
    pub kind: String,
    pub name: String,
    #[serde(default)]
    pub sha256: String,
    #[serde(default)]
    pub size: u64,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ReleaseManifest {
    pub version: String,
    #[serde(default)]
    pub notes: String,
    #[serde(default)]
    pub published: String,
    #[serde(default)]
    pub files: Vec<ReleaseFile>,
}

fn channel_manifest_name(channel: &str) -> Option<&'static str> {
    match channel {
        "desktop" | "tauri" => Some("latest.json"),
        "flutter" => Some("latest-flutter.json"),
        _ => None,
    }
}

pub fn manifest_path_for(config: &Config, channel: &str) -> Option<PathBuf> {
    let name = channel_manifest_name(channel)?;
    config.releases_dir.as_ref().map(|dir| dir.join(name))
}

pub fn manifest_path(config: &Config) -> Option<PathBuf> {
    manifest_path_for(config, "desktop")
}

pub async fn load_manifest_for(config: &Config, channel: &str) -> Option<ReleaseManifest> {
    let path = manifest_path_for(config, channel)?;
    let bytes = tokio::fs::read(path).await.ok()?;
    serde_json::from_slice(&bytes).ok()
}

pub async fn load_manifest(config: &Config) -> Option<ReleaseManifest> {
    load_manifest_for(config, "desktop").await
}

/// Called by the WS handshake and by the release watcher.
pub async fn latest_version_for(config: &Config, channel: &str) -> Option<String> {
    load_manifest_for(config, channel)
        .await
        .map(|manifest| manifest.version)
}

pub async fn latest_version(config: &Config) -> Option<String> {
    latest_version_for(config, "desktop").await
}

async fn latest_impl(
    state: &AppState,
    channel: &str,
) -> Result<Json<Value>, crate::error::ApiError> {
    let manifest = load_manifest_for(&state.config, channel)
        .await
        .ok_or_else(|| crate::error::ApiError::NotFound("no release manifest".to_string()))?;
    let files: Vec<Value> = manifest
        .files
        .iter()
        .map(|file| {
            let url = if channel == "desktop" {
                format!("/api/v1/releases/download/{}", file.name)
            } else {
                format!("/api/v1/releases/{channel}/download/{}", file.name)
            };
            json!({
                "platform": file.platform,
                "kind": file.kind,
                "name": file.name,
                "size": file.size,
                "sha256": file.sha256,
                "url": url,
            })
        })
        .collect();
    Ok(Json(json!({
        "version": manifest.version,
        "notes": manifest.notes,
        "published": manifest.published,
        "server_version": state.config.server_version,
        "channel": channel,
        "files": files,
    })))
}

pub async fn latest(
    State(state): State<Arc<AppState>>,
) -> Result<Json<Value>, crate::error::ApiError> {
    latest_impl(&state, "desktop").await
}

pub async fn latest_channel(
    State(state): State<Arc<AppState>>,
    Path(channel): Path<String>,
) -> Result<Json<Value>, crate::error::ApiError> {
    if channel_manifest_name(&channel).is_none() {
        return Err(crate::error::ApiError::NotFound(
            "unknown release channel".to_string(),
        ));
    }
    latest_impl(&state, &channel).await
}

async fn download_impl(
    state: &AppState,
    channel: &str,
    name: &str,
) -> Result<Response, crate::error::ApiError> {
    if name.is_empty() || name.contains('/') || name.contains('\\') || name == "." || name == ".." {
        return Err(crate::error::ApiError::BadRequest(
            "invalid release filename".to_string(),
        ));
    }
    if channel_manifest_name(channel).is_none() {
        return Err(crate::error::ApiError::NotFound(
            "unknown release channel".to_string(),
        ));
    }
    let dir = state
        .config
        .releases_dir
        .as_ref()
        .ok_or_else(|| crate::error::ApiError::NotFound("no release channel".to_string()))?;
    let manifest = load_manifest_for(&state.config, channel)
        .await
        .ok_or_else(|| crate::error::ApiError::NotFound("no release manifest".to_string()))?;
    if !manifest.files.iter().any(|file| file.name == name) {
        return Err(crate::error::ApiError::NotFound(
            "release file not listed".to_string(),
        ));
    }
    let path = dir.join(name);
    let bytes = tokio::fs::read(&path).await.map_err(|error| {
        if error.kind() == std::io::ErrorKind::NotFound {
            crate::error::ApiError::NotFound("release file missing".to_string())
        } else {
            crate::error::ApiError::from(error)
        }
    })?;
    let content_type = match FsPath::new(name)
        .extension()
        .and_then(|value| value.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase()
        .as_str()
    {
        "apk" => "application/vnd.android.package-archive",
        "exe" | "msi" => "application/octet-stream",
        "zip" => "application/zip",
        _ => "application/octet-stream",
    };
    let disposition = format!(
        "attachment; filename=\"{}\"",
        name.replace(['"', '\r', '\n'], "_")
    );
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, content_type)
        .header(
            header::CONTENT_DISPOSITION,
            HeaderValue::from_str(&disposition)
                .unwrap_or_else(|_| HeaderValue::from_static("attachment")),
        )
        .header(header::CACHE_CONTROL, "no-cache")
        .body(Body::from(bytes))
        .map_err(|error| crate::error::ApiError::Internal(error.into()))
}

pub async fn download(
    State(state): State<Arc<AppState>>,
    Path(name): Path<String>,
) -> Result<Response, crate::error::ApiError> {
    download_impl(&state, "desktop", &name).await
}

pub async fn download_channel(
    State(state): State<Arc<AppState>>,
    Path((channel, name)): Path<(String, String)>,
) -> Result<Response, crate::error::ApiError> {
    download_impl(&state, &channel, &name).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_release_manifest() {
        let manifest: ReleaseManifest = serde_json::from_str(
            r#"{"version":"0.2.0","notes":"n","files":[{"platform":"android-arm64","kind":"apk","name":"app.apk","size":42,"sha256":"abc"}]}"#,
        )
        .unwrap();
        assert_eq!(manifest.version, "0.2.0");
        assert_eq!(manifest.files[0].name, "app.apk");
        assert_eq!(manifest.files[0].size, 42);
    }

    #[test]
    fn channels_use_separate_manifests() {
        assert_eq!(channel_manifest_name("desktop"), Some("latest.json"));
        assert_eq!(
            channel_manifest_name("flutter"),
            Some("latest-flutter.json")
        );
        assert_eq!(channel_manifest_name("unknown"), None);
    }
}

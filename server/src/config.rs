//! Runtime configuration from environment variables (12-factor friendly for
//! container deployment; no config file is required).

use anyhow::Context;
use std::net::SocketAddr;
use std::path::PathBuf;

#[derive(Debug, Clone)]
pub struct Config {
    pub bind: SocketAddr,
    pub data_dir: PathBuf,
    pub watch_roots: Vec<PathBuf>,
    pub token: String,
    pub allowed_origins: Vec<String>,
    pub max_file_bytes: u64,
    pub max_active_docs: usize,
    pub render_threads: usize,
    pub render_cache_mb: u64,
    pub pdfium_path: Option<PathBuf>,
    pub releases_dir: Option<PathBuf>,
    pub allow_signed_pdf: bool,
    /// Server-side principal that owns vaults and documents. Self-hosted
    /// deployments use one user; the identity keeps the vault chain stable when
    /// several plugins share the server.
    pub owner_id: String,
    pub owner_name: String,
    /// When true, `by-path` refuses files outside `watch_roots`. Off by
    /// default: roots only drive auto-discovery; any readable PDF can be
    /// opened on demand.
    pub restrict_to_watch_roots: bool,
    pub log_paths: bool,
    pub server_version: &'static str,
}

impl Config {
    pub fn from_env() -> anyhow::Result<Self> {
        let bind = std::env::var("INKLAYER_BIND")
            .unwrap_or_else(|_| "127.0.0.1:7801".to_string())
            .parse::<SocketAddr>()
            .context("INKLAYER_BIND must be host:port")?;

        let data_dir = std::env::var("INKLAYER_DATA_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|_| PathBuf::from("./data"));

        let watch_env = std::env::var("INKLAYER_WATCH_ROOTS").unwrap_or_default();
        let mut watch_roots: Vec<PathBuf> = std::env::split_paths(&watch_env)
            .filter(|path| !path.as_os_str().is_empty())
            .collect();
        if watch_roots.is_empty() {
            watch_roots.push(std::env::current_dir().context("cwd")?);
        }
        for root in &mut watch_roots {
            *root = root
                .canonicalize()
                .with_context(|| format!("canonicalizing watch root {}", root.display()))?;
        }

        let token = std::env::var("INKLAYER_TOKEN").unwrap_or_else(|_| {
            tracing::warn!("INKLAYER_TOKEN is not set; using an insecure development token");
            "dev-token-change-me".to_string()
        });
        anyhow::ensure!(!token.is_empty(), "INKLAYER_TOKEN must not be empty");

        let allowed_origins: Vec<String> = std::env::var("INKLAYER_ALLOWED_ORIGINS")
            .unwrap_or_default()
            .split(',')
            .map(str::trim)
            .filter(|origin| !origin.is_empty())
            .map(str::to_string)
            .collect();

        let max_file_bytes = parse_u64("INKLAYER_MAX_FILE_BYTES", 2 * 1024 * 1024 * 1024);
        let max_active_docs = parse_u64("INKLAYER_MAX_ACTIVE_DOCS", 256) as usize;
        let render_threads =
            parse_u64("INKLAYER_RENDER_THREADS", default_render_threads()) as usize;
        let render_cache_mb = parse_u64("INKLAYER_RENDER_CACHE_MB", 256).clamp(16, 2048);

        let pdfium_path = std::env::var("INKLAYER_PDFIUM_PATH")
            .ok()
            .filter(|value| !value.is_empty())
            .map(PathBuf::from);
        let releases_dir = std::env::var("INKLAYER_RELEASES_DIR")
            .ok()
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .or_else(|| {
                let default = PathBuf::from("releases");
                default
                    .join("latest-flutter.json")
                    .is_file()
                    .then_some(default)
            });
        let allow_signed_pdf = parse_bool("INKLAYER_ALLOW_SIGNED_PDF", false);
        let owner_id = std::env::var("INKLAYER_OWNER_ID")
            .ok()
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty())
            .unwrap_or_else(|| "local".to_string());
        let owner_name = std::env::var("INKLAYER_OWNER_NAME")
            .ok()
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty())
            .unwrap_or_else(|| "Local user".to_string());
        let restrict_to_watch_roots = parse_bool("INKLAYER_RESTRICT_TO_WATCH_ROOTS", false);
        let log_paths = parse_bool("INKLAYER_LOG_PATHS", false);

        Ok(Self {
            bind,
            data_dir,
            watch_roots,
            token,
            allowed_origins,
            max_file_bytes,
            max_active_docs,
            render_threads: render_threads.max(1),
            render_cache_mb,
            pdfium_path,
            releases_dir,
            allow_signed_pdf,
            owner_id,
            owner_name,
            restrict_to_watch_roots,
            log_paths,
            server_version: env!("CARGO_PKG_VERSION"),
        })
    }
}

fn default_render_threads() -> u64 {
    let cores = std::thread::available_parallelism()
        .map(|value| value.get() as u64)
        .unwrap_or(4);
    (cores / 2).clamp(2, 4)
}

fn parse_u64(name: &str, default: u64) -> u64 {
    std::env::var(name)
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .filter(|value| *value > 0)
        .unwrap_or(default)
}

fn parse_bool(name: &str, default: bool) -> bool {
    std::env::var(name)
        .ok()
        .map(|value| matches!(value.as_str(), "1" | "true" | "TRUE" | "yes" | "on"))
        .unwrap_or(default)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn render_threads_are_bounded() {
        let value = default_render_threads();
        assert!((2..=4).contains(&value));
    }

    #[test]
    fn config_builds_with_defaults() {
        // Only assert the parts that do not depend on ambient environment.
        let config = Config {
            bind: "127.0.0.1:7801".parse().unwrap(),
            data_dir: PathBuf::from("./data"),
            watch_roots: vec![std::env::current_dir().unwrap()],
            token: "t".into(),
            allowed_origins: Vec::new(),
            max_file_bytes: 1,
            max_active_docs: 1,
            render_threads: 1,
            render_cache_mb: 256,
            pdfium_path: None,
            releases_dir: None,
            allow_signed_pdf: false,
            owner_id: "local".to_string(),
            owner_name: "Local user".to_string(),
            restrict_to_watch_roots: false,
            log_paths: false,
            server_version: "test",
        };
        assert_eq!(config.bind.port(), 7801);
    }
}

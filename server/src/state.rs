//! Process-wide application state and bootstrap.

use crate::config::Config;
use crate::control::ControlHub;
use crate::doc_index;
use crate::render_pool::RenderPool;
use crate::sessions::{SessionHub, SESSION_TTL};
use crate::store::db;
use crate::sync_hub::SyncHub;
use crate::vaults;
use crate::watcher_guard::{self, WatcherGuard};
use anyhow::Context;
use sqlx::SqlitePool;
use std::sync::{Arc, Mutex};
use std::time::Instant;

pub struct AppState {
    pub config: Arc<Config>,
    pub pool: SqlitePool,
    pub hub: Arc<SyncHub>,
    pub control: ControlHub,
    pub sessions: SessionHub,
    pub render: Arc<RenderPool>,
    pub guard: Arc<WatcherGuard>,
    pub started_at: Instant,
    pub watcher: Mutex<Option<notify::RecommendedWatcher>>,
    pub tile_cache: moka::sync::Cache<String, Arc<Vec<u8>>>,
    /// token hash -> principal. Avoids a SQLite lookup on every tile request.
    pub auth_cache: moka::sync::Cache<String, crate::auth::AuthUser>,
}

impl AppState {
    pub async fn bootstrap(config: Config) -> anyhow::Result<Arc<Self>> {
        let config = Arc::new(config);
        let pool = db::init(&config.data_dir).await?;
        vaults::ensure_user_with_token(
            &pool,
            &config.owner_id,
            &config.owner_name,
            &config.token,
            "admin",
        )
        .await?;
        let recovered = db::recover_inflight_bakes(&pool).await?;
        if recovered > 0 {
            tracing::warn!(recovered, "recovered interrupted bake transactions");
        }

        let guard = watcher_guard::shared();
        let hub = SyncHub::new(
            pool.clone(),
            guard.clone(),
            config.max_active_docs,
            config.owner_id.clone(),
        );
        let render = Arc::new(RenderPool::new(
            config.render_threads,
            config.pdfium_path.as_deref(),
            config.render_cache_mb * 1024 * 1024,
        ));

        let tile_cache = moka::sync::Cache::builder()
            .weigher(|_key: &String, value: &Arc<Vec<u8>>| {
                value.len().min(u32::MAX as usize) as u32
            })
            .max_capacity(512 * 1024 * 1024)
            .build();
        let auth_cache = moka::sync::Cache::builder().max_capacity(1024).build();

        let state = Arc::new(Self {
            config: config.clone(),
            pool: pool.clone(),
            hub: hub.clone(),
            control: ControlHub::new(),
            sessions: SessionHub::new(),
            render,
            guard,
            started_at: Instant::now(),
            watcher: Mutex::new(None),
            tile_cache,
            auth_cache,
        });

        // Initial index scan (blocking walk + parse is acceptable at boot).
        let report = doc_index::scan_roots(
            &pool,
            &config.watch_roots,
            config.max_file_bytes,
            &config.owner_id,
        )
        .await;
        tracing::info!(
            added = report.added,
            updated = report.updated,
            skipped = report.skipped,
            errors = report.errors.len(),
            "initial document scan complete"
        );
        for error in &report.errors {
            tracing::warn!(%error, "scan error");
        }

        // Filesystem watcher -> async event loop. A single save produces a
        // burst of create/modify/rename events; coalesce per path so one edit
        // bumps the epoch and bakes once, not once per event.
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let watcher = watcher_guard::start_notify(&config.watch_roots, tx)?;
        *state.watcher.lock().expect("watcher mutex") = Some(watcher);

        let event_state = state.clone();
        tokio::spawn(async move {
            use std::collections::HashMap;
            use tokio::time::{Duration, Instant};

            let mut pending: HashMap<std::path::PathBuf, Instant> = HashMap::new();
            let mut ticker = tokio::time::interval(Duration::from_millis(250));
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                tokio::select! {
                    received = rx.recv() => {
                        match received {
                            Some(path) => {
                                pending.insert(path, Instant::now());
                            }
                            None => break,
                        }
                    }
                    _ = ticker.tick() => {
                        let now = Instant::now();
                        let ready: Vec<_> = pending
                            .iter()
                            .filter(|(_, seen)| now.duration_since(**seen) >= Duration::from_millis(300))
                            .map(|(path, _)| path.clone())
                            .collect();
                        for path in ready {
                            pending.remove(&path);
                            event_state.hub.handle_external_path(path).await;
                        }
                    }
                }
            }
        });

        // 30 s polling safety net (notify can drop events on network shares).
        let poll_state = state.clone();
        tokio::spawn(async move {
            let mut ticker = tokio::time::interval(std::time::Duration::from_secs(30));
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                ticker.tick().await;
                poll_state.hub.poll_once().await;
            }
        });

        // Expired edit sessions are flushed in the background. A client that
        // exits without EDIT_END still gets its last strokes baked and
        // snapshotted; the 3–10 s debounce alone cannot confirm completion.
        let session_state = state.clone();
        tokio::spawn(async move {
            let mut ticker = tokio::time::interval(std::time::Duration::from_secs(15));
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                ticker.tick().await;
                for session in session_state.sessions.expired(SESSION_TTL) {
                    match session_state.hub.flush(&session.doc_id, true).await {
                        Ok(meta) => {
                            session_state.sessions.remove(&session.session_id);
                            tracing::info!(
                                doc_id = %session.doc_id,
                                session_id = %session.session_id,
                                ink_rev = meta.ink_rev,
                                "expired edit session flushed"
                            );
                        }
                        Err(error) => {
                            tracing::warn!(
                                doc_id = %session.doc_id,
                                session_id = %session.session_id,
                                %error,
                                "failed to flush expired edit session"
                            );
                        }
                    }
                }
            }
        });

        // Release channel: announce a changed `latest-flutter.json` to every
        // open document session, so clients can show the update without polling.
        if config.releases_dir.is_some() {
            let release_state = state.clone();
            tokio::spawn(async move {
                let mut last_flutter = String::new();
                let mut ticker = tokio::time::interval(std::time::Duration::from_secs(15));
                ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                loop {
                    ticker.tick().await;
                    if let Some(version) =
                        crate::api::releases::latest_version_for(&release_state.config, "flutter")
                            .await
                    {
                        if version != last_flutter {
                            release_state.hub.broadcast_update(&version).await;
                            last_flutter = version;
                        }
                    }
                }
            });
        }

        Ok(state)
    }

    pub fn auth_token(&self) -> &str {
        &self.config.token
    }

    /// Resolve a bearer token to a principal, caching by token hash.
    pub async fn authenticate(&self, token: &str) -> Option<crate::auth::AuthUser> {
        let hash = crate::auth::hash_token(token);
        if let Some(user) = self.auth_cache.get(&hash) {
            return Some(user);
        }
        match crate::vaults::user_by_token_hash(&self.pool, &hash).await {
            Ok(Some(user)) => {
                self.auth_cache.insert(hash, user.clone());
                Some(user)
            }
            Ok(None) => None,
            Err(error) => {
                tracing::error!(%error, "token lookup failed");
                None
            }
        }
    }

    pub async fn doc_owned(&self, user_id: &str, doc_id: &str) -> bool {
        match doc_index::get_doc(&self.pool, doc_id).await {
            Ok(Some(row)) => row.owner_id == user_id,
            _ => false,
        }
    }

    /// Authenticated server principal. All vault/doc scoping is anchored here.
    pub fn owner_id(&self) -> &str {
        &self.config.owner_id
    }

    pub fn doc_path_hint(&self, doc_id: &str) -> Option<std::path::PathBuf> {
        self.hub
            .docs()
            .get(doc_id)
            .map(|entry| entry.value().path())
    }

    pub fn render_or_unavailable(&self) -> Result<Arc<RenderPool>, crate::error::ApiError> {
        if self.render.is_available() {
            Ok(self.render.clone())
        } else {
            Err(crate::error::ApiError::RenderUnavailable(
                "pdfium library is not available on this host".to_string(),
            ))
        }
    }

    pub async fn ensure_doc_path(
        &self,
        doc_id: &str,
    ) -> Result<std::path::PathBuf, crate::error::ApiError> {
        let row = doc_index::get_doc(&self.pool, doc_id)
            .await?
            .ok_or_else(|| crate::error::ApiError::NotFound(format!("doc {doc_id} not indexed")))?;
        Ok(std::path::PathBuf::from(row.path))
    }
}

/// Constant-time token comparison.
pub fn token_eq(expected: &str, provided: &str) -> bool {
    let a = expected.as_bytes();
    let b = provided.as_bytes();
    let mut diff = a.len() ^ b.len();
    let max = a.len().max(b.len());
    for index in 0..max {
        let left = a.get(index).copied().unwrap_or(0);
        let right = b.get(index).copied().unwrap_or(0);
        diff |= (left ^ right) as usize;
    }
    diff == 0
}

pub async fn warm_start_doc(state: &Arc<AppState>, doc_id: &str) -> anyhow::Result<()> {
    state
        .hub
        .open_doc(doc_id)
        .await
        .with_context(|| format!("warming doc {doc_id}"))?;
    Ok(())
}

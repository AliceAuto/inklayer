//! Sync hub: per-document yrs replicas, broadcast fan-out, debounce and the
//! single writer that drives the PDF baker.

use crate::crdt::{schema, snapshot};
use crate::doc_index;
use crate::pdf::appearance::now_ms;
use crate::pdf::geometry::page_box_sig;
use crate::pdf::source;
use crate::pdf_baker::{self, BakeInput};
use crate::watcher_guard::{ObservedSignature, WatcherGuard, WriteClass};
use dashmap::DashMap;
use sqlx::SqlitePool;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicI64, AtomicU64, Ordering};
use std::sync::{Arc, Weak};
use tokio::sync::{broadcast, mpsc, Mutex, RwLock};
use tokio::time::{sleep, Duration, Instant};
use yrs::Doc;

#[derive(Debug, Clone)]
pub enum ServerFrame {
    Update(Vec<u8>),
    Awareness(Vec<u8>),
    InkLive(Vec<u8>),
    DocEvent {
        epoch: u32,
        kind: u8,
        page_count: u16,
        pdf_size: u64,
        ink_rev: u64,
        message: String,
    },
}

#[derive(Debug, Clone)]
pub struct DocMeta {
    pub epoch: u32,
    pub ink_rev: u64,
    pub page_count: u16,
    pub pdf_size: u64,
    pub page_box_sig: String,
    pub status: String,
}

pub struct DocSlot {
    pub doc_id: String,
    path: std::sync::RwLock<PathBuf>,
    pub doc: RwLock<Doc>,
    pub meta: RwLock<DocMeta>,
    pub tx: broadcast::Sender<ServerFrame>,
    pub dirty_gen: AtomicU64,
    pub dirty_since_ms: AtomicI64,
    pub bake_lock: Mutex<()>,
}

impl DocSlot {
    fn new(
        doc_id: String,
        path: PathBuf,
        doc: Doc,
        meta: DocMeta,
        tx: broadcast::Sender<ServerFrame>,
    ) -> Self {
        Self {
            doc_id,
            path: std::sync::RwLock::new(path),
            doc: RwLock::new(doc),
            meta: RwLock::new(meta),
            tx,
            dirty_gen: AtomicU64::new(0),
            dirty_since_ms: AtomicI64::new(0),
            bake_lock: Mutex::new(()),
        }
    }

    pub fn path(&self) -> PathBuf {
        self.path
            .read()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone()
    }

    /// Rebind a loaded document to a new host path. The CRDT state is keyed by
    /// doc_id, so moving the canonical path must not drop history.
    pub fn set_path(&self, path: PathBuf) {
        *self
            .path
            .write()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = path;
    }

    pub fn subscribe(&self) -> broadcast::Receiver<ServerFrame> {
        self.tx.subscribe()
    }

    pub fn subscriber_count(&self) -> usize {
        self.tx.receiver_count()
    }

    pub async fn state_vector(&self) -> Vec<u8> {
        let doc = self.doc.read().await;
        schema::state_vector(&doc)
    }

    pub async fn delta_since(&self, state_vector: &[u8]) -> Result<Vec<u8>, String> {
        let doc = self.doc.read().await;
        schema::diff_from_state_vector(&doc, state_vector).map_err(|error| error.to_string())
    }

    pub async fn apply_update(&self, update: &[u8]) -> Result<(), String> {
        let changed = {
            let doc = self.doc.write().await;
            let before = schema::state_vector(&doc);
            let before_tombstones = schema::tombstone_count(&doc);
            schema::apply_update(&doc, update).map_err(|error| error.to_string())?;
            // Yjs state vectors track created structs but not deletions, so
            // undo/restore (tombstone removal) needs the extra check.
            before != schema::state_vector(&doc)
                || before_tombstones != schema::tombstone_count(&doc)
        };
        if !changed {
            // Idempotent replays and empty sync diffs must not dirty the doc
            // or schedule a pointless PDF bake.
            return Ok(());
        }
        self.bump_dirty();
        let _ = self.tx.send(ServerFrame::Update(update.to_vec()));
        Ok(())
    }

    pub fn bump_dirty(&self) {
        let now = now_ms();
        let _ = self
            .dirty_since_ms
            .compare_exchange(0, now, Ordering::SeqCst, Ordering::SeqCst);
        self.dirty_gen.fetch_add(1, Ordering::SeqCst);
    }

    pub fn generation(&self) -> u64 {
        self.dirty_gen.load(Ordering::SeqCst)
    }

    pub fn has_pending(&self) -> bool {
        self.generation() > 0
    }

    pub async fn broadcast(&self, frame: ServerFrame) {
        let _ = self.tx.send(frame);
    }
}

#[derive(Debug, thiserror::Error)]
pub enum HubError {
    #[error("doc not found")]
    NotFound,
    #[error("database error: {0}")]
    Db(#[from] sqlx::Error),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("pdf error: {0}")]
    Pdf(#[from] lopdf::Error),
    #[error("geometry error: {0}")]
    Geometry(#[from] crate::pdf::geometry::GeometryError),
    #[error("bake error: {0}")]
    Bake(#[from] pdf_baker::BakeError),
    #[error("document is {0}")]
    Unavailable(String),
}

impl From<source::PdfSourceError> for HubError {
    fn from(error: source::PdfSourceError) -> Self {
        use source::PdfSourceError;
        match error {
            PdfSourceError::Io(error) => HubError::Io(error),
            PdfSourceError::Parse(error) => HubError::Pdf(error),
            PdfSourceError::Geometry(error) => HubError::Geometry(error),
        }
    }
}

pub struct SyncHub {
    docs: DashMap<String, Arc<DocSlot>>,
    by_path: DashMap<PathBuf, String>,
    pool: SqlitePool,
    guard: Arc<WatcherGuard>,
    bake_tx: mpsc::UnboundedSender<String>,
    bake_rx: Mutex<Option<mpsc::UnboundedReceiver<String>>>,
    inflight: DashMap<String, ()>,
    /// Last external signature handled per path. Watchers commonly emit several
    /// events for one save; without this, each event would bump `epoch` again.
    external_seen: DashMap<PathBuf, ObservedSignature>,
    max_active_docs: usize,
    owner_id: String,
}

struct InflightGuard {
    hub: Arc<SyncHub>,
    doc_id: String,
}

impl Drop for InflightGuard {
    fn drop(&mut self) {
        self.hub.inflight.remove(&self.doc_id);
    }
}

impl SyncHub {
    pub fn new(
        pool: SqlitePool,
        guard: Arc<WatcherGuard>,
        max_active_docs: usize,
        owner_id: String,
    ) -> Arc<Self> {
        let (bake_tx, bake_rx) = mpsc::unbounded_channel();
        let hub = Arc::new(Self {
            docs: DashMap::new(),
            by_path: DashMap::new(),
            pool,
            guard,
            bake_tx,
            bake_rx: Mutex::new(Some(bake_rx)),
            inflight: DashMap::new(),
            external_seen: DashMap::new(),
            max_active_docs,
            owner_id,
        });
        Self::spawn_baker(Arc::downgrade(&hub));
        hub
    }

    fn spawn_baker(weak: Weak<Self>) {
        tokio::spawn(async move {
            let Some(hub) = weak.upgrade() else { return };
            let mut rx = hub.bake_rx.lock().await.take();
            let Some(receiver) = rx.as_mut() else { return };
            while let Some(doc_id) = receiver.recv().await {
                let Some(hub) = weak.upgrade() else { break };
                let Some(slot) = hub.docs.get(&doc_id).map(|entry| entry.value().clone()) else {
                    continue;
                };
                if hub.inflight.insert(doc_id.clone(), ()).is_some() {
                    // A bake for this doc is already debouncing/in flight; its
                    // trailing check will pick up this update.
                    continue;
                }
                // Documents bake independently: one document's 3–10 s debounce
                // must not stall every other document's save.
                let task_hub = hub.clone();
                let task_doc = doc_id.clone();
                tokio::spawn(async move {
                    let _guard = InflightGuard {
                        hub: task_hub.clone(),
                        doc_id: task_doc.clone(),
                    };
                    if let Err(error) = task_hub.debounce_and_bake(slot.clone()).await {
                        tracing::warn!(doc_id = %task_doc, %error, "bake failed");
                    }
                    drop(_guard);
                    if slot.has_pending() {
                        task_hub.trigger_bake(&task_doc);
                    }
                });
            }
        });
    }

    pub fn docs(&self) -> &DashMap<String, Arc<DocSlot>> {
        &self.docs
    }

    pub fn guard(&self) -> &Arc<WatcherGuard> {
        &self.guard
    }

    pub fn pool(&self) -> &SqlitePool {
        &self.pool
    }

    pub async fn open_doc(&self, doc_id: &str) -> Result<Arc<DocSlot>, HubError> {
        if let Some(slot) = self.docs.get(doc_id) {
            return Ok(slot.value().clone());
        }
        let row = doc_index::get_doc(&self.pool, doc_id)
            .await?
            .ok_or(HubError::NotFound)?;
        if row.status == "quarantined" {
            return Err(HubError::Unavailable(
                row.quarantined_reason
                    .unwrap_or_else(|| "document is quarantined".to_string()),
            ));
        }
        let path = PathBuf::from(&row.path);
        let read_path = path.clone();
        let loaded = tokio::task::spawn_blocking(move || source::read(&read_path))
            .await
            .map_err(|error| HubError::Io(std::io::Error::other(error.to_string())))??;
        let (bytes, pages) = (loaded.bytes, loaded.pages);

        let doc = Doc::new();
        if let Some(snapshot_bytes) = snapshot::load_snapshot(&self.pool, doc_id).await? {
            if let Err(error) = snapshot::hydrate(&doc, &snapshot_bytes) {
                tracing::warn!(%doc_id, %error, "discarding corrupt CRDT snapshot");
            }
        }
        schema::set_meta(&doc, doc_id);

        let meta = DocMeta {
            epoch: row.epoch as u32,
            ink_rev: row.ink_rev as u64,
            page_count: pages.len() as u16,
            pdf_size: bytes.len() as u64,
            page_box_sig: page_box_sig(&pages),
            status: row.status.clone(),
        };
        let (tx, _) = broadcast::channel(256);
        let slot = Arc::new(DocSlot::new(
            doc_id.to_string(),
            path.clone(),
            doc,
            meta,
            tx,
        ));

        self.evict_if_needed();
        self.by_path.insert(path, doc_id.to_string());
        self.docs.insert(doc_id.to_string(), slot.clone());
        let _ = crate::doc_index::replace_pages(&self.pool, doc_id, &pages).await;
        Ok(slot)
    }

    fn evict_if_needed(&self) {
        if self.docs.len() < self.max_active_docs {
            return;
        }
        let victim = self
            .docs
            .iter()
            .find(|entry| entry.value().subscriber_count() == 0 && !entry.value().has_pending())
            .map(|entry| (entry.key().clone(), entry.value().path()));
        if let Some((doc_id, path)) = victim {
            self.docs.remove(&doc_id);
            self.by_path.remove(&path);
            self.external_seen.remove(&path);
            tracing::info!(%doc_id, "evicted idle document from memory");
        }
    }

    pub async fn debounce_and_bake(&self, slot: Arc<DocSlot>) -> anyhow::Result<()> {
        let start = Instant::now();
        let mut last_generation = slot.generation();
        loop {
            let remaining = Duration::from_secs(10).saturating_sub(start.elapsed());
            if remaining.is_zero() {
                break;
            }
            let wait = Duration::from_secs(3).min(remaining);
            sleep(wait).await;
            let generation = slot.generation();
            if generation == last_generation {
                break;
            }
            last_generation = generation;
        }
        self.run_bake(slot, false).await?;
        Ok(())
    }

    pub async fn run_bake(&self, slot: Arc<DocSlot>, force: bool) -> Result<DocMeta, HubError> {
        let _writer = slot.bake_lock.lock().await;
        let meta_before = slot.meta.read().await.clone();
        if meta_before.status != "live" && meta_before.status != "dirty" {
            return Err(HubError::Unavailable(meta_before.status));
        }
        let generation = slot.generation();
        if generation == 0 && !force {
            return Ok(meta_before);
        }

        let (strokes, texts, tombstones) = {
            let doc = slot.doc.read().await;
            (
                schema::read_live_strokes(&doc),
                schema::read_live_texts(&doc),
                schema::read_tombstones(&doc),
            )
        };
        let next_rev = meta_before.ink_rev + 1;
        tracing::debug!(
            doc_id = %slot.doc_id,
            strokes = strokes.len(),
            texts = texts.len(),
            tombstones = tombstones.len(),
            rev = next_rev,
            "bake reconcile"
        );
        let input = BakeInput {
            doc_id: slot.doc_id.clone(),
            path: slot.path(),
            epoch: meta_before.epoch,
            ink_rev: next_rev,
            strokes,
            texts,
            tombstones: tombstones.into_iter().collect(),
        };
        let outcome = pdf_baker::bake(&self.pool, &self.guard, input).await?;

        {
            let mut meta = slot.meta.write().await;
            meta.ink_rev = next_rev;
            meta.pdf_size = outcome.byte_size;
            meta.page_count = outcome.page_count as u16;
            meta.page_box_sig = outcome.page_box_sig.clone();
            meta.status = "live".to_string();
        }
        {
            let doc = slot.doc.read().await;
            let _ = snapshot::save_snapshot(&self.pool, &slot.doc_id, &doc).await;
        }

        if slot.generation() == generation {
            slot.dirty_gen.store(0, Ordering::SeqCst);
            slot.dirty_since_ms.store(0, Ordering::SeqCst);
        }

        let meta = slot.meta.read().await.clone();
        slot.broadcast(ServerFrame::DocEvent {
            epoch: meta.epoch,
            kind: crate::ws::protocol::doc_event::BAKE_COMPLETED,
            page_count: meta.page_count,
            pdf_size: meta.pdf_size,
            ink_rev: meta.ink_rev,
            message: String::new(),
        })
        .await;
        Ok(meta)
    }

    pub fn trigger_bake(&self, doc_id: &str) {
        let _ = self.bake_tx.send(doc_id.to_string());
    }

    /// Update a loaded slot's canonical path after `by-path` rebinds a vault
    /// document. Returns true when the path changed. The caller must schedule a
    /// forced bake: the new host file may still contain the previous revision.
    pub fn rebind_path(&self, doc_id: &str, path: &Path) -> bool {
        let Some(slot) = self.docs.get(doc_id).map(|entry| entry.value().clone()) else {
            return false;
        };
        let old = slot.path();
        if old == path {
            return false;
        }
        slot.set_path(path.to_path_buf());
        self.by_path.remove(&old);
        self.by_path.insert(path.to_path_buf(), doc_id.to_string());
        slot.bump_dirty();
        true
    }

    /// Announce a newly published client build to every open document session.
    pub async fn broadcast_update(&self, version: &str) {
        for entry in self.docs.iter() {
            let slot = entry.value();
            let epoch = slot.meta.read().await.epoch;
            slot.broadcast(ServerFrame::DocEvent {
                epoch,
                kind: crate::ws::protocol::doc_event::UPDATE_AVAILABLE,
                page_count: 0,
                pdf_size: 0,
                ink_rev: 0,
                message: version.to_string(),
            })
            .await;
        }
    }

    pub async fn flush(&self, doc_id: &str, force: bool) -> Result<DocMeta, HubError> {
        let slot = self.open_doc(doc_id).await?;
        self.run_bake(slot, force).await
    }

    /// Handle a filesystem event. Self-writes are dropped; external writes bump
    /// the epoch, refresh geometry and trigger a reconciliation bake.
    pub async fn handle_external_path(&self, path: PathBuf) {
        let canonical = match path.canonicalize() {
            Ok(canonical) => canonical,
            Err(_) => {
                if let Some(doc_id) = self.by_path.get(&path).map(|entry| entry.value().clone()) {
                    if let Ok(slot) = self.open_doc(&doc_id).await {
                        let mut meta = slot.meta.write().await;
                        meta.status = "missing".to_string();
                        let snapshot = meta.clone();
                        drop(meta);
                        slot.broadcast(ServerFrame::DocEvent {
                            epoch: snapshot.epoch,
                            kind: crate::ws::protocol::doc_event::FILE_MISSING,
                            page_count: snapshot.page_count,
                            pdf_size: snapshot.pdf_size,
                            ink_rev: snapshot.ink_rev,
                            message: "file disappeared".to_string(),
                        })
                        .await;
                    }
                }
                return;
            }
        };

        if let Some(doc_id) = self
            .by_path
            .get(&canonical)
            .map(|entry| entry.value().clone())
        {
            match self.guard.classify(&canonical) {
                WriteClass::SelfWrite | WriteClass::DuplicateSelfWrite => {}
                WriteClass::Missing => {}
                WriteClass::External(observed) => {
                    self.on_external_write(&doc_id, &canonical, observed).await;
                }
            }
            return;
        }

        // A new PDF appeared under a watch root: index it lazily.
        if canonical
            .extension()
            .map(|ext| ext.eq_ignore_ascii_case("pdf"))
            .unwrap_or(false)
        {
            let max = 2 * 1024 * 1024 * 1024;
            if let Ok(inspected) = doc_index::inspect_file(&canonical, max) {
                if let Ok(row) =
                    doc_index::upsert_doc_scoped(&self.pool, &inspected, &self.owner_id, None).await
                {
                    tracing::info!(doc_id = %row.doc_id, "indexed new document from watcher");
                }
            }
        }
    }

    async fn on_external_write(&self, doc_id: &str, path: &Path, observed: ObservedSignature) {
        tracing::warn!(
            %doc_id,
            path = %path.display(),
            size = observed.size,
            "external write detected"
        );
        let Ok(slot) = self.open_doc(doc_id).await else {
            return;
        };
        if let Some(previous) = self.external_seen.get(path) {
            if *previous == observed {
                return;
            }
        }
        self.external_seen
            .insert(path.to_path_buf(), observed.clone());
        // Recompute page geometry from the new file state without blocking a
        // Tokio worker on PDF parsing.
        let read_path = path.to_path_buf();
        let inspected = tokio::task::spawn_blocking(move || source::read(&read_path).ok())
            .await
            .ok()
            .flatten();
        if let Some(loaded) = inspected {
            let (bytes, pages) = (loaded.bytes, loaded.pages);
            let sig = page_box_sig(&pages);
            let mut meta = slot.meta.write().await;
            let page_count_changed = meta.page_count as usize != pages.len();
            meta.epoch = meta.epoch.saturating_add(1);
            meta.page_count = pages.len() as u16;
            meta.pdf_size = bytes.len() as u64;
            meta.page_box_sig = sig;
            let epoch = meta.epoch;
            let ink_rev = meta.ink_rev;
            let page_count = meta.page_count;
            let pdf_size = meta.pdf_size;
            drop(meta);
            if let Err(error) = doc_index::set_epoch(&self.pool, doc_id, epoch).await {
                tracing::warn!(%doc_id, %epoch, %error, "failed to persist epoch");
            }
            let kind = if page_count_changed {
                crate::ws::protocol::doc_event::GEOMETRY_CHANGED
            } else {
                crate::ws::protocol::doc_event::EXTERNAL_MODIFIED
            };
            slot.broadcast(ServerFrame::DocEvent {
                epoch,
                kind,
                page_count,
                pdf_size,
                ink_rev,
                message: "external modification detected".to_string(),
            })
            .await;
        }
        // Full reconcile: append() skips annotations that survived and re-adds
        // any annotation the external tool dropped.
        slot.bump_dirty();
        let _ = self.bake_tx.send(doc_id.to_string());
    }

    /// 30 s safety net for platforms where inotify/FSEvents drops events.
    pub async fn poll_once(&self) {
        let entries: Vec<(String, PathBuf)> = self
            .docs
            .iter()
            .map(|entry| (entry.key().clone(), entry.value().path()))
            .collect();
        for (doc_id, path) in entries {
            let Some(last) = self.guard.last_written(&path) else {
                continue;
            };
            match ObservedSignature::from_path(&path) {
                Ok(observed) if observed == last => {}
                Ok(observed) => {
                    if self.docs.contains_key(&doc_id) {
                        self.handle_external_path(path.clone()).await;
                        let _ = observed;
                    }
                }
                Err(_) => self.handle_external_path(path).await,
            }
        }
    }
}

//! Cross-device "open document at page" control plane.
//!
//! The PDF/CRDT WebSocket only exists while a document is open, so it cannot
//! wake a client sitting in the library. This module provides a separate,
//! long-lived control channel:
//!
//! * clients connect to `/api/v1/control/ws?client=<name>&kind=pc|android`
//! * an external tool (Obsidian, a script, another client) POSTs an open
//!   request to `/api/v1/control/open`
//! * the server pushes `{"type":"open","doc_id":...,"page":N}` to matching
//!   online clients, or keeps it for a short TTL if none are online.
//!
//! A page is a 1-based PDF page index, exactly matching the page selector in
//! the UI and `/manifest`.

use crate::auth::AuthUser;
use crate::doc_index;
use crate::error::ApiError;
use crate::state::AppState;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Extension, Query, State};
use axum::response::Response;
use axum::Json;
use bytes::Bytes;
use dashmap::DashMap;
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{HashSet, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;
use tokio::time::{interval, MissedTickBehavior};
use uuid::Uuid;

const PENDING_TTL: Duration = Duration::from_secs(300);
const MAX_PENDING: usize = 128;
const REQUEST_TTL: Duration = Duration::from_secs(3600);
const MAX_REQUESTS: usize = 512;

fn connection_key(user_id: &str, client: &str) -> String {
    format!("{user_id}|{client}")
}

#[derive(Clone)]
struct RequestRecord {
    user_id: String,
    request_id: String,
    doc_id: String,
    page: u32,
    target: String,
    intent: String,
    created: Instant,
    delivered: usize,
    state: String,
}

fn request_rank(state: &str) -> u8 {
    match state {
        "queued" => 0,
        "delivered" => 1,
        "opened" => 2,
        "editing" => 3,
        "ended" => 4,
        _ => 0,
    }
}

#[derive(Clone)]
pub struct ControlHub {
    inner: Arc<Inner>,
}

struct Inner {
    connections: DashMap<String, Connection>,
    next_generation: AtomicU64,
    pending: Mutex<VecDeque<PendingOpen>>,
    requests: DashMap<String, RequestRecord>,
}

struct Connection {
    user_id: String,
    client: String,
    generation: u64,
    kind: String,
    tx: mpsc::UnboundedSender<Value>,
}

#[derive(Clone)]
struct PendingOpen {
    user_id: String,
    request_id: String,
    doc_id: String,
    page: u32,
    target: String,
    intent: String,
    rect: Option<[f64; 4]>,
    source: Option<String>,
    created: Instant,
    delivered: HashSet<String>,
}

impl PendingOpen {
    fn command(&self) -> Value {
        json!({
            "type": "open",
            "request_id": self.request_id,
            "doc_id": self.doc_id,
            "page": self.page,
            "target": self.target,
            "intent": self.intent,
            "rect": self.rect,
            "source": self.source,
        })
    }
}

impl ControlHub {
    pub fn new() -> Self {
        Self {
            inner: Arc::new(Inner {
                connections: DashMap::new(),
                next_generation: AtomicU64::new(1),
                pending: Mutex::new(VecDeque::new()),
                requests: DashMap::new(),
            }),
        }
    }

    /// Registers a control connection and returns pending requests targeted to
    /// it. The generation guards against an old keep-alive loop removing a
    /// newer connection with the same client name.
    fn register(
        &self,
        user_id: &str,
        client: &str,
        kind: &str,
        tx: mpsc::UnboundedSender<Value>,
    ) -> (u64, Vec<Value>) {
        let generation = self.inner.next_generation.fetch_add(1, Ordering::Relaxed);
        let key = connection_key(user_id, client);
        self.inner.connections.insert(
            key,
            Connection {
                user_id: user_id.to_string(),
                client: client.to_string(),
                generation,
                kind: kind.to_string(),
                tx: tx.clone(),
            },
        );

        let now = Instant::now();
        let mut pending = self.inner.pending.lock().expect("control pending mutex");
        let mut deliver = Vec::new();
        let mut keep = VecDeque::with_capacity(pending.len());
        while let Some(mut item) = pending.pop_front() {
            if now.duration_since(item.created) > PENDING_TTL {
                continue;
            }
            if item.user_id == user_id
                && target_matches(&item.target, client, kind)
                && item.delivered.insert(client.to_string())
            {
                deliver.push(item.command());
                self.mark_delivered(&item.request_id);
            }
            keep.push_back(item);
        }
        *pending = keep;
        (generation, deliver)
    }

    fn unregister(&self, user_id: &str, client: &str, generation: u64) {
        let key = connection_key(user_id, client);
        let should_remove = self
            .inner
            .connections
            .get(&key)
            .map(|entry| entry.generation == generation)
            .unwrap_or(false);
        if should_remove {
            self.inner.connections.remove(&key);
        }
    }

    /// Pushes to online clients. If none match, queues for a later reconnect.
    // These fields mirror the public open request one-to-one.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn publish(
        &self,
        user_id: &str,
        request_id: &str,
        doc_id: &str,
        page: u32,
        target: &str,
        intent: &str,
        rect: Option<[f64; 4]>,
        source: Option<&str>,
    ) -> (usize, bool) {
        let command = json!({
            "type": "open",
            "request_id": request_id,
            "doc_id": doc_id,
            "page": page,
            "target": target,
            "intent": intent,
            "rect": rect,
            "source": source,
        });
        let mut delivered = 0usize;
        for entry in self.inner.connections.iter() {
            if entry.user_id == user_id
                && target_matches(target, &entry.client, &entry.kind)
                && entry.tx.send(command.clone()).is_ok()
            {
                delivered += 1;
            }
        }
        self.note_request(
            user_id,
            request_id,
            doc_id,
            page,
            target,
            intent,
            delivered,
            if delivered > 0 { "delivered" } else { "queued" },
        );
        if delivered > 0 {
            return (delivered, false);
        }

        let now = Instant::now();
        let mut pending = self.inner.pending.lock().expect("control pending mutex");
        pending.retain(|item| now.duration_since(item.created) <= PENDING_TTL);
        while pending.len() >= MAX_PENDING {
            pending.pop_front();
        }
        pending.push_back(PendingOpen {
            user_id: user_id.to_string(),
            request_id: request_id.to_string(),
            doc_id: doc_id.to_string(),
            page,
            target: target.to_string(),
            intent: intent.to_string(),
            rect,
            source: source.map(str::to_string),
            created: now,
            delivered: HashSet::new(),
        });
        (0, true)
    }

    #[allow(clippy::too_many_arguments)]
    fn note_request(
        &self,
        user_id: &str,
        request_id: &str,
        doc_id: &str,
        page: u32,
        target: &str,
        intent: &str,
        delivered: usize,
        state: &str,
    ) {
        self.prune_requests();
        self.inner.requests.insert(
            request_id.to_string(),
            RequestRecord {
                user_id: user_id.to_string(),
                request_id: request_id.to_string(),
                doc_id: doc_id.to_string(),
                page,
                target: target.to_string(),
                intent: intent.to_string(),
                created: Instant::now(),
                delivered,
                state: state.to_string(),
            },
        );
    }

    fn prune_requests(&self) {
        let now = Instant::now();
        self.inner
            .requests
            .retain(|_, record| now.duration_since(record.created) <= REQUEST_TTL);
        while self.inner.requests.len() >= MAX_REQUESTS {
            let key = self
                .inner
                .requests
                .iter()
                .min_by_key(|entry| entry.created)
                .map(|entry| entry.key().clone());
            let Some(key) = key else { break };
            self.inner.requests.remove(&key);
        }
    }

    fn mark_delivered(&self, request_id: &str) {
        if let Some(mut record) = self.inner.requests.get_mut(request_id) {
            record.delivered = record.delivered.saturating_add(1);
            if request_rank(&record.state) < request_rank("delivered") {
                record.state = "delivered".to_string();
            }
        }
    }

    pub fn request_status(&self, request_id: &str, user_id: &str, admin: bool) -> Option<Value> {
        self.prune_requests();
        let record = self.inner.requests.get(request_id)?.clone();
        if !admin && record.user_id != user_id {
            return None;
        }
        Some(json!({
            "request_id": record.request_id,
            "doc_id": record.doc_id,
            "page": record.page,
            "target": record.target,
            "intent": record.intent,
            "state": record.state,
            "delivered": record.delivered,
            "age_ms": record.created.elapsed().as_millis() as u64,
        }))
    }

    pub fn update_request_status(
        &self,
        request_id: &str,
        status: &str,
        user_id: &str,
        admin: bool,
    ) -> Option<Value> {
        self.prune_requests();
        let mut record = self.inner.requests.get_mut(request_id)?;
        if !admin && record.user_id != user_id {
            return None;
        }
        if request_rank(status) == 0 && status != "queued" {
            return None;
        }
        if request_rank(status) >= request_rank(&record.state) {
            record.state = status.to_string();
        }
        Some(json!({
            "request_id": record.request_id,
            "state": record.state,
        }))
    }

    fn clients(&self, user_id: &str, admin: bool) -> Vec<(String, String)> {
        self.inner
            .connections
            .iter()
            .filter(|entry| admin || entry.user_id == user_id)
            .map(|entry| (entry.client.clone(), entry.kind.clone()))
            .collect()
    }
}

impl Default for ControlHub {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Debug, Deserialize)]
pub struct ControlQuery {
    pub client: Option<String>,
    pub kind: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct OpenRequest {
    pub doc_id: String,
    #[serde(default = "default_page")]
    pub page: u32,
    #[serde(default)]
    pub target: String,
    #[serde(default)]
    pub intent: Option<String>,
    #[serde(default)]
    pub rect: Option<[f64; 4]>,
    #[serde(default)]
    pub source: Option<String>,
}

fn default_page() -> u32 {
    1
}

pub async fn open(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Json(request): Json<OpenRequest>,
) -> Result<Json<Value>, ApiError> {
    let doc_id = normalize_doc_id(&request.doc_id)?;
    let row = doc_index::get_doc(&state.pool, &doc_id)
        .await?
        .ok_or_else(|| ApiError::NotFound(format!("doc {doc_id} not indexed")))?;
    if row.owner_id != auth.user_id {
        return Err(ApiError::NotFound(format!("doc {doc_id} not indexed")));
    }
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
    if let Some(rect) = request.rect {
        if rect.iter().any(|value| !value.is_finite()) {
            return Err(ApiError::BadRequest(
                "rect must contain finite numbers".to_string(),
            ));
        }
    }
    let target = normalize_target(&request.target)?;
    let intent = normalize_intent(request.intent.as_deref())?;
    let source = request.source.as_deref().map(|value| {
        value
            .trim()
            .chars()
            .filter(|ch| !ch.is_control())
            .take(120)
            .collect::<String>()
    });
    let request_id = Uuid::now_v7().to_string();
    let (delivered, queued) = state.control.publish(
        &auth.user_id,
        &request_id,
        &doc_id,
        page,
        &target,
        &intent,
        request.rect,
        source.as_deref(),
    );
    tracing::info!(
        %doc_id,
        page,
        target = %target,
        intent = %intent,
        delivered,
        queued,
        "control open request"
    );
    Ok(Json(json!({
        "ok": true,
        "request_id": request_id,
        "doc_id": doc_id,
        "page": page,
        "target": target,
        "intent": intent,
        "delivered": delivered,
        "queued": queued,
    })))
}

#[derive(Debug, Deserialize)]
pub struct RequestStatusUpdate {
    pub status: String,
    #[serde(default)]
    pub client_id: Option<String>,
}

pub async fn request_status(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    axum::extract::Path(request_id): axum::extract::Path<String>,
) -> Result<Json<Value>, ApiError> {
    state
        .control
        .request_status(&request_id, &auth.user_id, auth.is_admin())
        .map(Json)
        .ok_or_else(|| ApiError::NotFound("control request not found or expired".to_string()))
}

pub async fn update_request_status(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    axum::extract::Path(request_id): axum::extract::Path<String>,
    Json(update): Json<RequestStatusUpdate>,
) -> Result<Json<Value>, ApiError> {
    let status = update.status.trim().to_ascii_lowercase();
    if !matches!(status.as_str(), "opened" | "editing" | "ended") {
        return Err(ApiError::BadRequest(
            "status must be opened, editing or ended".to_string(),
        ));
    }
    let client = update.client_id.as_deref().map(|value| {
        value
            .trim()
            .chars()
            .filter(|ch| !ch.is_control())
            .take(120)
            .collect::<String>()
    });
    tracing::debug!(%request_id, %status, client = ?client, "control request status");
    state
        .control
        .update_request_status(&request_id, &status, &auth.user_id, auth.is_admin())
        .map(Json)
        .ok_or_else(|| ApiError::NotFound("control request not found or expired".to_string()))
}

pub async fn clients(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
) -> Json<Value> {
    let clients: Vec<Value> = state
        .control
        .clients(&auth.user_id, auth.is_admin())
        .into_iter()
        .map(|(client, kind)| json!({"client": client, "kind": kind}))
        .collect();
    Json(json!({"clients": clients}))
}

pub async fn ws(
    State(state): State<Arc<AppState>>,
    Extension(auth): Extension<AuthUser>,
    Query(query): Query<ControlQuery>,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let client = normalize_client(query.client.as_deref().unwrap_or("unknown"))?;
    let kind = normalize_kind(query.kind.as_deref().unwrap_or("pc"))?;
    let user_id = auth.user_id;
    Ok(ws.on_upgrade(move |socket| session(state, user_id, client, kind, socket)))
}

async fn session(
    state: Arc<AppState>,
    user_id: String,
    client: String,
    kind: String,
    socket: WebSocket,
) {
    let (tx, mut rx) = mpsc::unbounded_channel::<Value>();
    let (generation, pending) = state.control.register(&user_id, &client, &kind, tx);
    let (mut sender, mut receiver) = socket.split();
    tracing::info!(%client, %kind, pending = pending.len(), "control ws connected");

    if send_json(
        &mut sender,
        json!({"type": "hello", "client": client, "kind": kind}),
    )
    .await
    .is_err()
    {
        state.control.unregister(&user_id, &client, generation);
        return;
    }
    for command in pending {
        if send_json(&mut sender, command).await.is_err() {
            state.control.unregister(&user_id, &client, generation);
            return;
        }
    }

    let mut ticker = interval(Duration::from_secs(20));
    ticker.set_missed_tick_behavior(MissedTickBehavior::Skip);
    loop {
        tokio::select! {
            outbound = rx.recv() => {
                match outbound {
                    Some(value) => {
                        if send_json(&mut sender, value).await.is_err() {
                            break;
                        }
                    }
                    None => break,
                }
            }
            incoming = receiver.next() => {
                match incoming {
                    Some(Ok(Message::Text(text))) => {
                        if text.trim().eq_ignore_ascii_case("ping") {
                            if send_json(&mut sender, json!({"type": "pong"})).await.is_err() {
                                break;
                            }
                        } else if text.trim().eq_ignore_ascii_case("close") {
                            break;
                        }
                    }
                    Some(Ok(Message::Ping(payload))) => {
                        if sender.send(Message::Pong(payload)).await.is_err() {
                            break;
                        }
                    }
                    Some(Ok(Message::Close(_))) | None => break,
                    Some(Err(error)) => {
                        tracing::debug!(%client, %error, "control ws receive error");
                        break;
                    }
                    _ => {}
                }
            }
            _ = ticker.tick() => {
                if sender
                    .send(Message::Ping(Bytes::from_static(b"inklayer")))
                    .await
                    .is_err()
                {
                    break;
                }
            }
        }
    }
    state.control.unregister(&user_id, &client, generation);
    tracing::info!(%client, "control ws disconnected");
}

async fn send_json(
    sender: &mut futures_util::stream::SplitSink<WebSocket, Message>,
    value: Value,
) -> Result<(), axum::Error> {
    sender
        .send(Message::Text(value.to_string().into()))
        .await
        .map(|_| ())
}

fn normalize_doc_id(raw: &str) -> Result<String, ApiError> {
    crate::doc_index::normalize_doc_id(raw)
        .ok_or_else(|| ApiError::BadRequest("doc_id must be 64 hexadecimal characters".to_string()))
}

fn normalize_client(raw: &str) -> Result<String, ApiError> {
    let value = raw.trim().to_ascii_lowercase();
    if value.is_empty()
        || value.len() > 80
        || !value
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.'))
    {
        return Err(ApiError::BadRequest(
            "client must be 1-80 chars of [a-z0-9._-]".to_string(),
        ));
    }
    Ok(value)
}

fn normalize_kind(raw: &str) -> Result<String, ApiError> {
    let value = raw.trim().to_ascii_lowercase();
    let kind = match value.as_str() {
        "pc" | "desktop" | "windows" | "macos" | "linux" => "pc",
        "android" => "android",
        "ios" | "ipad" => "ios",
        _ => {
            return Err(ApiError::BadRequest(
                "kind must be pc, android or ios".to_string(),
            ))
        }
    };
    Ok(kind.to_string())
}

pub(crate) fn normalize_intent(raw: Option<&str>) -> Result<String, ApiError> {
    match raw.unwrap_or("edit").trim().to_ascii_lowercase().as_str() {
        "" | "edit" | "write" => Ok("edit".to_string()),
        "view" | "read" | "open" => Ok("view".to_string()),
        _ => Err(ApiError::BadRequest(
            "intent must be edit or view".to_string(),
        )),
    }
}

pub(crate) fn normalize_target(raw: &str) -> Result<String, ApiError> {
    let value = raw.trim().to_ascii_lowercase();
    if value.is_empty() {
        return Ok("all".to_string());
    }
    if value.len() > 80
        || !value
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.' | '*'))
    {
        return Err(ApiError::BadRequest(
            "target must be all, pc, android, ios or a client name".to_string(),
        ));
    }
    Ok(value)
}

fn target_matches(target: &str, client: &str, kind: &str) -> bool {
    let target = target.trim().to_ascii_lowercase();
    if target.is_empty() || matches!(target.as_str(), "all" | "any" | "*") {
        return true;
    }
    match target.as_str() {
        "pc" | "desktop" | "windows" => kind == "pc",
        "android" => kind == "android",
        "ios" | "ipad" => kind == "ios",
        other => client.eq_ignore_ascii_case(other),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn target_matching_is_page_safe() {
        assert!(target_matches("", "device-a", "pc"));
        assert!(target_matches("all", "device-a", "android"));
        assert!(target_matches("pc", "device-a", "pc"));
        assert!(!target_matches("pc", "device-a", "android"));
        assert!(target_matches("device-a", "device-a", "android"));
        assert!(!target_matches("device-b", "device-a", "android"));
    }

    #[test]
    fn control_request_status_advances_monotonically() {
        let hub = ControlHub::new();
        let (delivered, queued) = hub.publish(
            "local",
            "req-1",
            &"a".repeat(64),
            2,
            "device-missing",
            "edit",
            None,
            Some("test"),
        );
        assert_eq!(delivered, 0);
        assert!(queued);
        let queued_status = hub.request_status("req-1", "local", true).unwrap();
        assert_eq!(queued_status["state"], "queued");
        assert!(hub
            .update_request_status("req-1", "opened", "local", true)
            .is_some());
        assert!(hub
            .update_request_status("req-1", "editing", "local", true)
            .is_some());
        assert!(hub
            .update_request_status("req-1", "ended", "local", true)
            .is_some());
        // An older state must not move the request backwards.
        assert!(hub
            .update_request_status("req-1", "opened", "local", true)
            .is_some());
        assert_eq!(
            hub.request_status("req-1", "local", true).unwrap()["state"],
            "ended"
        );
    }

    #[test]
    fn validates_doc_ids_and_clients() {
        assert!(normalize_doc_id(&"a".repeat(64)).is_ok());
        assert!(normalize_doc_id("abc").is_err());
        assert!(normalize_client("device-abc_1").is_ok());
        assert!(normalize_client("device/abc").is_err());
        assert_eq!(normalize_target("").unwrap(), "all");
        assert_eq!(normalize_intent(None).unwrap(), "edit");
        assert_eq!(normalize_intent(Some("view")).unwrap(), "view");
        assert!(normalize_intent(Some("delete")).is_err());
    }
}

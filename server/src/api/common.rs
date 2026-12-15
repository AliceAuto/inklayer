//! Shared HTTP handler building blocks.
//!
//! Handlers used to repeat the same three steps: load an owner-scoped document
//! row, open/rebind its CRDT slot, then mutate-broadcast-bake. Keeping those
//! steps here means authorization and the write ordering live in exactly one
//! place, and a new handler cannot accidentally skip the bake trigger.

use crate::crdt::schema;
use crate::doc_index::{self, DocRow};
use crate::error::ApiError;
use crate::state::AppState;
use crate::sync_hub::{DocSlot, HubError, ServerFrame};
use std::sync::Arc;
use yrs::Doc;

/// Load a document row and enforce single-owner visibility. Both "missing" and
/// "owned by someone else" return 404 so ownership cannot be probed.
pub(crate) async fn load_owned_doc(
    state: &AppState,
    user_id: &str,
    doc_id: &str,
) -> Result<DocRow, ApiError> {
    let row = doc_index::get_doc(&state.pool, doc_id)
        .await?
        .ok_or_else(|| ApiError::NotFound(format!("doc {doc_id} not indexed")))?;
    if row.owner_id != user_id {
        return Err(ApiError::NotFound(format!("doc {doc_id} not indexed")));
    }
    Ok(row)
}

/// Open the in-memory slot for `row` and rebind it when the host path moved
/// (vault rebind, external import). CRDT history is keyed by doc id, so a path
/// change must never reload or drop the replica.
pub(crate) async fn open_doc_slot(
    state: &AppState,
    row: &DocRow,
) -> Result<Arc<DocSlot>, ApiError> {
    let slot = state
        .hub
        .open_doc(&row.doc_id)
        .await
        .map_err(map_hub_error)?;
    let canonical = std::path::PathBuf::from(&row.path);
    if slot.path() != canonical {
        state.hub.rebind_path(&row.doc_id, &canonical);
    }
    Ok(slot)
}

/// Load + authorize + open in one call for handlers that only need the slot.
pub(crate) async fn open_owned_slot(
    state: &AppState,
    user_id: &str,
    doc_id: &str,
) -> Result<Arc<DocSlot>, ApiError> {
    let row = load_owned_doc(state, user_id, doc_id).await?;
    open_doc_slot(state, &row).await
}

/// Run one CRDT mutation under the write lock, then publish the resulting
/// update and schedule the debounced bake. The closure is the only code that
/// touches the replica, so every mutation path shares one diff/publish order.
pub(crate) async fn apply_and_publish<F>(
    state: &AppState,
    slot: &DocSlot,
    doc_id: &str,
    mutate: F,
) -> Result<(), ApiError>
where
    F: FnOnce(&Doc) -> Result<(), ApiError>,
{
    let update = {
        let doc = slot.doc.write().await;
        let before = schema::state_vector(&doc);
        mutate(&doc)?;
        schema::diff_from_state_vector(&doc, &before)
            .map_err(|error| ApiError::Internal(error.into()))?
    };
    slot.bump_dirty();
    slot.broadcast(ServerFrame::Update(update)).await;
    state.hub.trigger_bake(doc_id);
    Ok(())
}

/// Canonical public doc id (`[0-9a-f]{64}`). Shared by HTTP, control and
/// landing-page handlers so validation cannot drift between entry points.
pub(crate) fn normalize_doc_id(raw: &str) -> Result<String, ApiError> {
    doc_index::normalize_doc_id(raw)
        .ok_or_else(|| ApiError::BadRequest("doc_id must be 64 hexadecimal characters".to_string()))
}

/// Map hub failures onto the HTTP error model. NotFound is deliberately
/// distinct from Unavailable: the latter is a recoverable conflict (for
/// example a quarantined or missing host file), not a routing error.
pub(crate) fn map_hub_error(error: HubError) -> ApiError {
    match error {
        HubError::NotFound => ApiError::NotFound("document not found".to_string()),
        HubError::Unavailable(message) => ApiError::Conflict(message),
        other => ApiError::Internal(anyhow::Error::new(other)),
    }
}

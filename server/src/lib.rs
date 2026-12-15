//! Vessel PDF server library: PDF bake pipeline, CRDT sync hub, render pool and
//! HTTP/WebSocket API. The binary (`main.rs`) is a thin bootstrap around this.

pub mod api;
pub mod auth;
pub mod config;
pub mod control;
pub mod crdt;
pub mod doc_index;
pub mod error;
pub mod link_signing;
pub mod pdf;
pub mod pdf_baker;
pub mod render_pool;
pub mod sessions;
pub mod state;
pub mod store;
pub mod sync_hub;
pub mod vaults;
pub mod watcher_guard;
pub mod ws;

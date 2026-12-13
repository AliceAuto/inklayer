//! Shared ink model and CRDT schema.
//!
//! This crate is the single source of truth for the record types persisted in
//! the yrs document and for the v1 schema helpers. The server re-exports these
//! through its `pdf` and `crdt` modules so existing call paths are unchanged.

pub mod crdt;
pub mod model;

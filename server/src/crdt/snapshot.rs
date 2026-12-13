//! CRDT snapshot persistence (SQLite). The server keeps the authoritative yrs
//! document in memory; snapshots make restarts cheap and let offline clients
//! catch up via state-vector diffs.

use sqlx::SqlitePool;
use yrs::updates::decoder::Decode as _;
use yrs::{Doc, ReadTxn, Transact, Update};

pub async fn save_snapshot(pool: &SqlitePool, doc_id: &str, doc: &Doc) -> sqlx::Result<()> {
    let bytes = crate::crdt::schema::encode_full_state(doc);
    sqlx::query(
        "INSERT INTO crdt_snapshots(doc_id, state, updated_at)
         VALUES (?1, ?2, ?3)
         ON CONFLICT(doc_id) DO UPDATE SET state = excluded.state, updated_at = excluded.updated_at",
    )
    .bind(doc_id)
    .bind(bytes)
    .bind(crate::pdf::appearance::now_ms())
    .execute(pool)
    .await?;
    Ok(())
}

pub async fn load_snapshot(pool: &SqlitePool, doc_id: &str) -> sqlx::Result<Option<Vec<u8>>> {
    let row: Option<(Vec<u8>,)> =
        sqlx::query_as("SELECT state FROM crdt_snapshots WHERE doc_id = ?1")
            .bind(doc_id)
            .fetch_optional(pool)
            .await?;
    Ok(row.map(|(state,)| state))
}

pub fn hydrate(doc: &Doc, bytes: &[u8]) -> Result<(), yrs::encoding::read::Error> {
    let update = Update::decode_v1(bytes)?;
    let mut txn = doc.transact_mut();
    txn.apply_update(update);
    Ok(())
}

/// Snapshot a document while holding only a read transaction.
pub fn snapshot_bytes(doc: &Doc) -> Vec<u8> {
    let txn = doc.transact();
    txn.encode_state_as_update_v1(&yrs::StateVector::default())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::crdt::schema::{encode_full_state, insert_stroke, read_live_strokes, state_vector};
    use crate::pdf::appearance::{StrokeRecord, Tool};
    use crate::pdf::ink_geom::InkPoint;

    #[test]
    fn hydrate_preserves_state_vector() {
        let source = Doc::new();
        insert_stroke(
            &source,
            &StrokeRecord {
                id: "aaaaaaaa-0000-7000-8000-000000000001".to_string(),
                page: 1,
                tool: Tool::Pen,
                color_rgba: 0x000000FF,
                width_pt: 2.0,
                points: vec![InkPoint::new(1.0, 2.0, 0.5, 0)],
                bbox: [1.0, 2.0, 1.0, 2.0],
                created_ms: 1,
                author: "t".to_string(),
            },
        );
        let bytes = encode_full_state(&source);

        let restored = Doc::new();
        hydrate(&restored, &bytes).unwrap();
        assert_eq!(read_live_strokes(&restored).len(), 1);
        assert_eq!(state_vector(&source), state_vector(&restored));
    }
}

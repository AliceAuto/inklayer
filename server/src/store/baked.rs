//! `baked_strokes` ledger: a cache of what the PDF currently contains.
//!
//! The authoritative check is always a scan of the PDF itself (see
//! `incremental::scan_ink_annotations`); the ledger exists for API queries,
//! diagnostics and fast startup.

use crate::pdf::appearance::now_ms;
use crate::pdf::incremental::ExistingAnnotation;
use sqlx::SqlitePool;

#[derive(Debug, Clone, sqlx::FromRow)]
pub struct BakedRow {
    pub stroke_id: String,
    pub doc_id: String,
    pub page_no: i64,
    pub object_no: i64,
    pub nm: String,
    pub baked_rev: i64,
    pub updated_at: i64,
}

pub async fn replace_from_scan(
    pool: &SqlitePool,
    doc_id: &str,
    annotations: &[ExistingAnnotation],
    ink_rev: u64,
) -> sqlx::Result<()> {
    let mut tx = pool.begin().await?;
    sqlx::query("DELETE FROM baked_strokes WHERE doc_id = ?1")
        .bind(doc_id)
        .execute(&mut *tx)
        .await?;
    let now = now_ms();
    for annotation in annotations {
        let Some(stroke_id) = annotation.stroke_id.as_deref() else {
            continue;
        };
        sqlx::query(
            "INSERT OR REPLACE INTO baked_strokes
               (stroke_id, doc_id, page_no, object_no, nm, baked_rev, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        )
        .bind(stroke_id)
        .bind(doc_id)
        .bind(annotation.page as i64)
        .bind(annotation.object_id.0 as i64)
        .bind(&annotation.nm)
        .bind(ink_rev as i64)
        .bind(now)
        .execute(&mut *tx)
        .await?;
    }
    tx.commit().await?;
    Ok(())
}

pub async fn count_for_doc(pool: &SqlitePool, doc_id: &str) -> sqlx::Result<i64> {
    let (count,): (i64,) = sqlx::query_as("SELECT COUNT(*) FROM baked_strokes WHERE doc_id = ?1")
        .bind(doc_id)
        .fetch_one(pool)
        .await?;
    Ok(count)
}

pub async fn list_for_doc(pool: &SqlitePool, doc_id: &str) -> sqlx::Result<Vec<BakedRow>> {
    sqlx::query_as::<_, BakedRow>(
        "SELECT * FROM baked_strokes WHERE doc_id = ?1 ORDER BY page_no, object_no",
    )
    .bind(doc_id)
    .fetch_all(pool)
    .await
}

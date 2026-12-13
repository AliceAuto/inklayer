use anyhow::Context;
use sqlx::sqlite::{SqliteConnectOptions, SqliteJournalMode, SqlitePoolOptions, SqliteSynchronous};
use sqlx::SqlitePool;
use std::path::Path;
use std::time::Duration;

/// Open (creating if needed) the embedded SQLite index and apply migrations.
pub async fn init(data_dir: &Path) -> anyhow::Result<SqlitePool> {
    std::fs::create_dir_all(data_dir)
        .with_context(|| format!("creating data dir {}", data_dir.display()))?;
    let db_path = data_dir.join("index.db");
    let options = SqliteConnectOptions::new()
        .filename(&db_path)
        .create_if_missing(true)
        .journal_mode(SqliteJournalMode::Wal)
        .synchronous(SqliteSynchronous::Normal)
        .busy_timeout(Duration::from_secs(5))
        .foreign_keys(true);

    let pool = SqlitePoolOptions::new()
        .max_connections(4)
        .connect_with(options)
        .await
        .with_context(|| format!("opening {}", db_path.display()))?;

    sqlx::migrate!("./migrations")
        .run(&pool)
        .await
        .context("running migrations")?;
    Ok(pool)
}

/// Recover from a crash in the middle of an incremental append.
///
/// A `bake_txn` row is written before the append and deleted after fsync +
/// ledger commit. If it survives a restart:
///   * file ends with `%%EOF` → the append completed; keep the file untouched
///     and let reconcile re-verify the annotation set;
///   * file is torn → truncate back to `pre_size` (only our bytes are appended)
///     and re-bake from CRDT.
pub async fn recover_inflight_bakes(pool: &SqlitePool) -> anyhow::Result<usize> {
    let rows: Vec<(String, i64, i64)> =
        sqlx::query_as("SELECT doc_id, pre_size, expected_size FROM bake_txn")
            .fetch_all(pool)
            .await?;
    let mut recovered = 0usize;
    for (doc_id, pre_size, _expected_size) in rows {
        let path: Option<(String,)> = sqlx::query_as("SELECT path FROM docs WHERE doc_id = ?1")
            .bind(&doc_id)
            .fetch_optional(pool)
            .await?;
        if let Some((path,)) = path {
            let path = Path::new(&path);
            if let Ok(metadata) = std::fs::metadata(path) {
                let size = metadata.len();
                if size > pre_size as u64 {
                    let mut tail = Vec::new();
                    if let Ok(bytes) = std::fs::read(path) {
                        let start = (pre_size as usize).min(bytes.len());
                        tail.extend_from_slice(&bytes[start..]);
                    }
                    let ends_with_eof = {
                        let end = tail
                            .iter()
                            .rposition(|byte| !byte.is_ascii_whitespace())
                            .map(|index| index + 1)
                            .unwrap_or(0);
                        end >= 5 && &tail[end - 5..end] == b"%%EOF"
                    };
                    if !ends_with_eof {
                        tracing::warn!(
                            doc_id = %doc_id,
                            path = %path.display(),
                            pre_size,
                            size,
                            "torn incremental append detected; truncating"
                        );
                        let file = std::fs::OpenOptions::new().write(true).open(path)?;
                        file.set_len(pre_size as u64)?;
                        file.sync_all()?;
                    }
                }
            }
        }
        sqlx::query("DELETE FROM bake_txn WHERE doc_id = ?1")
            .bind(&doc_id)
            .execute(pool)
            .await?;
        recovered += 1;
    }
    Ok(recovered)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn migrations_apply() {
        let dir = tempfile::tempdir().unwrap();
        let pool = init(dir.path()).await.unwrap();
        let (count,): (i64,) =
            sqlx::query_as("SELECT COUNT(*) FROM sqlite_master WHERE type='table'")
                .fetch_one(&pool)
                .await
                .unwrap();
        assert!(count >= 5);
    }
}

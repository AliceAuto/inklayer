//! Server-side user and vault identity.
//!
//! A server can host several Obsidian vaults. The plugin registers a stable
//! `vault_id` once and sends it on every request; `vault_docs` is the
//! authoritative binding between a vault-relative path and a document. This is
//! what makes "which vault is uploading?" unambiguous when several plugins run
//! against the same server.

use crate::doc_index::{self, DocRow, ScanReport};
use crate::pdf::appearance::now_ms;
use serde::{Deserialize, Serialize};
use sqlx::SqlitePool;
use std::path::Path;

/// Request header carrying the calling plugin's vault id.
pub const VAULT_HEADER: &str = "x-inklayer-vault";

#[derive(Debug, Clone, Serialize, sqlx::FromRow)]
pub struct VaultRow {
    pub vault_id: String,
    pub owner_id: String,
    pub name: String,
    pub root: Option<String>,
    pub created_at: i64,
    pub last_seen_at: i64,
}

#[derive(Debug, Clone, Serialize, sqlx::FromRow)]
pub struct VaultSummary {
    pub vault_id: String,
    pub owner_id: String,
    pub name: String,
    pub root: Option<String>,
    pub created_at: i64,
    pub last_seen_at: i64,
    pub doc_count: i64,
}

#[derive(Debug, Deserialize)]
pub struct RegisterVault {
    pub vault_id: String,
    pub name: String,
    pub root: Option<String>,
}

pub fn normalize_vault_id(raw: &str) -> Option<String> {
    let value = raw.trim();
    if !(8..=64).contains(&value.len()) {
        return None;
    }
    if value
        .bytes()
        .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
    {
        Some(value.to_string())
    } else {
        None
    }
}

pub fn normalize_name(raw: &str) -> String {
    let value = raw.trim();
    if value.is_empty() {
        "Vault".to_string()
    } else {
        value.chars().take(128).collect()
    }
}

pub fn normalize_root(raw: Option<&str>) -> Option<String> {
    raw.map(str::trim)
        .filter(|value| !value.is_empty())
        .map(|value| value.chars().take(4096).collect())
}

pub fn normalize_user_id(raw: &str) -> Option<String> {
    let value = raw.trim();
    if !(2..=64).contains(&value.len()) {
        return None;
    }
    if value
        .bytes()
        .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_' || byte == b'.')
    {
        Some(value.to_string())
    } else {
        None
    }
}

#[derive(Debug, Clone, Serialize, sqlx::FromRow)]
pub struct UserRow {
    pub user_id: String,
    pub display_name: String,
    pub role: String,
    pub created_at: i64,
}

/// Ensure the bootstrap principal exists and its token matches the configured
/// admin token. Called once at startup; rotating `INKLAYER_TOKEN` invalidates
/// the previous admin token.
pub async fn ensure_user_with_token(
    pool: &SqlitePool,
    user_id: &str,
    display_name: &str,
    token: &str,
    role: &str,
) -> sqlx::Result<()> {
    sqlx::query(
        "INSERT INTO users(user_id, display_name, created_at, token_hash, role)
         VALUES (?1, ?2, ?3, ?4, ?5)
         ON CONFLICT(user_id) DO UPDATE SET
           display_name = excluded.display_name,
           token_hash = excluded.token_hash,
           role = excluded.role",
    )
    .bind(user_id)
    .bind(display_name)
    .bind(now_ms())
    .bind(crate::auth::hash_token(token))
    .bind(role)
    .execute(pool)
    .await?;
    Ok(())
}

/// Fixture helper for rows that do not need a bearer token (tests, scans).
pub async fn ensure_user(pool: &SqlitePool, user_id: &str, display_name: &str) -> sqlx::Result<()> {
    sqlx::query(
        "INSERT INTO users(user_id, display_name, created_at) VALUES (?1, ?2, ?3)
         ON CONFLICT(user_id) DO UPDATE SET display_name = excluded.display_name",
    )
    .bind(user_id)
    .bind(display_name)
    .bind(now_ms())
    .execute(pool)
    .await?;
    Ok(())
}

pub async fn user_by_token_hash(
    pool: &SqlitePool,
    token_hash: &str,
) -> sqlx::Result<Option<crate::auth::AuthUser>> {
    sqlx::query_as::<_, (String, String)>("SELECT user_id, role FROM users WHERE token_hash = ?1")
        .bind(token_hash)
        .fetch_optional(pool)
        .await
        .map(|row| row.map(|(user_id, role)| crate::auth::AuthUser { user_id, role }))
}

/// Create a non-bootstrap user. Returns `None` if the id or token is taken.
pub async fn create_user(
    pool: &SqlitePool,
    user_id: &str,
    display_name: &str,
    token: &str,
    role: &str,
) -> sqlx::Result<Option<UserRow>> {
    let token_hash = crate::auth::hash_token(token);
    if get_user(pool, user_id).await?.is_some()
        || user_by_token_hash(pool, &token_hash).await?.is_some()
    {
        return Ok(None);
    }
    sqlx::query(
        "INSERT INTO users(user_id, display_name, created_at, token_hash, role)
         VALUES (?1, ?2, ?3, ?4, ?5)",
    )
    .bind(user_id)
    .bind(display_name)
    .bind(now_ms())
    .bind(&token_hash)
    .bind(role)
    .execute(pool)
    .await?;
    get_user(pool, user_id).await
}

pub async fn get_user(pool: &SqlitePool, user_id: &str) -> sqlx::Result<Option<UserRow>> {
    sqlx::query_as::<_, UserRow>(
        "SELECT user_id, display_name, role, created_at FROM users WHERE user_id = ?1",
    )
    .bind(user_id)
    .fetch_optional(pool)
    .await
}

pub async fn list_users(pool: &SqlitePool) -> sqlx::Result<Vec<UserRow>> {
    sqlx::query_as::<_, UserRow>(
        "SELECT user_id, display_name, role, created_at FROM users ORDER BY created_at",
    )
    .fetch_all(pool)
    .await
}

/// Upsert a vault owned by `owner_id`. Returns `None` when the id is already
/// registered to a different owner.
pub async fn register(
    pool: &SqlitePool,
    owner_id: &str,
    vault_id: &str,
    name: &str,
    root: Option<&str>,
) -> sqlx::Result<Option<VaultRow>> {
    let now = now_ms();
    let result = sqlx::query(
        "INSERT INTO vaults(vault_id, owner_id, name, root, created_at, last_seen_at)
         VALUES (?1, ?2, ?3, ?4, ?5, ?5)
         ON CONFLICT(vault_id) DO UPDATE SET
           name = excluded.name,
           root = COALESCE(excluded.root, vaults.root),
           last_seen_at = excluded.last_seen_at
         WHERE vaults.owner_id = excluded.owner_id",
    )
    .bind(vault_id)
    .bind(owner_id)
    .bind(name)
    .bind(root)
    .bind(now)
    .execute(pool)
    .await?;

    let row = get(pool, owner_id, vault_id).await?;
    Ok(row.filter(|_| result.rows_affected() > 0))
}

pub async fn get(
    pool: &SqlitePool,
    owner_id: &str,
    vault_id: &str,
) -> sqlx::Result<Option<VaultRow>> {
    sqlx::query_as::<_, VaultRow>("SELECT * FROM vaults WHERE vault_id = ?1 AND owner_id = ?2")
        .bind(vault_id)
        .bind(owner_id)
        .fetch_optional(pool)
        .await
}

pub async fn list(pool: &SqlitePool, owner_id: &str) -> sqlx::Result<Vec<VaultSummary>> {
    sqlx::query_as::<_, VaultSummary>(
        "SELECT v.*,
                (SELECT COUNT(*) FROM vault_docs d WHERE d.vault_id = v.vault_id) AS doc_count
         FROM vaults v
         WHERE v.owner_id = ?1
         ORDER BY v.last_seen_at DESC",
    )
    .bind(owner_id)
    .fetch_all(pool)
    .await
}

/// Record or move a binding inside one vault. A doc keeps at most one path per
/// vault; re-importing the same content under a new name updates the binding.
pub async fn bind_doc(
    pool: &SqlitePool,
    vault_id: &str,
    doc_id: &str,
    path: &str,
    local_hash: Option<&str>,
) -> sqlx::Result<()> {
    sqlx::query("DELETE FROM vault_docs WHERE vault_id = ?1 AND doc_id = ?2 AND path <> ?3")
        .bind(vault_id)
        .bind(doc_id)
        .bind(path)
        .execute(pool)
        .await?;
    sqlx::query(
        "INSERT INTO vault_docs(vault_id, doc_id, path, local_hash, updated_at)
         VALUES (?1, ?2, ?3, ?4, ?5)
         ON CONFLICT(vault_id, path) DO UPDATE SET
           doc_id = excluded.doc_id,
           local_hash = excluded.local_hash,
           updated_at = excluded.updated_at",
    )
    .bind(vault_id)
    .bind(doc_id)
    .bind(path)
    .bind(local_hash)
    .bind(now_ms())
    .execute(pool)
    .await?;
    Ok(())
}

pub async fn doc_for_path(
    pool: &SqlitePool,
    vault_id: &str,
    path: &str,
) -> sqlx::Result<Option<DocRow>> {
    sqlx::query_as::<_, DocRow>(
        "SELECT docs.* FROM docs
         JOIN vault_docs ON vault_docs.doc_id = docs.doc_id
         WHERE vault_docs.vault_id = ?1 AND vault_docs.path = ?2",
    )
    .bind(vault_id)
    .bind(path)
    .fetch_optional(pool)
    .await
}

/// Normalize a host path to the vault-relative form used by `vault_docs`.
/// Windows canonical paths carry a `\\?\` prefix and may differ from the
/// plugin-provided root in separator/case, so compare case-insensitively.
pub fn binding_path(root: Option<&str>, canonical: &Path) -> String {
    let canonical_text = canonical.to_string_lossy().replace('\\', "/");
    let canonical_text = canonical_text
        .strip_prefix("//?/")
        .unwrap_or(&canonical_text)
        .to_string();
    if let Some(root) = root {
        let root_text = root.replace('\\', "/");
        let root_text = root_text.strip_prefix("//?/").unwrap_or(&root_text);
        let root_text = root_text.trim_end_matches('/');
        let root_len = root_text.len();
        if root_len > 0
            && canonical_text.len() > root_len
            && canonical_text.as_bytes()[root_len] == b'/'
            && canonical_text[..root_len].eq_ignore_ascii_case(root_text)
        {
            let relative = &canonical_text[root_len + 1..];
            if !relative.is_empty() {
                return relative.to_string();
            }
        }
    }
    canonical_text
}

/// Hidden segments are staging areas (for example `.pdf-tmp`): Obsidian does
/// not render or index them, and the server must not expose them as resources.
pub fn is_hidden_path(path: &str) -> bool {
    path.replace('\\', "/")
        .split('/')
        .any(|part| part.starts_with('.'))
}

/// Return a vault-relative logical path only when [canonical] is inside the
/// registered root. Host-absolute paths must never enter `vault_docs.path`.
pub fn relative_binding(root: Option<&str>, canonical: &Path) -> Option<String> {
    let root = root?;
    let binding = binding_path(Some(root), canonical);
    if binding.starts_with('/') || binding.contains(':') || is_hidden_path(&binding) {
        return None;
    }
    Some(binding)
}

/// Managed imports arrive with a vault-relative name from the plugin. Reject
/// absolute paths and traversal so a binding can never escape the vault.
pub fn import_binding_path(name: Option<&str>, doc_id: &str) -> String {
    if let Some(name) = name {
        let text = name.trim().replace('\\', "/");
        let valid = !text.is_empty()
            && !text.starts_with('/')
            && !text.contains(':')
            && !is_hidden_path(&text)
            && text
                .split('/')
                .all(|part| !part.is_empty() && part != "." && part != "..");
        if valid {
            return text;
        }
    }
    format!("{doc_id}.pdf")
}

pub async fn scan(
    pool: &SqlitePool,
    owner_id: &str,
    vault: &VaultRow,
    max_bytes: u64,
) -> ScanReport {
    let mut report = ScanReport::default();
    let Some(root) = vault.root.as_deref() else {
        report
            .errors
            .push(format!("vault {} has no root path", vault.vault_id));
        return report;
    };
    let root_path = match Path::new(root).canonicalize() {
        Ok(path) => path,
        Err(error) => {
            report.errors.push(format!("vault root {root}: {error}"));
            return report;
        }
    };
    let files = doc_index::discover_pdfs(&[root_path]);
    for path in files {
        let Some(binding) = relative_binding(Some(root), &path) else {
            report
                .errors
                .push(format!("{}: path is outside vault root", path.display()));
            continue;
        };
        let inspect_path = path.clone();
        let scope_owner = owner_id.to_string();
        let scope_vault = vault.vault_id.clone();
        let mut inspected = match tokio::task::spawn_blocking(move || {
            doc_index::inspect_file_scoped(
                &inspect_path,
                max_bytes,
                Some((&scope_owner, &scope_vault)),
            )
        })
        .await
        {
            Ok(Ok(value)) => value,
            Ok(Err(error)) => {
                report.errors.push(format!("{}: {error}", path.display()));
                continue;
            }
            Err(error) => {
                report.errors.push(format!("{}: {error}", path.display()));
                continue;
            }
        };
        if let Err(error) =
            doc_index::reassign_foreign_identity(pool, &mut inspected, owner_id, &vault.vault_id)
                .await
        {
            report.errors.push(format!("{}: {error}", path.display()));
            continue;
        }
        let was_known = match doc_index::get_doc(pool, &inspected.doc_id)
            .await
            .ok()
            .flatten()
        {
            Some(row) => {
                // Same doc_id at two paths (sync conflict copy). The newer
                // file stays canonical; scanning an older duplicate must not
                // move the vault binding off the newer copy.
                if Path::new(&row.path) != inspected.path.as_path()
                    && !doc_index::candidate_is_newer(Path::new(&row.path), &inspected.path)
                {
                    report.skipped += 1;
                    continue;
                }
                true
            }
            None => false,
        };
        match doc_index::upsert_doc_scoped(
            pool,
            &inspected,
            owner_id,
            Some(doc_index::DocBinding {
                vault_id: vault.vault_id.as_str(),
                path: binding.as_str(),
                local_hash: None,
            }),
        )
        .await
        {
            Ok(_) if was_known => report.updated += 1,
            Ok(_) => report.added += 1,
            Err(error) => report.errors.push(format!("{}: {error}", path.display())),
        }
    }

    // Reconcile host availability without deleting editable state. A deleted
    // or unmounted host PDF becomes `missing`; the CRDT snapshot and vault
    // binding remain so restoring the file resumes the same document.
    let rows: Vec<(String, String, String)> = sqlx::query_as(
        "SELECT docs.doc_id, docs.path, docs.status
         FROM docs JOIN vault_docs ON vault_docs.doc_id = docs.doc_id
         WHERE vault_docs.vault_id = ?1 AND docs.owner_id = ?2",
    )
    .bind(&vault.vault_id)
    .bind(owner_id)
    .fetch_all(pool)
    .await
    .unwrap_or_default();
    for (doc_id, host_path, status) in rows {
        if status == "quarantined" {
            continue;
        }
        let exists = Path::new(&host_path).exists();
        if exists {
            if status == "missing" {
                let _ = doc_index::set_status(pool, &doc_id, "live", None).await;
                report.updated += 1;
            }
        } else {
            report.missing += 1;
            if status != "missing" {
                let _ = doc_index::set_status(pool, &doc_id, "missing", None).await;
            }
        }
    }
    report
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::db;

    fn doc_path(suffix: &str) -> String {
        let dir = std::env::temp_dir().join(format!("vessel-vault-{suffix}.pdf"));
        dir.to_string_lossy().to_string()
    }

    async fn insert_doc(pool: &SqlitePool, doc_id: &str, path: &str, owner_id: &str) {
        let now = now_ms();
        sqlx::query(
            "INSERT INTO docs
               (doc_id, baseline_hash, current_hash, path, byte_size, page_count,
                page_box_sig, epoch, ink_rev, next_obj_no, status, last_seen_at,
                created_at, owner_id)
             VALUES (?1, 'h', 'h', ?2, 1, 1, 'sig', 0, 0, 0, 'live', ?3, ?3, ?4)",
        )
        .bind(doc_id)
        .bind(path)
        .bind(now)
        .bind(owner_id)
        .execute(pool)
        .await
        .unwrap();
    }

    #[test]
    fn binding_path_handles_windows_verbatim_and_case() {
        let path = Path::new(r"\\?\D:\Vault\notes\a.pdf");
        assert_eq!(binding_path(Some(r"D:\Vault"), path), "notes/a.pdf");
        assert_eq!(binding_path(Some(r"d:\vault"), path), "notes/a.pdf");
        assert_eq!(binding_path(None, path), "D:/Vault/notes/a.pdf");
        assert_eq!(
            relative_binding(Some(r"D:\Vault"), path).as_deref(),
            Some("notes/a.pdf")
        );
        assert!(relative_binding(Some(r"D:\Other"), path).is_none());
        assert!(is_hidden_path(".pdf-tmp/staged.pdf"));
        assert!(is_hidden_path("notes/.staging/staged.pdf"));
        assert!(!is_hidden_path("notes/final.pdf"));
    }

    #[test]
    fn import_binding_rejects_escape_paths() {
        assert_eq!(
            import_binding_path(Some(r"notes\a.pdf"), "id"),
            "notes/a.pdf"
        );
        assert_eq!(import_binding_path(Some("../a.pdf"), "id"), "id.pdf");
        assert_eq!(import_binding_path(Some("/etc/a.pdf"), "id"), "id.pdf");
        assert_eq!(import_binding_path(Some(r"C:\a.pdf"), "id"), "id.pdf");
        assert_eq!(import_binding_path(None, "id"), "id.pdf");
    }

    #[tokio::test]
    async fn docs_are_scoped_by_vault_binding() {
        let dir = tempfile::tempdir().unwrap();
        let pool = db::init(dir.path()).await.unwrap();
        ensure_user(&pool, "local", "Tester").await.unwrap();
        ensure_user(&pool, "other", "Other").await.unwrap();

        let vault_a = register(&pool, "local", "vault-aaaa", "A", Some(r"D:\A"))
            .await
            .unwrap()
            .unwrap();
        let vault_b = register(&pool, "local", "vault-bbbb", "B", Some(r"D:\B"))
            .await
            .unwrap()
            .unwrap();
        assert!(register(&pool, "other", "vault-aaaa", "X", None)
            .await
            .unwrap()
            .is_none());

        insert_doc(&pool, "d1", &doc_path("d1"), "local").await;
        bind_doc(&pool, &vault_a.vault_id, "d1", "notes/a.pdf", None)
            .await
            .unwrap();
        bind_doc(&pool, &vault_b.vault_id, "d1", "archive/a.pdf", None)
            .await
            .unwrap();

        assert_eq!(
            doc_for_path(&pool, &vault_a.vault_id, "notes/a.pdf")
                .await
                .unwrap()
                .map(|row| row.doc_id),
            Some("d1".to_string())
        );
        assert!(doc_for_path(&pool, &vault_a.vault_id, "archive/a.pdf")
            .await
            .unwrap()
            .is_none());

        let in_a =
            crate::doc_index::list_docs_scoped(&pool, "local", Some("vault-aaaa"), None, 10, 0)
                .await
                .unwrap();
        let in_b =
            crate::doc_index::list_docs_scoped(&pool, "local", Some("vault-bbbb"), None, 10, 0)
                .await
                .unwrap();
        let all = crate::doc_index::list_docs_scoped(&pool, "local", None, None, 10, 0)
            .await
            .unwrap();
        assert_eq!(in_a.len(), 1);
        assert_eq!(in_b.len(), 1);
        assert_eq!(all.len(), 1);
        assert_eq!(in_a[0].doc_id, in_b[0].doc_id);
        assert_eq!(in_a[0].vault_path.as_deref(), Some("notes/a.pdf"));
        assert_eq!(in_b[0].vault_path.as_deref(), Some("archive/a.pdf"));
        assert!(all[0].vault_path.is_some());

        let summaries = list(&pool, "local").await.unwrap();
        assert_eq!(summaries.len(), 2);
        assert!(summaries.iter().all(|vault| vault.doc_count == 1));
    }

    #[tokio::test]
    async fn tokens_resolve_to_isolated_users() {
        let dir = tempfile::tempdir().unwrap();
        let pool = db::init(dir.path()).await.unwrap();
        ensure_user_with_token(&pool, "admin", "Admin", "admin-token-12345", "admin")
            .await
            .unwrap();
        let alice = create_user(&pool, "alice", "Alice", "alice-token-12345", "user")
            .await
            .unwrap()
            .unwrap();
        assert_eq!(alice.role, "user");

        let auth = user_by_token_hash(&pool, &crate::auth::hash_token("alice-token-12345"))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(auth.user_id, "alice");
        assert!(
            user_by_token_hash(&pool, &crate::auth::hash_token("wrong-token"))
                .await
                .unwrap()
                .is_none()
        );

        // Duplicate token is rejected and does not create a second user.
        assert!(
            create_user(&pool, "bob", "Bob", "alice-token-12345", "user")
                .await
                .unwrap()
                .is_none()
        );

        insert_doc(&pool, "d_admin", &doc_path("admin"), "admin").await;
        insert_doc(&pool, "d_alice", &doc_path("alice"), "alice").await;
        let admin_docs = crate::doc_index::list_docs_scoped(&pool, "admin", None, None, 10, 0)
            .await
            .unwrap();
        let alice_docs = crate::doc_index::list_docs_scoped(&pool, "alice", None, None, 10, 0)
            .await
            .unwrap();
        assert_eq!(admin_docs.len(), 1);
        assert_eq!(alice_docs.len(), 1);
        assert_eq!(admin_docs[0].doc_id, "d_admin");
        assert_eq!(alice_docs[0].doc_id, "d_alice");

        // Rotating the bootstrap token invalidates the old hash.
        ensure_user_with_token(&pool, "admin", "Admin", "rotated-token-12345", "admin")
            .await
            .unwrap();
        assert!(
            user_by_token_hash(&pool, &crate::auth::hash_token("admin-token-12345"))
                .await
                .unwrap()
                .is_none()
        );
        assert!(
            user_by_token_hash(&pool, &crate::auth::hash_token("rotated-token-12345"))
                .await
                .unwrap()
                .is_some()
        );
    }
}

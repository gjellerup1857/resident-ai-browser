//! SQLite persistence layer (`rusqlite` bundled).
//!
//! Stores ONLY non-sensitive local browser state:
//! - Per-origin `ShieldMode` overrides (`standard` | `aggressive` | `paused`)
//! - Non-sensitive tab hibernation snapshots (URL, title, scroll position, sanitized form drafts)
//!
//! SECURITY INVARIANT:
//! NEVER store API keys, OpenRouter OAuth tokens, MCP bearer tokens, passwords, or
//! credit card numbers in SQLite or any plaintext file. All credentials belong in macOS Keychain.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::{params, Connection, OptionalExtension};
use url::Url;

use crate::types::{PrismError, RawFormField, SafeFormField, ShieldMode, TabHibernationSnapshot};

const DB_FILENAME: &str = "prism_state.sqlite3";

/// Sensitive form field tokens (matched case-insensitively after stripping `-`, `_`, and whitespace).
const SENSITIVE_FIELD_MARKERS: &[&str] = &[
    "password",
    "passwd",
    "pwd",
    "passcode",
    "passphrase",
    "ccnumber",
    "cccsc",
    "ccexp",
    "ccname",
    "cctype",
    "creditcard",
    "debitcard",
    "cardnumber",
    "cardnum",
    "cardcode",
    "cardcvv",
    "cardcvc",
    "cvv",
    "cvc",
    "csc",
    "securitycode",
    "expiry",
    "expiration",
    "iban",
    "routingnumber",
    "accountnumber",
    "ssn",
    "socialsecurity",
    "otp",
    "totp",
    "mfa",
    "2fa",
    "pin",
    "secret",
    "apikey",
    "accesstoken",
    "refreshtoken",
    "authtoken",
    "bearertoken",
    "oauth",
    "privatekey",
];

/// Canonicalize an origin or URL into `scheme://host[:port]` lowercase form.
pub fn normalize_origin(origin_or_url: &str) -> String {
    let trimmed = origin_or_url.trim();
    if let Ok(parsed) = Url::parse(trimmed) {
        if let Some(host) = parsed.host_str() {
            let scheme = parsed.scheme().to_ascii_lowercase();
            let host_lower = host.to_ascii_lowercase();
            return match parsed.port() {
                Some(port) => format!("{scheme}://{host_lower}:{port}"),
                None => format!("{scheme}://{host_lower}"),
            };
        }
    }
    if let Ok(parsed) = Url::parse(&format!("https://{trimmed}")) {
        if let Some(host) = parsed.host_str() {
            let host_lower = host.to_ascii_lowercase();
            return match parsed.port() {
                Some(port) => format!("https://{host_lower}:{port}"),
                None => format!("https://{host_lower}"),
            };
        }
    }
    trimmed.to_ascii_lowercase()
}

fn normalize_identifier(raw: &str) -> String {
    raw.chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .map(|c| c.to_ascii_lowercase())
        .collect()
}

/// Detect whether a value looks like a credit card PAN (13-19 digits passing Luhn)
/// or an API/Bearer secret prefix.
fn looks_like_sensitive_value(value: &str) -> bool {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return false;
    }

    let lower = trimmed.to_ascii_lowercase();
    if lower.starts_with("bearer ")
        || lower.starts_with("sk-")
        || lower.starts_with("sk-or-")
        || lower.starts_with("ghp_")
        || lower.starts_with("gho_")
        || lower.starts_with("aiza")
        || lower.starts_with("-----begin ")
    {
        return true;
    }

    // Check credit-card-like numeric sequences (only digits, spaces, or hyphens).
    if trimmed
        .chars()
        .all(|c| c.is_ascii_digit() || c == ' ' || c == '-')
    {
        let digits: Vec<u32> = trimmed.chars().filter_map(|c| c.to_digit(10)).collect();
        if (13..=19).contains(&digits.len()) && passes_luhn(&digits) {
            return true;
        }
    }

    false
}

fn passes_luhn(digits: &[u32]) -> bool {
    let mut sum = 0u32;
    let mut double = false;
    for &d in digits.iter().rev() {
        let mut val = d;
        if double {
            val *= 2;
            if val > 9 {
                val -= 9;
            }
        }
        sum += val;
        double = !double;
    }
    sum.is_multiple_of(10)
}

/// Returns `true` if the form field MUST be dropped and NEVER persisted to SQLite.
pub fn is_sensitive_form_field(field: &RawFormField) -> bool {
    let norm_type = normalize_identifier(&field.input_type);
    if norm_type == "password" || norm_type == "hidden" {
        return true;
    }

    let candidates = [
        norm_type,
        normalize_identifier(&field.name),
        normalize_identifier(&field.id),
        field
            .autocomplete
            .as_deref()
            .map(normalize_identifier)
            .unwrap_or_default(),
    ];

    for token in &candidates {
        if token.is_empty() {
            continue;
        }
        if SENSITIVE_FIELD_MARKERS
            .iter()
            .any(|marker| token.contains(marker))
        {
            return true;
        }
    }

    looks_like_sensitive_value(&field.value)
}

/// Strictly filter and discard all password, payment/credit card, auth, and secret fields.
pub fn sanitize_form_fields(fields: &[RawFormField]) -> Vec<SafeFormField> {
    fields
        .iter()
        .filter(|field| !is_sensitive_form_field(field))
        .map(|field| SafeFormField {
            name: field.name.clone(),
            id: field.id.clone(),
            value: field.value.clone(),
        })
        .collect()
}

/// Input parameters for persisting a tab hibernation snapshot.
#[derive(Debug, Clone)]
pub struct HibernationInput<'a> {
    pub tab_id: &'a str,
    pub url: &'a str,
    pub title: &'a str,
    pub scroll_x: f64,
    pub scroll_y: f64,
    pub raw_form_fields: &'a [RawFormField],
    pub thumbnail_path: Option<&'a str>,
}

/// Thread-safe SQLite store for non-sensitive Prism browser state.
pub struct PrismStorage {
    conn: Mutex<Connection>,
    db_path: Option<PathBuf>,
}

impl PrismStorage {
    /// Open or initialize SQLite database under `data_dir` (or in-memory if `data_dir` is empty/`:memory:`).
    pub fn open(data_dir: &str) -> Result<Self, PrismError> {
        let trimmed = data_dir.trim();
        let (conn, db_path) = if trimmed.is_empty() || trimmed == ":memory:" {
            let conn = Connection::open_in_memory().map_err(|err| {
                tracing::error!(error = %err, "Failed to open in-memory SQLite store");
                PrismError::InternalError
            })?;
            (conn, None)
        } else {
            let dir = Path::new(trimmed);
            std::fs::create_dir_all(dir).map_err(|err| {
                tracing::error!(error = %err, path = %dir.display(), "Failed to create data_dir");
                PrismError::InternalError
            })?;
            let path = dir.join(DB_FILENAME);
            let conn = Connection::open(&path).map_err(|err| {
                tracing::error!(error = %err, path = %path.display(), "Failed to open SQLite store");
                PrismError::InternalError
            })?;
            (conn, Some(path))
        };

        let storage = Self {
            conn: Mutex::new(conn),
            db_path,
        };
        storage.initialize_schema()?;
        Ok(storage)
    }

    pub fn in_memory() -> Result<Self, PrismError> {
        Self::open(":memory:")
    }

    pub fn db_path(&self) -> Option<&Path> {
        self.db_path.as_deref()
    }

    fn initialize_schema(&self) -> Result<(), PrismError> {
        let conn = self.conn.lock().map_err(|_| PrismError::InternalError)?;
        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA foreign_keys = ON;

            CREATE TABLE IF NOT EXISTS shield_modes (
                origin TEXT PRIMARY KEY NOT NULL,
                mode TEXT NOT NULL CHECK(mode IN ('standard', 'aggressive', 'paused')),
                updated_at INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS tab_hibernation_snapshots (
                tab_id TEXT PRIMARY KEY NOT NULL,
                url TEXT NOT NULL,
                title TEXT NOT NULL,
                scroll_x REAL NOT NULL,
                scroll_y REAL NOT NULL,
                form_fields_json TEXT NOT NULL,
                thumbnail_path TEXT,
                hibernated_at INTEGER NOT NULL
            );
            ",
        )
        .map_err(|err| {
            tracing::error!(error = %err, "Failed to initialize prism-core SQLite schema");
            PrismError::InternalError
        })?;
        Ok(())
    }

    fn now_epoch_secs() -> i64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0)
    }

    /// Persist a per-origin `ShieldMode` setting.
    pub fn set_shield_mode(&self, origin: &str, mode: ShieldMode) -> Result<(), PrismError> {
        let normalized = normalize_origin(origin);
        let now = Self::now_epoch_secs();
        let conn = self.conn.lock().map_err(|_| PrismError::InternalError)?;
        conn.execute(
            "INSERT INTO shield_modes (origin, mode, updated_at)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(origin) DO UPDATE SET mode = excluded.mode, updated_at = excluded.updated_at",
            params![normalized, mode.as_str(), now],
        )
        .map_err(|err| {
            tracing::error!(error = %err, "Failed to persist shield mode");
            PrismError::InternalError
        })?;
        Ok(())
    }

    /// Load a single origin's persisted `ShieldMode`, if set.
    pub fn get_shield_mode(&self, origin: &str) -> Result<Option<ShieldMode>, PrismError> {
        let normalized = normalize_origin(origin);
        let conn = self.conn.lock().map_err(|_| PrismError::InternalError)?;
        let raw: Option<String> = conn
            .query_row(
                "SELECT mode FROM shield_modes WHERE origin = ?1",
                params![normalized],
                |row| row.get(0),
            )
            .optional()
            .map_err(|err| {
                tracing::error!(error = %err, "Failed to query shield mode");
                PrismError::InternalError
            })?;
        Ok(raw.and_then(|s| ShieldMode::parse_str(&s)))
    }

    /// Load all persisted per-origin `ShieldMode` overrides (used on engine startup).
    pub fn load_all_shield_modes(&self) -> Result<HashMap<String, ShieldMode>, PrismError> {
        let conn = self.conn.lock().map_err(|_| PrismError::InternalError)?;
        let mut stmt = conn
            .prepare("SELECT origin, mode FROM shield_modes")
            .map_err(|_| PrismError::InternalError)?;
        let rows = stmt
            .query_map([], |row| {
                let origin: String = row.get(0)?;
                let mode_str: String = row.get(1)?;
                Ok((origin, mode_str))
            })
            .map_err(|_| PrismError::InternalError)?;

        let mut map = HashMap::new();
        for row in rows {
            let (origin, mode_str) = row.map_err(|_| PrismError::InternalError)?;
            if let Some(mode) = ShieldMode::parse_str(&mode_str) {
                map.insert(origin, mode);
            }
        }
        Ok(map)
    }

    /// Persist a tab hibernation snapshot after strictly filtering all sensitive form fields.
    pub fn save_hibernation_snapshot(
        &self,
        input: &HibernationInput<'_>,
    ) -> Result<TabHibernationSnapshot, PrismError> {
        let safe_fields = sanitize_form_fields(input.raw_form_fields);
        let fields_json =
            serde_json::to_string(&safe_fields).map_err(|_| PrismError::InternalError)?;
        let now = Self::now_epoch_secs();

        let conn = self.conn.lock().map_err(|_| PrismError::InternalError)?;
        conn.execute(
            "INSERT INTO tab_hibernation_snapshots
                (tab_id, url, title, scroll_x, scroll_y, form_fields_json, thumbnail_path, hibernated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
             ON CONFLICT(tab_id) DO UPDATE SET
                url = excluded.url,
                title = excluded.title,
                scroll_x = excluded.scroll_x,
                scroll_y = excluded.scroll_y,
                form_fields_json = excluded.form_fields_json,
                thumbnail_path = excluded.thumbnail_path,
                hibernated_at = excluded.hibernated_at",
            params![
                input.tab_id,
                input.url,
                input.title,
                input.scroll_x,
                input.scroll_y,
                fields_json,
                input.thumbnail_path,
                now
            ],
        )
        .map_err(|err| {
            tracing::error!(error = %err, "Failed to persist tab hibernation snapshot");
            PrismError::InternalError
        })?;

        Ok(TabHibernationSnapshot {
            tab_id: input.tab_id.to_string(),
            url: input.url.to_string(),
            title: input.title.to_string(),
            scroll_x: input.scroll_x,
            scroll_y: input.scroll_y,
            form_fields: safe_fields,
            thumbnail_path: input.thumbnail_path.map(ToString::to_string),
            hibernated_at_epoch_secs: now,
        })
    }

    /// Restore a tab hibernation snapshot by `tab_id`.
    pub fn load_hibernation_snapshot(
        &self,
        tab_id: &str,
    ) -> Result<Option<TabHibernationSnapshot>, PrismError> {
        let conn = self.conn.lock().map_err(|_| PrismError::InternalError)?;
        let row = conn
            .query_row(
                "SELECT tab_id, url, title, scroll_x, scroll_y, form_fields_json, thumbnail_path, hibernated_at
                 FROM tab_hibernation_snapshots WHERE tab_id = ?1",
                params![tab_id],
                |row| {
                    let fields_json: String = row.get(5)?;
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                        row.get::<_, f64>(3)?,
                        row.get::<_, f64>(4)?,
                        fields_json,
                        row.get::<_, Option<String>>(6)?,
                        row.get::<_, i64>(7)?,
                    ))
                },
            )
            .optional()
            .map_err(|err| {
                tracing::error!(error = %err, "Failed to load hibernation snapshot");
                PrismError::InternalError
            })?;

        match row {
            Some((
                tab_id,
                url,
                title,
                scroll_x,
                scroll_y,
                fields_json,
                thumbnail_path,
                hibernated_at_epoch_secs,
            )) => {
                let form_fields: Vec<SafeFormField> =
                    serde_json::from_str(&fields_json).map_err(|_| PrismError::InternalError)?;
                Ok(Some(TabHibernationSnapshot {
                    tab_id,
                    url,
                    title,
                    scroll_x,
                    scroll_y,
                    form_fields,
                    thumbnail_path,
                    hibernated_at_epoch_secs,
                }))
            }
            None => Ok(None),
        }
    }

    /// Remove a hibernation snapshot once the tab is woken or closed.
    pub fn delete_hibernation_snapshot(&self, tab_id: &str) -> Result<bool, PrismError> {
        let conn = self.conn.lock().map_err(|_| PrismError::InternalError)?;
        let affected = conn
            .execute(
                "DELETE FROM tab_hibernation_snapshots WHERE tab_id = ?1",
                params![tab_id],
            )
            .map_err(|_| PrismError::InternalError)?;
        Ok(affected > 0)
    }

    /// Return all SQLite table names (used in security tests to assert no secret tables exist).
    pub fn list_tables(&self) -> Result<Vec<String>, PrismError> {
        let conn = self.conn.lock().map_err(|_| PrismError::InternalError)?;
        let mut stmt = conn
            .prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
            .map_err(|_| PrismError::InternalError)?;
        let rows = stmt
            .query_map([], |row| row.get::<_, String>(0))
            .map_err(|_| PrismError::InternalError)?;
        let mut tables = Vec::new();
        for r in rows {
            tables.push(r.map_err(|_| PrismError::InternalError)?);
        }
        Ok(tables)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shield_mode_persists_across_reopen() {
        let temp_dir =
            std::env::temp_dir().join(format!("prism-core-storage-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&temp_dir);

        {
            let store = PrismStorage::open(temp_dir.to_str().unwrap()).unwrap();
            store
                .set_shield_mode("https://Example.COM/path?x=1", ShieldMode::Aggressive)
                .unwrap();
            store
                .set_shield_mode("https://news.ycombinator.com", ShieldMode::Paused)
                .unwrap();
        }

        {
            let reopened = PrismStorage::open(temp_dir.to_str().unwrap()).unwrap();
            assert_eq!(
                reopened.get_shield_mode("https://example.com").unwrap(),
                Some(ShieldMode::Aggressive)
            );
            assert_eq!(
                reopened
                    .get_shield_mode("https://news.ycombinator.com/")
                    .unwrap(),
                Some(ShieldMode::Paused)
            );
            assert_eq!(
                reopened.get_shield_mode("https://unseen.org").unwrap(),
                None
            );
            assert_eq!(
                reopened.list_tables().unwrap(),
                vec!["shield_modes", "tab_hibernation_snapshots"]
            );
        }

        let _ = std::fs::remove_dir_all(&temp_dir);
    }

    #[test]
    fn hibernation_strictly_strips_passwords_cards_and_tokens() {
        let store = PrismStorage::in_memory().unwrap();
        let raw_fields = vec![
            RawFormField {
                name: "comment".into(),
                id: "draft-comment".into(),
                input_type: "textarea".into(),
                autocomplete: None,
                value: "Comparing Rust vs Swift FFI ergonomics".into(),
            },
            RawFormField {
                name: "search_query".into(),
                id: "q".into(),
                input_type: "search".into(),
                autocomplete: Some("off".into()),
                value: "apple silicon benchmark".into(),
            },
            RawFormField {
                name: "user_pass".into(),
                id: "login-pw".into(),
                input_type: "password".into(),
                autocomplete: Some("current-password".into()),
                value: "SuperSecret!123".into(),
            },
            RawFormField {
                name: "card_num".into(),
                id: "cc".into(),
                input_type: "text".into(),
                autocomplete: Some("cc-number".into()),
                value: "4111 1111 1111 1111".into(),
            },
            RawFormField {
                name: "cvc_field".into(),
                id: "sec".into(),
                input_type: "text".into(),
                autocomplete: Some("cc-csc".into()),
                value: "742".into(),
            },
            RawFormField {
                name: "exp_field".into(),
                id: "exp".into(),
                input_type: "text".into(),
                autocomplete: Some("cc-exp".into()),
                value: "12/29".into(),
            },
            RawFormField {
                name: "notes".into(),
                id: "notes-box".into(),
                input_type: "text".into(),
                autocomplete: None,
                value: "sk-or-v1-leaked-api-key-example".into(),
            },
            RawFormField {
                name: "plain_box".into(),
                id: "plain-1".into(),
                input_type: "text".into(),
                autocomplete: None,
                // Valid Luhn test card number disguised in a plain text box
                value: "4532 0151 1283 0366".into(),
            },
        ];

        let saved = store
            .save_hibernation_snapshot(&HibernationInput {
                tab_id: "tab-42",
                url: "https://docs.example.com/article",
                title: "Rust UniFFI Guide",
                scroll_x: 0.0,
                scroll_y: 1280.5,
                raw_form_fields: &raw_fields,
                thumbnail_path: Some("/tmp/thumb-42.png"),
            })
            .unwrap();

        assert_eq!(saved.form_fields.len(), 2);
        assert_eq!(saved.form_fields[0].name, "comment");
        assert_eq!(saved.form_fields[1].name, "search_query");

        let restored = store
            .load_hibernation_snapshot("tab-42")
            .unwrap()
            .expect("snapshot must exist");
        assert_eq!(restored.title, "Rust UniFFI Guide");
        assert_eq!(restored.scroll_y, 1280.5);
        assert_eq!(restored.form_fields.len(), 2);

        let serialized_form_fields = serde_json::to_string(&restored.form_fields).unwrap();
        let serialized_metadata = serde_json::to_string(&(
            &restored.tab_id,
            &restored.url,
            &restored.title,
            &restored.thumbnail_path,
        ))
        .unwrap();
        for forbidden in ["SuperSecret", "4111", "742", "12/29", "sk-or-v1", "4532"] {
            assert!(
                !serialized_form_fields.contains(forbidden),
                "Sensitive material '{forbidden}' leaked into hibernation snapshot form_fields!"
            );
            assert!(
                !serialized_metadata.contains(forbidden),
                "Sensitive material '{forbidden}' leaked into hibernation snapshot metadata!"
            );
        }

        assert!(store.delete_hibernation_snapshot("tab-42").unwrap());
        assert!(store.load_hibernation_snapshot("tab-42").unwrap().is_none());
    }
}

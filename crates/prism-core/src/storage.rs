//! SQLite persistence layer (`rusqlite` bundled).
//!
//! Stores ONLY non-sensitive local browser state:
//! - Per-origin `ShieldMode` overrides (`standard` | `aggressive` | `paused`)
//! - Non-sensitive tab hibernation snapshots (URL, title, scroll position, sanitized form drafts)
//! - Local-first browsing memory entries & topical/contradiction links (strictly excluding incognito & Zero-AI)
//!
//! SECURITY INVARIANT:
//! NEVER store API keys, OpenRouter OAuth tokens, MCP bearer tokens, passwords, or
//! credit card numbers in SQLite or any plaintext file. All credentials belong in macOS Keychain.

use std::collections::HashMap;
use std::ffi::OsString;
use std::fs::{self, DirBuilder, OpenOptions};
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::{params, Connection, OptionalExtension};
use url::Url;

use crate::types::{PrismError, RawFormField, SafeFormField, ShieldMode, TabHibernationSnapshot};

const DB_FILENAME: &str = "prism_state.sqlite3";

#[cfg(unix)]
const DATA_DIR_MODE: u32 = 0o700;
#[cfg(unix)]
const DB_FILE_MODE: u32 = 0o600;

/// Platform-specific `O_NOFOLLOW` flag so `open(2)` atomically rejects symlinks (`ELOOP`)
/// without any stat-to-open TOCTOU window or external `libc` dependency.
#[cfg(unix)]
const fn unix_o_nofollow() -> Option<i32> {
    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "dragonfly",
        target_os = "netbsd",
        target_os = "openbsd"
    ))]
    {
        Some(0x0100)
    }
    #[cfg(all(
        target_os = "linux",
        any(
            target_arch = "x86_64",
            target_arch = "x86",
            target_arch = "riscv64",
            target_arch = "riscv32",
            target_arch = "loongarch64",
            target_arch = "s390x"
        )
    ))]
    {
        Some(0x20000)
    }
    #[cfg(all(target_os = "linux", any(target_arch = "aarch64", target_arch = "arm")))]
    {
        // Linux ARM/AArch64 O_NOFOLLOW is octal 0o100000 (0x8000); 0x10000 is O_DIRECT.
        Some(0o100000)
    }
    #[cfg(not(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "dragonfly",
        target_os = "netbsd",
        target_os = "openbsd",
        all(
            target_os = "linux",
            any(
                target_arch = "x86_64",
                target_arch = "x86",
                target_arch = "riscv64",
                target_arch = "riscv32",
                target_arch = "loongarch64",
                target_arch = "s390x",
                target_arch = "aarch64",
                target_arch = "arm"
            )
        )
    )))]
    {
        None
    }
}

/// Platform-specific `O_NONBLOCK` flag so opening a malicious FIFO never blocks indefinitely
/// before `fstat` rejects non-regular files (regular files ignore `O_NONBLOCK` per POSIX).
#[cfg(unix)]
const fn unix_o_nonblock() -> Option<i32> {
    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "dragonfly",
        target_os = "netbsd",
        target_os = "openbsd"
    ))]
    {
        Some(0x0004)
    }
    #[cfg(all(
        target_os = "linux",
        any(
            target_arch = "x86_64",
            target_arch = "x86",
            target_arch = "aarch64",
            target_arch = "arm",
            target_arch = "riscv64",
            target_arch = "riscv32",
            target_arch = "loongarch64",
            target_arch = "s390x"
        )
    ))]
    {
        Some(0x0800)
    }
    #[cfg(not(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "dragonfly",
        target_os = "netbsd",
        target_os = "openbsd",
        all(
            target_os = "linux",
            any(
                target_arch = "x86_64",
                target_arch = "x86",
                target_arch = "aarch64",
                target_arch = "arm",
                target_arch = "riscv64",
                target_arch = "riscv32",
                target_arch = "loongarch64",
                target_arch = "s390x"
            )
        )
    )))]
    {
        None
    }
}

#[cfg(unix)]
const fn unix_hardened_open_flags() -> i32 {
    let nofollow = match unix_o_nofollow() {
        Some(f) => f,
        None => 0,
    };
    let nonblock = match unix_o_nonblock() {
        Some(f) => f,
        None => 0,
    };
    nofollow | nonblock
}

fn sqlite_sidecar_paths(db_path: &Path) -> [PathBuf; 3] {
    let build = |suffix: &str| {
        let mut os = OsString::from(db_path.as_os_str());
        os.push(suffix);
        PathBuf::from(os)
    };
    [build("-wal"), build("-shm"), build("-journal")]
}

/// Validates or securely creates the SQLite parent directory (`0o700` for newly created directories),
/// rejecting symlinks, non-directories, and group/world-writable directories on Unix.
fn prepare_secure_data_dir(dir: &Path) -> Result<(), PrismError> {
    match fs::symlink_metadata(dir) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
                tracing::error!(
                    path = %dir.display(),
                    "Refusing to open SQLite store in symlink or non-directory data_dir"
                );
                return Err(PrismError::InternalError);
            }
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let mode = meta.permissions().mode() & 0o777;
                if mode & 0o022 != 0 {
                    tracing::error!(
                        path = %dir.display(),
                        mode = format_args!("{mode:04o}"),
                        "Refusing to open SQLite store in group/world-writable directory"
                    );
                    return Err(PrismError::InternalError);
                }
            }
            Ok(())
        }
        Err(err) if err.kind() == ErrorKind::NotFound => {
            let mut builder = DirBuilder::new();
            builder.recursive(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::DirBuilderExt;
                builder.mode(DATA_DIR_MODE);
            }
            builder.create(dir).map_err(|create_err| {
                tracing::error!(
                    error = %create_err,
                    path = %dir.display(),
                    "Failed to securely create data_dir"
                );
                PrismError::InternalError
            })?;

            let meta = fs::symlink_metadata(dir).map_err(|meta_err| {
                tracing::error!(
                    error = %meta_err,
                    path = %dir.display(),
                    "Failed to stat newly created data_dir"
                );
                PrismError::InternalError
            })?;
            if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
                tracing::error!(
                    path = %dir.display(),
                    "Newly created data_dir is unexpectedly a symlink or non-directory"
                );
                return Err(PrismError::InternalError);
            }
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                fs::set_permissions(dir, fs::Permissions::from_mode(DATA_DIR_MODE)).map_err(
                    |perm_err| {
                        tracing::error!(
                            error = %perm_err,
                            path = %dir.display(),
                            "Failed to set 0700 permissions on newly created data_dir"
                        );
                        PrismError::InternalError
                    },
                )?;
            }
            Ok(())
        }
        Err(err) => {
            tracing::error!(
                error = %err,
                path = %dir.display(),
                "Failed to inspect data_dir metadata"
            );
            Err(PrismError::InternalError)
        }
    }
}

/// Safely creates/validates the SQLite database file and any existing `-wal`/`-shm`/`-journal`
/// sidecars BEFORE `rusqlite::Connection::open` using `O_NOFOLLOW` on Unix to prevent symlink
/// traversal, special device hijacking, and world-readable creation windows.
fn prepare_secure_db_and_sidecars(db_path: &Path) -> Result<(), PrismError> {
    // 1. Pre-check db_path via symlink_metadata so special files (FIFO/socket/dir) or symlinks
    //    are rejected before attempting open().
    match fs::symlink_metadata(db_path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                tracing::error!(
                    path = %db_path.display(),
                    "Refusing to open SQLite database at symlink or non-regular file"
                );
                return Err(PrismError::InternalError);
            }
        }
        Err(err) if err.kind() == ErrorKind::NotFound => {}
        Err(err) => {
            tracing::error!(
                error = %err,
                path = %db_path.display(),
                "Failed to stat SQLite database path"
            );
            return Err(PrismError::InternalError);
        }
    }

    // 2. Atomically create/open db_path with O_NOFOLLOW | O_NONBLOCK and mode 0o600, then verify
    //    fd metadata and fchmod(0o600) so there is zero world-readable window, no symlink TOCTOU,
    //    and no indefinite blocking on a malicious FIFO.
    let mut opts = OpenOptions::new();
    opts.read(true).write(true).create(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(DB_FILE_MODE);
        let flags = unix_hardened_open_flags();
        if flags != 0 {
            opts.custom_flags(flags);
        }
    }

    let file = opts.open(db_path).map_err(|err| {
        tracing::error!(
            error = %err,
            path = %db_path.display(),
            "Failed secure O_NOFOLLOW open/create of SQLite database file"
        );
        PrismError::InternalError
    })?;

    let meta = file.metadata().map_err(|err| {
        tracing::error!(
            error = %err,
            path = %db_path.display(),
            "Failed to inspect opened SQLite database file metadata"
        );
        PrismError::InternalError
    })?;
    if !meta.file_type().is_file() {
        tracing::error!(
            path = %db_path.display(),
            "SQLite database path resolved to a non-regular file (special device/FIFO/socket)"
        );
        return Err(PrismError::InternalError);
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        file.set_permissions(fs::Permissions::from_mode(DB_FILE_MODE))
            .map_err(|err| {
                tracing::error!(
                    error = %err,
                    path = %db_path.display(),
                    "Failed to enforce 0600 permissions on SQLite database file"
                );
                PrismError::InternalError
            })?;
    }
    drop(file);

    // 3. Validate any pre-existing SQLite sidecars (`-wal`, `-shm`, `-journal`) using O_NOFOLLOW
    //    before SQLite opens or locks them.
    for sidecar in sqlite_sidecar_paths(db_path) {
        match fs::symlink_metadata(&sidecar) {
            Err(err) if err.kind() == ErrorKind::NotFound => continue,
            Err(err) => {
                tracing::error!(
                    error = %err,
                    path = %sidecar.display(),
                    "Failed to stat SQLite sidecar path"
                );
                return Err(PrismError::InternalError);
            }
            Ok(meta) => {
                if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                    tracing::error!(
                        path = %sidecar.display(),
                        "Refusing to open SQLite store with symlink or non-regular sidecar file"
                    );
                    return Err(PrismError::InternalError);
                }
            }
        }

        let mut sidecar_opts = OpenOptions::new();
        sidecar_opts.read(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            let flags = unix_hardened_open_flags();
            if flags != 0 {
                sidecar_opts.custom_flags(flags);
            }
        }
        let sidecar_file = sidecar_opts.open(&sidecar).map_err(|err| {
            tracing::error!(
                error = %err,
                path = %sidecar.display(),
                "Failed secure O_NOFOLLOW verification of SQLite sidecar file"
            );
            PrismError::InternalError
        })?;
        let sidecar_meta = sidecar_file.metadata().map_err(|err| {
            tracing::error!(
                error = %err,
                path = %sidecar.display(),
                "Failed to inspect SQLite sidecar metadata"
            );
            PrismError::InternalError
        })?;
        if !sidecar_meta.file_type().is_file() {
            tracing::error!(
                path = %sidecar.display(),
                "SQLite sidecar is not a regular file"
            );
            return Err(PrismError::InternalError);
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            sidecar_file
                .set_permissions(fs::Permissions::from_mode(DB_FILE_MODE))
                .map_err(|err| {
                    tracing::error!(
                        error = %err,
                        path = %sidecar.display(),
                        "Failed to enforce 0600 permissions on SQLite sidecar file"
                    );
                    PrismError::InternalError
                })?;
        }
    }

    Ok(())
}

/// Enforces `0o600` permissions on `db_path` and any materialized `-wal`/`-shm`/`-journal`
/// files AFTER SQLite opens and enables WAL mode.
///
/// NOTE: Uses `symlink_metadata` + `set_permissions` (`chmod`) rather than opening/closing
/// a duplicate fd on active `-shm`/`-wal` files so POSIX `fcntl` locks held by the open
/// SQLite `Connection` in this process are never disturbed.
fn enforce_post_open_sqlite_permissions(db_path: &Path) -> Result<(), PrismError> {
    let mut paths = Vec::with_capacity(4);
    paths.push((db_path.to_path_buf(), true));
    for sidecar in sqlite_sidecar_paths(db_path) {
        paths.push((sidecar, false));
    }

    for (path, must_exist) in paths {
        let meta = match fs::symlink_metadata(&path) {
            Ok(meta) => meta,
            Err(err) if err.kind() == ErrorKind::NotFound && !must_exist => continue,
            Err(err) => {
                tracing::error!(
                    error = %err,
                    path = %path.display(),
                    "Failed to stat SQLite file after open"
                );
                return Err(PrismError::InternalError);
            }
        };

        if meta.file_type().is_symlink() || !meta.file_type().is_file() {
            tracing::error!(
                path = %path.display(),
                "SQLite file unexpectedly became a symlink or non-regular file after open"
            );
            return Err(PrismError::InternalError);
        }

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&path, fs::Permissions::from_mode(DB_FILE_MODE)).map_err(
                |err| {
                    tracing::error!(
                        error = %err,
                        path = %path.display(),
                        "Failed to set 0600 permissions on SQLite file after open"
                    );
                    PrismError::InternalError
                },
            )?;
            let verified = fs::symlink_metadata(&path).map_err(|err| {
                tracing::error!(
                    error = %err,
                    path = %path.display(),
                    "Failed to re-verify SQLite file permissions"
                );
                PrismError::InternalError
            })?;
            if verified.file_type().is_symlink()
                || !verified.file_type().is_file()
                || (verified.permissions().mode() & 0o777) != DB_FILE_MODE
            {
                tracing::error!(
                    path = %path.display(),
                    "SQLite file failed post-open 0600 regular-file verification"
                );
                return Err(PrismError::InternalError);
            }
        }
    }

    Ok(())
}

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

/// Returns `true` if a free-form text snippet embeds API keys, bearer tokens, private key blocks,
/// or Luhn-valid payment card numbers so local browsing memory never persists secret tokens.
pub fn contains_sensitive_secret(text: &str) -> bool {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return false;
    }
    if looks_like_sensitive_value(trimmed) {
        return true;
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.contains("bearer ")
        || lower.contains("-----begin ")
        || lower.contains("sk-or-v1-")
        || lower.contains("sk-ant-")
        || lower.contains("sk-proj-")
        || lower.contains("ghp_")
        || lower.contains("gho_")
    {
        return true;
    }
    for token in trimmed.split_whitespace() {
        let stripped = token
            .trim_matches(|c: char| matches!(c, '"' | '\'' | ',' | ';' | '(' | ')' | '[' | ']'));
        if looks_like_sensitive_value(stripped) {
            return true;
        }
    }
    // Also detect space/hyphen-separated 13-19 digit Luhn card numbers embedded in prose.
    let mut digit_run: Vec<u32> = Vec::new();
    for ch in trimmed.chars() {
        if let Some(d) = ch.to_digit(10) {
            digit_run.push(d);
        } else if ch == ' ' || ch == '-' {
            continue;
        } else {
            if (13..=19).contains(&digit_run.len()) && passes_luhn(&digit_run) {
                return true;
            }
            digit_run.clear();
        }
    }
    (13..=19).contains(&digit_run.len()) && passes_luhn(&digit_run)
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
            prepare_secure_data_dir(dir)?;
            let path = dir.join(DB_FILENAME);
            prepare_secure_db_and_sidecars(&path)?;
            let conn = Connection::open(&path).map_err(|err| {
                tracing::error!(error = %err, path = %path.display(), "Failed to open SQLite store");
                PrismError::InternalError
            })?;
            (conn, Some(path))
        };

        // Configure busy_timeout immediately after opening SQLite (before WAL / schema DDL)
        // so concurrent multi-process / high-frequency MCP access retries instead of failing with SQLITE_BUSY.
        conn.execute_batch("PRAGMA busy_timeout = 5000;")
            .map_err(|err| {
                tracing::error!(error = %err, "Failed to configure SQLite PRAGMA busy_timeout = 5000");
                PrismError::InternalError
            })?;

        let storage = Self {
            conn: Mutex::new(conn),
            db_path,
        };
        storage.initialize_schema()?;
        if let Some(ref path) = storage.db_path {
            enforce_post_open_sqlite_permissions(path)?;
        }
        Ok(storage)
    }

    pub fn in_memory() -> Result<Self, PrismError> {
        Self::open(":memory:")
    }

    pub fn db_path(&self) -> Option<&Path> {
        self.db_path.as_deref()
    }

    pub(crate) fn with_connection<T, F>(&self, f: F) -> Result<T, PrismError>
    where
        F: FnOnce(&Connection) -> Result<T, PrismError>,
    {
        let conn = self.conn.lock().map_err(|_| PrismError::InternalError)?;
        f(&conn)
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

            CREATE TABLE IF NOT EXISTS browsing_memory_entries (
                id TEXT PRIMARY KEY NOT NULL,
                url TEXT NOT NULL UNIQUE,
                origin TEXT NOT NULL,
                title TEXT NOT NULL,
                summary TEXT NOT NULL,
                key_claims_json TEXT NOT NULL,
                token_weights_json TEXT NOT NULL,
                visited_at_epoch INTEGER NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_browsing_memory_entries_visited_at
                ON browsing_memory_entries (visited_at_epoch DESC);

            CREATE INDEX IF NOT EXISTS idx_browsing_memory_entries_origin
                ON browsing_memory_entries (origin);

            CREATE TABLE IF NOT EXISTS browsing_memory_links (
                source_id TEXT NOT NULL,
                target_id TEXT NOT NULL,
                relation_type TEXT NOT NULL CHECK(relation_type IN ('related', 'contradicts')),
                score REAL NOT NULL,
                rationale TEXT NOT NULL,
                PRIMARY KEY (source_id, target_id),
                FOREIGN KEY (source_id) REFERENCES browsing_memory_entries(id) ON DELETE CASCADE,
                FOREIGN KEY (target_id) REFERENCES browsing_memory_entries(id) ON DELETE CASCADE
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
                vec![
                    "browsing_memory_entries",
                    "browsing_memory_links",
                    "shield_modes",
                    "tab_hibernation_snapshots"
                ]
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

    #[test]
    fn sqlite_busy_timeout_is_5000_ms_for_in_memory_and_file_stores() {
        let mem_store = PrismStorage::in_memory().unwrap();
        let mem_timeout: i64 = mem_store
            .with_connection(|conn| {
                conn.query_row("PRAGMA busy_timeout;", [], |row| row.get(0))
                    .map_err(|_| PrismError::InternalError)
            })
            .unwrap();
        assert_eq!(
            mem_timeout, 5000,
            "in-memory PrismStorage must configure PRAGMA busy_timeout = 5000"
        );

        let temp_dir = std::env::temp_dir().join(format!(
            "prism-core-busy-timeout-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&temp_dir);

        let file_store = PrismStorage::open(temp_dir.to_str().unwrap()).unwrap();
        let (file_timeout, journal_mode): (i64, String) = file_store
            .with_connection(|conn| {
                let timeout = conn
                    .query_row("PRAGMA busy_timeout;", [], |row| row.get(0))
                    .map_err(|_| PrismError::InternalError)?;
                let mode: String = conn
                    .query_row("PRAGMA journal_mode;", [], |row| row.get(0))
                    .map_err(|_| PrismError::InternalError)?;
                Ok((timeout, mode))
            })
            .unwrap();
        assert_eq!(
            file_timeout, 5000,
            "file-backed PrismStorage must configure PRAGMA busy_timeout = 5000"
        );
        assert_eq!(journal_mode.to_ascii_lowercase(), "wal");

        drop(file_store);
        let _ = fs::remove_dir_all(&temp_dir);
    }

    #[cfg(unix)]
    mod sec06_unix_tests {
        use super::*;
        use std::os::unix::fs::{symlink, PermissionsExt};
        use std::os::unix::net::UnixListener;
        use std::sync::atomic::{AtomicU64, Ordering};

        static SEQ: AtomicU64 = AtomicU64::new(1);

        fn unique_temp_dir(label: &str) -> PathBuf {
            let n = SEQ.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir()
                .join(format!("prism-sec06-{label}-{}-{n}", std::process::id()));
            let _ = fs::remove_dir_all(&dir);
            dir
        }

        #[test]
        fn sec06_new_data_dir_0700_and_sqlite_files_0600() {
            let dir = unique_temp_dir("perms");
            let db_path = dir.join(DB_FILENAME);

            {
                let store = PrismStorage::open(dir.to_str().unwrap()).unwrap();
                // Trigger a write so WAL / SHM files are materialized while connection is open.
                store
                    .set_shield_mode("https://example.com", ShieldMode::Aggressive)
                    .unwrap();

                let dir_mode = fs::symlink_metadata(&dir).unwrap().permissions().mode() & 0o777;
                assert_eq!(
                    dir_mode, 0o700,
                    "newly created data_dir must be 0700, got {dir_mode:04o}"
                );

                let db_mode = fs::symlink_metadata(&db_path).unwrap().permissions().mode() & 0o777;
                assert_eq!(
                    db_mode, 0o600,
                    "prism_state.sqlite3 must be 0600, got {db_mode:04o}"
                );

                for sidecar in sqlite_sidecar_paths(&db_path) {
                    if let Ok(meta) = fs::symlink_metadata(&sidecar) {
                        assert!(meta.file_type().is_file());
                        let mode = meta.permissions().mode() & 0o777;
                        assert_eq!(
                            mode,
                            0o600,
                            "SQLite sidecar {} must be 0600, got {mode:04o}",
                            sidecar.display()
                        );
                    }
                }
            }

            // Re-opening a pre-existing DB file with overly broad permissions (0644) MUST tighten it to 0600.
            fs::set_permissions(&db_path, fs::Permissions::from_mode(0o644)).unwrap();
            {
                let _reopened = PrismStorage::open(dir.to_str().unwrap()).unwrap();
                let tightened =
                    fs::symlink_metadata(&db_path).unwrap().permissions().mode() & 0o777;
                assert_eq!(tightened, 0o600);
            }

            let _ = fs::remove_dir_all(&dir);
        }

        #[test]
        fn sec06_rejects_db_symlink_and_dangling_symlink() {
            // 1. Symlink pointing to an existing victim file MUST be rejected without modifying target.
            let dir = unique_temp_dir("db-symlink");
            fs::create_dir_all(&dir).unwrap();
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();

            let victim_dir = unique_temp_dir("victim");
            fs::create_dir_all(&victim_dir).unwrap();
            let victim_file = victim_dir.join("sensitive.txt");
            fs::write(&victim_file, b"DO_NOT_TOUCH").unwrap();

            let db_symlink = dir.join(DB_FILENAME);
            symlink(&victim_file, &db_symlink).unwrap();

            let err = PrismStorage::open(dir.to_str().unwrap()).err();
            assert_eq!(err, Some(PrismError::InternalError));
            assert_eq!(fs::read(&victim_file).unwrap(), b"DO_NOT_TOUCH");

            // 2. Dangling symlink MUST ALSO be rejected and MUST NOT create the target file.
            fs::remove_file(&db_symlink).unwrap();
            let dangling_target = victim_dir.join("must_not_be_created.db");
            symlink(&dangling_target, &db_symlink).unwrap();

            let dangling_err = PrismStorage::open(dir.to_str().unwrap()).err();
            assert_eq!(dangling_err, Some(PrismError::InternalError));
            assert!(
                !dangling_target.exists(),
                "O_NOFOLLOW must prevent creating dangling symlink target"
            );

            let _ = fs::remove_dir_all(&dir);
            let _ = fs::remove_dir_all(&victim_dir);
        }

        #[test]
        fn sec06_rejects_sidecar_wal_and_shm_symlinks() {
            for suffix in ["-wal", "-shm", "-journal"] {
                let dir = unique_temp_dir(&format!("sidecar{}", suffix.trim_start_matches('-')));
                fs::create_dir_all(&dir).unwrap();
                fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();

                let victim_dir = unique_temp_dir("sidecar-victim");
                fs::create_dir_all(&victim_dir).unwrap();
                let victim_target = victim_dir.join("target.txt");
                fs::write(&victim_target, b"ORIGINAL").unwrap();

                let sidecar_path = dir.join(format!("{DB_FILENAME}{suffix}"));
                symlink(&victim_target, &sidecar_path).unwrap();

                let err = PrismStorage::open(dir.to_str().unwrap()).err();
                assert_eq!(
                    err,
                    Some(PrismError::InternalError),
                    "SQLite sidecar symlink {suffix} MUST be rejected"
                );
                assert_eq!(fs::read(&victim_target).unwrap(), b"ORIGINAL");

                let _ = fs::remove_dir_all(&dir);
                let _ = fs::remove_dir_all(&victim_dir);
            }
        }

        #[test]
        fn sec06_rejects_symlink_dir_world_writable_dir_and_non_regular_db_file() {
            // 1. Symlinked data_dir rejected.
            let real_dir = unique_temp_dir("real-dir");
            fs::create_dir_all(&real_dir).unwrap();
            fs::set_permissions(&real_dir, fs::Permissions::from_mode(0o700)).unwrap();

            let link_parent = unique_temp_dir("link-parent");
            fs::create_dir_all(&link_parent).unwrap();
            let dir_link = link_parent.join("linked_data_dir");
            symlink(&real_dir, &dir_link).unwrap();

            assert_eq!(
                PrismStorage::open(dir_link.to_str().unwrap()).err(),
                Some(PrismError::InternalError)
            );

            // 2. Group/world-writable data_dir (0777) rejected.
            let wide_dir = unique_temp_dir("wide-dir");
            fs::create_dir_all(&wide_dir).unwrap();
            fs::set_permissions(&wide_dir, fs::Permissions::from_mode(0o777)).unwrap();
            assert_eq!(
                PrismStorage::open(wide_dir.to_str().unwrap()).err(),
                Some(PrismError::InternalError)
            );

            // 3. Special non-regular file (Unix domain socket) at db_path rejected.
            let sock_dir = unique_temp_dir("sock-dir");
            fs::create_dir_all(&sock_dir).unwrap();
            fs::set_permissions(&sock_dir, fs::Permissions::from_mode(0o700)).unwrap();
            let sock_path = sock_dir.join(DB_FILENAME);
            let _listener = UnixListener::bind(&sock_path).unwrap();

            assert_eq!(
                PrismStorage::open(sock_dir.to_str().unwrap()).err(),
                Some(PrismError::InternalError)
            );

            let _ = fs::remove_dir_all(&real_dir);
            let _ = fs::remove_dir_all(&link_parent);
            let _ = fs::remove_dir_all(&wide_dir);
            let _ = fs::remove_dir_all(&sock_dir);
        }

        #[test]
        fn cr08_unix_hardened_open_flags_defined_and_rejects_fifo_without_blocking() {
            #[cfg(target_os = "macos")]
            {
                assert_eq!(unix_o_nofollow(), Some(0x0100));
                assert_eq!(unix_o_nonblock(), Some(0x0004));
                assert_eq!(unix_hardened_open_flags(), 0x0104);
            }
            #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
            {
                assert_eq!(unix_o_nofollow(), Some(0x20000));
                assert_eq!(unix_o_nonblock(), Some(0x0800));
            }
            #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
            {
                assert_eq!(unix_o_nofollow(), Some(0o100000));
                assert_eq!(unix_o_nofollow(), Some(0x8000));
                assert_eq!(unix_o_nonblock(), Some(0x0800));
            }

            // 1. Malicious FIFO at db_path MUST be rejected immediately without blocking.
            let fifo_dir = unique_temp_dir("fifo-db");
            fs::create_dir_all(&fifo_dir).unwrap();
            fs::set_permissions(&fifo_dir, fs::Permissions::from_mode(0o700)).unwrap();
            let fifo_db = fifo_dir.join(DB_FILENAME);
            let status = std::process::Command::new("mkfifo")
                .arg(&fifo_db)
                .status()
                .expect("invoke mkfifo for db");
            assert!(status.success(), "mkfifo must succeed");
            assert_eq!(
                PrismStorage::open(fifo_dir.to_str().unwrap()).err(),
                Some(PrismError::InternalError)
            );

            // 2. Malicious FIFO at sidecar `-wal` path MUST also be rejected immediately without blocking.
            let wal_fifo_dir = unique_temp_dir("fifo-wal");
            fs::create_dir_all(&wal_fifo_dir).unwrap();
            fs::set_permissions(&wal_fifo_dir, fs::Permissions::from_mode(0o700)).unwrap();
            let fifo_wal = wal_fifo_dir.join(format!("{DB_FILENAME}-wal"));
            let status = std::process::Command::new("mkfifo")
                .arg(&fifo_wal)
                .status()
                .expect("invoke mkfifo for wal");
            assert!(status.success(), "mkfifo must succeed");
            assert_eq!(
                PrismStorage::open(wal_fifo_dir.to_str().unwrap()).err(),
                Some(PrismError::InternalError)
            );

            let _ = fs::remove_dir_all(&fifo_dir);
            let _ = fs::remove_dir_all(&wal_fifo_dir);
        }
    }
}

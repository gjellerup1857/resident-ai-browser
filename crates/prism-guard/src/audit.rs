use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::types::{GuardError, RedActionPolicy, RiskTier};

/// Event categories persisted in the local append-only security audit log.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AuditEventType {
    ActionEvaluated,
    ExpertAutoApproved,
    RedActionPrompted,
    ZeroAiBlocked,
    TaintDetected,
    PolicyUpdatedFromNativeUi,
    PolicyAutoReverted,
    PolicyRevertedOnWindowClose,
}

/// Single JSONL record written to the local append-only Audit Log.
///
/// SECURITY INVARIANT: Never include raw sensitive input values (passwords, card numbers,
/// API keys, or OAuth tokens) in `action_summary`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuditLogEntry {
    pub timestamp: String,
    pub timestamp_unix_ms: u64,
    pub event_type: AuditEventType,
    pub target_domain: String,
    pub action_summary: String,
    pub tier: RiskTier,
    pub decision: String,
    pub policy_mode: RedActionPolicy,
    pub is_cross_origin_taint: bool,
}

/// Append-only local JSONL audit log for security decisions and Expert Mode auto-approvals.
///
/// Intentionally exposes NO truncate, overwrite, or delete methods.
#[derive(Debug, Clone)]
pub struct AuditLog {
    path: PathBuf,
}

impl AuditLog {
    /// Creates an append-only `AuditLog` handle targeting `path`.
    /// Parent directories are created automatically on append if needed.
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self { path: path.into() }
    }

    /// Returns the filesystem path of the JSONL audit log file.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Appends a single `AuditLogEntry` as one JSON line and flushes to disk.
    pub fn append(&self, entry: &AuditLogEntry) -> Result<(), GuardError> {
        if let Some(parent) = self.path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent).map_err(|e| {
                    GuardError::AuditLogError(format!("create_dir_all failed: {e}"))
                })?;
            }
        }

        let mut opts = OpenOptions::new();
        opts.create(true).append(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }

        let mut file = opts
            .open(&self.path)
            .map_err(|e| GuardError::AuditLogError(format!("open append failed: {e}")))?;

        let mut line = serde_json::to_string(entry)
            .map_err(|e| GuardError::AuditLogError(format!("serialize failed: {e}")))?;
        line.push('\n');

        file.write_all(line.as_bytes())
            .map_err(|e| GuardError::AuditLogError(format!("write failed: {e}")))?;
        file.flush()
            .map_err(|e| GuardError::AuditLogError(format!("flush failed: {e}")))?;
        Ok(())
    }

    /// Reads all persisted JSONL entries in chronological append order (read-only).
    /// Returns an empty `Vec` if the log file does not exist yet.
    pub fn read_all(&self) -> Result<Vec<AuditLogEntry>, GuardError> {
        if !self.path.exists() {
            return Ok(Vec::new());
        }

        let file = File::open(&self.path)
            .map_err(|e| GuardError::AuditLogError(format!("open read failed: {e}")))?;
        let reader = BufReader::new(file);
        let mut entries = Vec::new();
        for (line_no, line_res) in reader.lines().enumerate() {
            let line = line_res.map_err(|e| {
                GuardError::AuditLogError(format!("read line {} failed: {e}", line_no + 1))
            })?;
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let entry: AuditLogEntry = serde_json::from_str(trimmed).map_err(|e| {
                GuardError::AuditLogError(format!(
                    "parse JSONL entry at line {} failed: {e}",
                    line_no + 1
                ))
            })?;
            entries.push(entry);
        }
        Ok(entries)
    }

    /// Returns the number of persisted audit entries (read-only).
    pub fn entry_count(&self) -> Result<usize, GuardError> {
        Ok(self.read_all()?.len())
    }
}

/// Formats a `SystemTime` into `(rfc3339_utc_string, unix_millis)` with zero external dependencies.
pub fn format_utc_timestamp(now: SystemTime) -> (String, u64) {
    let dur = now.duration_since(UNIX_EPOCH).unwrap_or_default();
    let total_secs = dur.as_secs();
    let millis = dur.subsec_millis();
    let unix_ms = total_secs
        .saturating_mul(1000)
        .saturating_add(u64::from(millis));

    let days = (total_secs / 86_400) as i64;
    let secs_of_day = total_secs % 86_400;
    let hour = secs_of_day / 3_600;
    let minute = (secs_of_day % 3_600) / 60;
    let second = secs_of_day % 60;

    let (year, month, day) = civil_from_days(days);
    let formatted =
        format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}.{millis:03}Z");
    (formatted, unix_ms)
}

/// Converts days since 1970-01-01 to proleptic Gregorian `(year, month, day)`.
/// Algorithm by Howard Hinnant (`civil_from_days`, public domain).
fn civil_from_days(days_since_unix_epoch: i64) -> (i64, u32, u32) {
    let z = days_since_unix_epoch + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64; // [0, 146096]
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365; // [0, 399]
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
    let mp = (5 * doy + 2) / 153; // [0, 11]
    let d = doy - (153 * mp + 2) / 5 + 1; // [1, 31]
    let m = if mp < 10 { mp + 3 } else { mp - 9 }; // [1, 12]
    let year = y + i64::from(m <= 2);
    (year, m as u32, d as u32)
}

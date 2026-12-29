use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, BufRead, BufReader, BufWriter, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::types::{GuardError, RedActionPolicy, RiskTier};

/// Default maximum size of the active audit log file before rotating to `<path>.1` (10 MiB).
pub const DEFAULT_MAX_AUDIT_LOG_BYTES: u64 = 10 * 1024 * 1024;

#[cfg(unix)]
const AUDIT_FILE_MODE: u32 = 0o600;
#[cfg(unix)]
const AUDIT_DIR_MODE: u32 = 0o700;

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
        // Octal 0o400000 == 0x20000 on x86/x86_64/riscv/loongarch/s390x Linux.
        Some(0o400000)
    }
    #[cfg(all(target_os = "linux", any(target_arch = "aarch64", target_arch = "arm")))]
    {
        // Octal 0o100000 == 0x8000 on ARM/AArch64 Linux (0x10000 is O_DIRECT!).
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

fn ensure_parent_dir(parent: &Path) -> Result<(), GuardError> {
    if parent.as_os_str().is_empty() {
        return Ok(());
    }
    let mut builder = DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(AUDIT_DIR_MODE);
    }
    builder
        .create(parent)
        .map_err(|e| GuardError::AuditLogError(format!("create_dir_all failed: {e}")))
}

fn verify_regular_file_fd(file: &File, op: &str) -> Result<fs::Metadata, GuardError> {
    let meta = file
        .metadata()
        .map_err(|e| GuardError::AuditLogError(format!("{op} fstat failed: {e}")))?;
    if !meta.file_type().is_file() {
        return Err(GuardError::AuditLogError(format!(
            "refusing to {op} audit log: target is not a regular file"
        )));
    }
    Ok(meta)
}

fn enforce_owner_only_mode(file: &File, meta: &fs::Metadata) -> Result<(), GuardError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let current_mode = meta.permissions().mode() & 0o7777;
        if current_mode != AUDIT_FILE_MODE {
            file.set_permissions(fs::Permissions::from_mode(AUDIT_FILE_MODE))
                .map_err(|e| {
                    GuardError::AuditLogError(format!("set_permissions 0600 failed: {e}"))
                })?;
        }
    }
    #[cfg(not(unix))]
    let _ = (file, meta);
    Ok(())
}

fn reject_symlink_fallback(path: &Path, op: &str) -> Result<(), GuardError> {
    #[cfg(unix)]
    if unix_o_nofollow().is_none() {
        if let Ok(meta) = fs::symlink_metadata(path) {
            if meta.file_type().is_symlink() {
                return Err(GuardError::AuditLogError(format!(
                    "refusing to {op} audit log: target is a symlink"
                )));
            }
        }
    }
    #[cfg(not(unix))]
    let _ = (path, op);
    Ok(())
}

fn open_append_hardened(path: &Path) -> Result<(File, fs::Metadata), GuardError> {
    reject_symlink_fallback(path, "append")?;

    let mut opts = OpenOptions::new();
    opts.create(true).append(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(AUDIT_FILE_MODE);
        let flags = unix_hardened_open_flags();
        if flags != 0 {
            opts.custom_flags(flags);
        }
    }

    let file = opts
        .open(path)
        .map_err(|e| GuardError::AuditLogError(format!("open append failed: {e}")))?;

    let meta = verify_regular_file_fd(&file, "append")?;
    enforce_owner_only_mode(&file, &meta)?;
    Ok((file, meta))
}

fn open_existing_readonly_hardened(path: &Path, op: &str) -> Result<Option<File>, GuardError> {
    reject_symlink_fallback(path, op)?;

    let mut opts = OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        let flags = unix_hardened_open_flags();
        if flags != 0 {
            opts.custom_flags(flags);
        }
    }

    match opts.open(path) {
        Ok(file) => Ok(Some(file)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(GuardError::AuditLogError(format!("open {op} failed: {e}"))),
    }
}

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
/// Features:
/// - SEC-06 hardened I/O (`O_NOFOLLOW | O_NONBLOCK` + `fstat` regular-file verification + `fchmod 0o600`).
/// - Buffered JSONL serialization via [`BufWriter`] with immediate flush per record to avoid
///   tiny fragmented `write(2)` syscalls without sacrificing audit durability.
/// - Bounded size rotation to `<path>.1` (default [`DEFAULT_MAX_AUDIT_LOG_BYTES`] = 10 MiB).
///
/// Intentionally exposes NO truncate, overwrite, or delete methods.
#[derive(Debug, Clone)]
pub struct AuditLog {
    path: PathBuf,
    max_file_bytes: u64,
    write_lock: Arc<Mutex<()>>,
}

impl AuditLog {
    /// Creates an append-only `AuditLog` handle targeting `path` with the default
    /// [`DEFAULT_MAX_AUDIT_LOG_BYTES`] (10 MiB) size-rotation threshold.
    /// Parent directories are created automatically on append if needed.
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self {
            path: path.into(),
            max_file_bytes: DEFAULT_MAX_AUDIT_LOG_BYTES,
            write_lock: Arc::new(Mutex::new(())),
        }
    }

    /// Configures a custom maximum byte size before rotating to `<path>.1` (clamped to `>= 1`).
    pub fn with_max_file_bytes(mut self, max_file_bytes: u64) -> Self {
        self.max_file_bytes = max_file_bytes.max(1);
        self
    }

    /// Returns the filesystem path of the active JSONL audit log file.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Returns the filesystem path of the single rotated archive file (`<path>.1`).
    pub fn rotated_path(&self) -> PathBuf {
        let mut os = self.path.as_os_str().to_os_string();
        os.push(".1");
        PathBuf::from(os)
    }

    /// Returns the configured byte threshold that triggers rotation to `<path>.1`.
    pub const fn max_file_bytes(&self) -> u64 {
        self.max_file_bytes
    }

    /// Appends a single `AuditLogEntry` as one JSON line using buffered I/O and flushes to disk.
    ///
    /// Security hardening (CWE-367 / CWE-732):
    /// - Newly created parent directories receive `0o700` permissions on Unix.
    /// - Opens the log file with `O_NOFOLLOW | O_NONBLOCK` (atomically refusing symlinks with
    ///   `ELOOP` and avoiding FIFO deadlocks) and `0o600` creation mode.
    /// - Validates via `fstat` (`file.metadata()`) on the opened file descriptor that the
    ///   target is a regular file (rejecting FIFOs, devices, and directories).
    /// - Tightens existing regular-file permissions to `0o600` via `fchmod` (`file.set_permissions`).
    /// - When the active file reaches `max_file_bytes`, safely rotates it to `<path>.1` with
    ///   `O_NOFOLLOW | O_NONBLOCK` + `fstat` + `fchmod 0o600` checks (refusing symlinks or
    ///   non-regular `.1` targets), then creates a fresh `0o600` file via `O_NOFOLLOW`.
    pub fn append(&self, entry: &AuditLogEntry) -> Result<(), GuardError> {
        let _guard = self
            .write_lock
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());

        if let Some(parent) = self.path.parent() {
            ensure_parent_dir(parent)?;
        }

        let (mut file, meta) = open_append_hardened(&self.path)?;

        if meta.len() > 0 && meta.len() >= self.max_file_bytes {
            drop(file);
            self.rotate_to_backup_hardened()?;
            let (fresh_file, _) = open_append_hardened(&self.path)?;
            file = fresh_file;
        }

        let mut writer = BufWriter::new(file);
        serde_json::to_writer(&mut writer, entry)
            .map_err(|e| GuardError::AuditLogError(format!("serialize failed: {e}")))?;
        writer
            .write_all(b"\n")
            .map_err(|e| GuardError::AuditLogError(format!("write failed: {e}")))?;
        writer
            .flush()
            .map_err(|e| GuardError::AuditLogError(format!("flush failed: {e}")))?;
        Ok(())
    }

    fn rotate_to_backup_hardened(&self) -> Result<(), GuardError> {
        let rotated_path = self.rotated_path();

        // Pre-validate existing `<path>.1` with O_NOFOLLOW | O_NONBLOCK + fstat so symlinks
        // (including dangling symlinks), FIFOs, devices, or directories are refused fail-closed.
        if let Some(existing_rotated) = open_existing_readonly_hardened(&rotated_path, "rotate")? {
            let existing_meta = verify_regular_file_fd(&existing_rotated, "rotate")?;
            enforce_owner_only_mode(&existing_rotated, &existing_meta)?;
        }

        fs::rename(&self.path, &rotated_path)
            .map_err(|e| GuardError::AuditLogError(format!("rotate rename failed: {e}")))?;

        // Re-verify rotated `<path>.1` with O_NOFOLLOW | O_NONBLOCK + fstat + fchmod 0o600.
        let rotated_file = open_existing_readonly_hardened(&rotated_path, "rotate-verify")?
            .ok_or_else(|| {
                GuardError::AuditLogError(
                    "rotate verify failed: rotated archive missing after rename".to_string(),
                )
            })?;
        let rotated_meta = verify_regular_file_fd(&rotated_file, "rotate-verify")?;
        enforce_owner_only_mode(&rotated_file, &rotated_meta)?;
        Ok(())
    }

    /// Reads all persisted JSONL entries in chronological append order (read-only).
    /// Returns an empty `Vec` if the log file does not exist yet.
    /// Rejects symlinks and non-regular files without TOCTOU.
    pub fn read_all(&self) -> Result<Vec<AuditLogEntry>, GuardError> {
        Self::read_entries_from_path(&self.path)
    }

    /// Reads all persisted JSONL entries from the rotated `<path>.1` archive (read-only).
    /// Returns an empty `Vec` if no rotated file exists yet.
    pub fn read_rotated(&self) -> Result<Vec<AuditLogEntry>, GuardError> {
        Self::read_entries_from_path(&self.rotated_path())
    }

    fn read_entries_from_path(path: &Path) -> Result<Vec<AuditLogEntry>, GuardError> {
        let Some(file) = open_existing_readonly_hardened(path, "read")? else {
            return Ok(Vec::new());
        };

        let _ = verify_regular_file_fd(&file, "read")?;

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

    /// Returns the number of persisted audit entries in the active log file (read-only).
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

#[cfg(all(test, unix))]
mod tests {
    use std::os::unix::fs::{symlink, PermissionsExt};
    use std::process::Command;

    use super::*;

    fn test_entry(summary: &str) -> AuditLogEntry {
        AuditLogEntry {
            timestamp: "2026-01-01T00:00:00.000Z".to_string(),
            timestamp_unix_ms: 1_767_225_600_000,
            event_type: AuditEventType::ActionEvaluated,
            target_domain: "example.com".to_string(),
            action_summary: summary.to_string(),
            tier: RiskTier::Yellow,
            decision: "allowed".to_string(),
            policy_mode: RedActionPolicy::Strict,
            is_cross_origin_taint: false,
        }
    }

    fn temp_test_dir(tag: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("prism_guard_audit_{tag}_{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp dir");
        dir
    }

    #[test]
    fn unix_o_nofollow_is_defined_on_supported_targets() {
        #[cfg(target_os = "macos")]
        assert_eq!(unix_o_nofollow(), Some(0x0100));
        #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
        assert_eq!(unix_o_nofollow(), Some(0o400000));
        #[cfg(all(target_os = "linux", any(target_arch = "aarch64", target_arch = "arm")))]
        assert_eq!(unix_o_nofollow(), Some(0o100000));
    }

    #[test]
    fn rejects_fifo_without_blocking() {
        let dir = temp_test_dir("fifo");
        let fifo_path = dir.join("audit.fifo");

        let status = Command::new("mkfifo")
            .arg(&fifo_path)
            .status()
            .expect("invoke mkfifo");
        assert!(status.success(), "mkfifo must succeed");

        let log = AuditLog::new(&fifo_path);
        let append_err = log
            .append(&test_entry("fifo append"))
            .expect_err("append MUST reject FIFO without blocking");
        assert!(matches!(append_err, GuardError::AuditLogError(_)));

        let read_err = log
            .read_all()
            .expect_err("read_all MUST reject FIFO without blocking");
        assert!(matches!(read_err, GuardError::AuditLogError(_)));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn rotates_audit_log_at_size_limit_and_preserves_0600_permissions() {
        let dir = temp_test_dir("rotate_ok");
        let log_path = dir.join("security_audit.jsonl");

        let entry1 = test_entry("entry-1-triggers-limit");
        let entry1_size = serde_json::to_string(&entry1).unwrap().len() as u64 + 1;
        let log = AuditLog::new(&log_path).with_max_file_bytes(entry1_size);
        assert_eq!(log.max_file_bytes(), entry1_size);
        assert_eq!(log.rotated_path(), dir.join("security_audit.jsonl.1"));

        // 1st append writes to active file (reaches exact threshold).
        log.append(&entry1).expect("append entry 1");
        assert!(!log.rotated_path().exists());
        assert_eq!(log.entry_count().expect("count 1"), 1);

        // Intentionally widen active file permissions to verify rotation tightens .1 to 0o600.
        fs::set_permissions(&log_path, fs::Permissions::from_mode(0o644)).expect("chmod 0644");

        // 2nd append rotates entry 1 into `<path>.1` and creates a fresh 0o600 active file.
        let entry2 = test_entry("entry-2-triggers-limit");
        log.append(&entry2).expect("append entry 2 with rotation");

        assert!(log.rotated_path().exists(), "rotated .1 archive must exist");
        let active_entries = log.read_all().expect("read active");
        let rotated_entries = log.read_rotated().expect("read rotated");
        assert_eq!(active_entries, vec![entry2.clone()]);
        assert_eq!(rotated_entries, vec![entry1]);

        let active_mode = fs::metadata(&log_path).unwrap().permissions().mode() & 0o777;
        let rotated_mode = fs::metadata(log.rotated_path())
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(active_mode, 0o600, "fresh active log must be 0o600");
        assert_eq!(rotated_mode, 0o600, "rotated .1 archive must be 0o600");

        // 3rd append rotates again (since entry 2 also reached `entry1_size`), replacing `.1` with entry 2.
        let entry3 = test_entry("entry-3-short");
        log.append(&entry3).expect("append entry 3");
        assert_eq!(log.read_all().expect("read active 3"), vec![entry3.clone()]);
        assert_eq!(
            log.read_rotated().expect("read rotated 3"),
            vec![entry2.clone()]
        );

        // 4th append does NOT rotate yet because `entry3` is strictly smaller than `entry1_size`.
        let entry4 = test_entry("entry-4-same-file");
        log.append(&entry4)
            .expect("append entry 4 without rotation");
        assert_eq!(log.read_all().expect("read active 4"), vec![entry3, entry4]);
        assert_eq!(log.read_rotated().expect("read rotated 4"), vec![entry2]);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn rotation_rejects_symlink_and_fifo_at_rotated_backup_path() {
        let dir = temp_test_dir("rotate_symlink");
        let log_path = dir.join("audit.jsonl");
        let victim_path = dir.join("victim.txt");
        fs::write(&victim_path, "PROTECTED\n").expect("write victim");

        let entry1 = test_entry("first-entry");
        let threshold = serde_json::to_string(&entry1).unwrap().len() as u64;
        let log = AuditLog::new(&log_path).with_max_file_bytes(threshold);
        log.append(&entry1).expect("append entry 1");

        // Case 1: Existing symlink at `<path>.1` MUST be rejected without touching victim.
        symlink(&victim_path, log.rotated_path()).expect("symlink .1 to victim");
        let err = log
            .append(&test_entry("second-entry-blocked"))
            .expect_err("rotation MUST reject symlink at .1");
        assert!(matches!(err, GuardError::AuditLogError(_)));
        assert_eq!(
            fs::read_to_string(&victim_path).unwrap(),
            "PROTECTED\n",
            "symlink victim must remain untouched"
        );
        // Active file still preserves entry 1.
        assert_eq!(log.read_all().unwrap(), vec![entry1.clone()]);
        fs::remove_file(log.rotated_path()).unwrap();

        // Case 2: Dangling symlink at `<path>.1` MUST also be rejected without creating target.
        let dangling_target = dir.join("must_not_exist.jsonl");
        symlink(&dangling_target, log.rotated_path()).expect("create dangling .1 symlink");
        let dangling_err = log
            .append(&test_entry("dangling-blocked"))
            .expect_err("rotation MUST reject dangling symlink at .1");
        assert!(matches!(dangling_err, GuardError::AuditLogError(_)));
        assert!(!dangling_target.exists());
        fs::remove_file(log.rotated_path()).unwrap();

        // Case 3: FIFO at `<path>.1` MUST be rejected without blocking.
        let status = Command::new("mkfifo")
            .arg(log.rotated_path())
            .status()
            .expect("invoke mkfifo");
        assert!(status.success());
        let fifo_err = log
            .append(&test_entry("fifo-backup-blocked"))
            .expect_err("rotation MUST reject FIFO at .1 without blocking");
        assert!(matches!(fifo_err, GuardError::AuditLogError(_)));

        let _ = fs::remove_dir_all(&dir);
    }
}

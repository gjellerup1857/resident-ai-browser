//! CSPRNG 256-bit Bearer Token generation, constant-time verification, and `0600` isolated
//! token file persistence for the local `127.0.0.1` MCP HTTP server.

use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::Path;
use std::sync::atomic::{compiler_fence, Ordering};

use rand::rngs::OsRng;
use rand::RngCore;

use crate::error::TransportError;

/// Entropy length in bytes (256 bits).
pub const TOKEN_BYTES_LEN: usize = 32;
/// Hex-encoded token length in ASCII characters (64 hex chars).
pub const TOKEN_HEX_LEN: usize = TOKEN_BYTES_LEN * 2;
/// Required POSIX file mode for the ephemeral local MCP token file.
pub const TOKEN_FILE_MODE: u32 = 0o600;
/// Maximum byte length permitted when reading an isolated token file (64 hex chars + optional newline).
const MAX_TOKEN_FILE_BYTES: u64 = (TOKEN_HEX_LEN + 16) as u64;

#[cfg(test)]
static TEST_DROP_ZEROIZED_COUNT: std::sync::atomic::AtomicUsize =
    std::sync::atomic::AtomicUsize::new(0);

/// Ephemeral 256-bit CSPRNG bearer token.
///
/// - [`fmt::Debug`] is deliberately redacted to avoid accidental secret leakage in logs.
/// - [`Drop`] overwrites the underlying heap buffer with volatile zeroes (`write_volatile` +
///   `compiler_fence(Ordering::SeqCst)`) so secrets do not linger in freed memory (CWE-316).
/// - Each [`Clone`] owns its own buffer and independently zeroizes it upon drop.
#[derive(Clone)]
pub struct BearerToken {
    hex: String,
}

impl Drop for BearerToken {
    fn drop(&mut self) {
        zeroize_string(&mut self.hex);
        #[cfg(test)]
        {
            TEST_DROP_ZEROIZED_COUNT.fetch_add(1, Ordering::SeqCst);
        }
    }
}

impl fmt::Debug for BearerToken {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("BearerToken([REDACTED])")
    }
}

impl PartialEq for BearerToken {
    fn eq(&self, other: &Self) -> bool {
        constant_time_eq(self.hex.as_bytes(), other.hex.as_bytes())
    }
}

impl Eq for BearerToken {}

impl BearerToken {
    /// Generates a fresh 256-bit (64 lowercase hex characters) token using the OS CSPRNG.
    pub fn generate() -> Self {
        let mut raw = [0u8; TOKEN_BYTES_LEN];
        OsRng.fill_bytes(&mut raw);
        let hex = encode_lower_hex(&raw);
        zeroize_bytes(&mut raw);
        Self { hex }
    }

    /// Parses an existing 64-character hex bearer token after validating its length and charset.
    pub fn from_hex(hex: impl Into<String>) -> Result<Self, TransportError> {
        let mut s = hex.into();
        if s.len() != TOKEN_HEX_LEN || !s.bytes().all(|b| b.is_ascii_hexdigit()) {
            zeroize_string(&mut s);
            return Err(TransportError::InvalidTokenFormat(format!(
                "expected {TOKEN_HEX_LEN} hex characters"
            )));
        }
        s.make_ascii_lowercase();
        Ok(Self { hex: s })
    }

    /// Returns the raw 64-character hex token string.
    pub fn as_str(&self) -> &str {
        &self.hex
    }

    /// Compares a candidate token against this secret in constant time.
    pub fn verify_constant_time(&self, candidate: &str) -> bool {
        constant_time_eq(self.hex.as_bytes(), candidate.as_bytes())
    }

    /// Verifies an HTTP `Authorization` header value (`Bearer <token>`) in constant time.
    pub fn verify_authorization_header(&self, header_value: &str) -> bool {
        let Some(candidate) = header_value.strip_prefix("Bearer ") else {
            return false;
        };
        if candidate.is_empty() || candidate.bytes().any(|b| b.is_ascii_whitespace()) {
            return false;
        }
        self.verify_constant_time(candidate)
    }

    /// Persists the bearer token to `path` with strict `0o600` owner-only permissions on Unix.
    ///
    /// Opens the target directly with `O_NOFOLLOW` (no check-then-use symlink TOCTOU), verifies
    /// the opened file descriptor via `fstat` (`File::metadata`) is a regular file, enforces
    /// `0o600` via `fchmod` before truncating or writing secret bytes, syncs to disk, and
    /// re-verifies the opened descriptor's permissions before closing.
    pub fn write_isolated_file(&self, path: &Path) -> Result<(), TransportError> {
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                let mut dir_builder = fs::DirBuilder::new();
                dir_builder.recursive(true);
                #[cfg(unix)]
                {
                    use std::os::unix::fs::DirBuilderExt;
                    dir_builder.mode(0o700);
                }
                dir_builder.create(parent)?;
            }
        }

        let mut opts = OpenOptions::new();
        // Do NOT pass `.truncate(true)` here so we never truncate a non-regular file or widen
        // exposure on a pre-existing file before `fstat` + `fchmod(0o600)`.
        opts.write(true).create(true);

        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(TOKEN_FILE_MODE);
            let mut flags = 0i32;
            if let Some(nonblock) = unix_o_nonblock_flag() {
                flags |= nonblock;
            }
            if let Some(nofollow) = unix_o_nofollow_flag() {
                flags |= nofollow;
            } else if let Ok(meta) = fs::symlink_metadata(path) {
                if meta.file_type().is_symlink() {
                    return Err(TransportError::Io(std::io::Error::new(
                        std::io::ErrorKind::InvalidInput,
                        format!(
                            "refusing to write bearer token to symlink: {}",
                            path.display()
                        ),
                    )));
                }
            }
            if flags != 0 {
                opts.custom_flags(flags);
            }
        }

        #[cfg(not(unix))]
        if let Ok(meta) = fs::symlink_metadata(path) {
            if meta.file_type().is_symlink() {
                return Err(TransportError::Io(std::io::Error::new(
                    std::io::ErrorKind::InvalidInput,
                    format!(
                        "refusing to write bearer token to symlink: {}",
                        path.display()
                    ),
                )));
            }
        }

        let mut file = opts.open(path)?;

        // Verify via `fstat` on the already-opened descriptor that this is a regular file.
        let open_meta = file.metadata()?;
        if !open_meta.file_type().is_file() {
            return Err(TransportError::Io(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                format!("token path is not a regular file: {}", path.display()),
            )));
        }

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            // Explicitly enforce 0o600 via `fchmod` on the opened descriptor BEFORE writing any
            // secret material, closing any exposure window if the file pre-existed with wider mode.
            file.set_permissions(fs::Permissions::from_mode(TOKEN_FILE_MODE))?;
        }

        file.set_len(0)?;
        file.write_all(self.hex.as_bytes())?;
        file.sync_all()?;

        verify_open_file_permissions(&file, path)
    }

    /// Reads a bearer token from `path` safely using `O_NOFOLLOW` and `fstat` regular-file +
    /// `0o600` permission checks on the opened descriptor.
    pub fn read_isolated_file(path: &Path) -> Result<Self, TransportError> {
        let mut file = open_readonly_nofollow(path)?;
        verify_open_file_permissions(&file, path)?;

        let meta = file.metadata()?;
        if meta.len() > MAX_TOKEN_FILE_BYTES {
            return Err(TransportError::InvalidTokenFormat(format!(
                "token file exceeds maximum length ({MAX_TOKEN_FILE_BYTES} bytes)"
            )));
        }

        let mut raw = String::new();
        Read::by_ref(&mut file)
            .take(MAX_TOKEN_FILE_BYTES + 1)
            .read_to_string(&mut raw)?;

        let trimmed = raw.trim().to_owned();
        zeroize_string(&mut raw);
        Self::from_hex(trimmed)
    }
}

/// Verifies that `path` refers directly (without following symlinks) to a regular file with exact
/// `0o600` permissions on Unix, using `O_NOFOLLOW` + `fstat` (`File::metadata`) on the opened fd.
pub fn verify_token_file_permissions(path: &Path) -> Result<(), TransportError> {
    let file = open_readonly_nofollow(path)?;
    verify_open_file_permissions(&file, path)
}

fn open_readonly_nofollow(path: &Path) -> Result<File, TransportError> {
    let mut opts = OpenOptions::new();
    opts.read(true);

    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        let mut flags = 0i32;
        if let Some(nonblock) = unix_o_nonblock_flag() {
            flags |= nonblock;
        }
        if let Some(nofollow) = unix_o_nofollow_flag() {
            flags |= nofollow;
        } else {
            let meta = fs::symlink_metadata(path)?;
            if meta.file_type().is_symlink() {
                return Err(TransportError::Io(std::io::Error::new(
                    std::io::ErrorKind::InvalidInput,
                    format!("refusing to open token symlink: {}", path.display()),
                )));
            }
        }
        if flags != 0 {
            opts.custom_flags(flags);
        }
    }

    #[cfg(not(unix))]
    {
        let meta = fs::symlink_metadata(path)?;
        if meta.file_type().is_symlink() {
            return Err(TransportError::Io(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                format!("refusing to open token symlink: {}", path.display()),
            )));
        }
    }

    Ok(opts.open(path)?)
}

fn verify_open_file_permissions(file: &File, path: &Path) -> Result<(), TransportError> {
    let meta = file.metadata()?;
    if !meta.file_type().is_file() {
        return Err(TransportError::Io(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            format!("token path is not a regular file: {}", path.display()),
        )));
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let actual_mode = meta.permissions().mode() & 0o777;
        if actual_mode != TOKEN_FILE_MODE {
            return Err(TransportError::InvalidTokenPermissions {
                path: path.display().to_string(),
                actual_mode,
            });
        }
    }

    Ok(())
}

/// Returns the platform-specific `O_NOFOLLOW` flag bitmask for `open(2)` without adding a `libc`
/// dependency.
#[cfg(unix)]
const fn unix_o_nofollow_flag() -> Option<i32> {
    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "dragonfly",
        target_os = "openbsd",
        target_os = "netbsd"
    ))]
    {
        Some(0x0100)
    }
    #[cfg(all(
        any(target_os = "linux", target_os = "android"),
        any(
            target_arch = "x86",
            target_arch = "x86_64",
            target_arch = "riscv32",
            target_arch = "riscv64",
            target_arch = "loongarch64"
        )
    ))]
    {
        Some(0o400000)
    }
    #[cfg(all(
        any(target_os = "linux", target_os = "android"),
        any(target_arch = "arm", target_arch = "aarch64")
    ))]
    {
        Some(0o100000)
    }
    #[cfg(not(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "dragonfly",
        target_os = "openbsd",
        target_os = "netbsd",
        all(
            any(target_os = "linux", target_os = "android"),
            any(
                target_arch = "x86",
                target_arch = "x86_64",
                target_arch = "riscv32",
                target_arch = "riscv64",
                target_arch = "loongarch64",
                target_arch = "arm",
                target_arch = "aarch64"
            )
        )
    )))]
    {
        None
    }
}

/// Returns the platform-specific `O_NONBLOCK` flag bitmask for `open(2)` without adding a `libc`
/// dependency so malicious FIFOs fail/return immediately instead of stalling the thread forever.
#[cfg(unix)]
const fn unix_o_nonblock_flag() -> Option<i32> {
    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "dragonfly",
        target_os = "openbsd",
        target_os = "netbsd"
    ))]
    {
        Some(0x0004)
    }
    #[cfg(all(
        any(target_os = "linux", target_os = "android"),
        any(
            target_arch = "x86",
            target_arch = "x86_64",
            target_arch = "arm",
            target_arch = "aarch64",
            target_arch = "riscv32",
            target_arch = "riscv64",
            target_arch = "loongarch64"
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
        target_os = "openbsd",
        target_os = "netbsd",
        all(
            any(target_os = "linux", target_os = "android"),
            any(
                target_arch = "x86",
                target_arch = "x86_64",
                target_arch = "arm",
                target_arch = "aarch64",
                target_arch = "riscv32",
                target_arch = "riscv64",
                target_arch = "loongarch64"
            )
        )
    )))]
    {
        None
    }
}

/// Overwrites every byte in `bytes` with `0u8` using volatile writes + a `SeqCst` compiler fence
/// to prevent dead-store elimination.
fn zeroize_bytes(bytes: &mut [u8]) {
    for byte in bytes.iter_mut() {
        // SAFETY: `byte` is a valid, aligned, exclusively borrowed mutable reference to a `u8`.
        unsafe {
            std::ptr::write_volatile(byte as *mut u8, 0u8);
        }
    }
    compiler_fence(Ordering::SeqCst);
}

/// Overwrites both initialized bytes and spare capacity of `s` with `0u8` using volatile writes
/// and clears its length.
pub(crate) fn zeroize_string(s: &mut String) {
    // SAFETY: We only write `0u8` (valid ASCII/UTF-8 NUL) into initialized bytes and spare
    // capacity, and then clear the length to 0, preserving `String`'s UTF-8 invariant.
    let vec = unsafe { s.as_mut_vec() };
    zeroize_bytes(vec.as_mut_slice());
    for slot in vec.spare_capacity_mut() {
        // SAFETY: `slot.as_mut_ptr()` points to valid writable spare capacity owned by `vec`.
        unsafe {
            std::ptr::write_volatile(slot.as_mut_ptr(), 0u8);
        }
    }
    compiler_fence(Ordering::SeqCst);
    vec.clear();
}

/// Constant-time byte-slice comparison whose loop iterates over the full `expected` slice without
/// short-circuiting on mismatched bytes.
pub fn constant_time_eq(expected: &[u8], candidate: &[u8]) -> bool {
    let mut diff: u8 = if expected.len() == candidate.len() {
        0
    } else {
        1
    };

    for (idx, &exp_byte) in expected.iter().enumerate() {
        let cand_byte = candidate.get(idx).copied().unwrap_or(0);
        diff |= std::hint::black_box(exp_byte ^ cand_byte);
    }

    std::hint::black_box(diff) == 0
}

fn encode_lower_hex(bytes: &[u8]) -> String {
    const HEX_DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX_DIGITS[(b >> 4) as usize] as char);
        out.push(HEX_DIGITS[(b & 0x0f) as usize] as char);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn unique_test_path(tag: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!(
            "prism-mcp-token-unit-{tag}-{}-{nanos}.token",
            std::process::id()
        ))
    }

    #[test]
    fn zeroize_bytes_and_string_overwrite_secret_buffers_including_spare_capacity() {
        let mut raw = [0xA5u8; TOKEN_BYTES_LEN];
        zeroize_bytes(&mut raw);
        assert!(raw.iter().all(|&b| b == 0));

        let mut secret = String::with_capacity(128);
        secret.push_str(&"ab".repeat(TOKEN_BYTES_LEN));
        // Seed spare capacity with non-zero bytes to confirm spare capacity is also scrubbed.
        unsafe {
            for slot in secret.as_mut_vec().spare_capacity_mut() {
                slot.write(0xFE);
            }
        }

        let cap_before = secret.capacity();
        assert!(cap_before >= 128);
        zeroize_string(&mut secret);
        assert!(secret.is_empty());
        assert_eq!(secret.capacity(), cap_before);

        // SAFETY: `zeroize_string` wrote `0u8` across `0..cap_before` before clearing length, so
        // every byte in `0..cap_before` is initialized and owned by `secret`.
        let full_buf = unsafe { std::slice::from_raw_parts(secret.as_ptr(), cap_before) };
        assert!(
            full_buf.iter().all(|&b| b == 0),
            "all initialized and spare-capacity bytes must be zeroized"
        );
    }

    #[test]
    fn bearer_token_drop_zeroizes_original_and_clones() {
        let before = TEST_DROP_ZEROIZED_COUNT.load(Ordering::SeqCst);

        let token = BearerToken::generate();
        let cloned = token.clone();
        assert_eq!(token, cloned);

        // Verify in-place zeroization on a real BearerToken buffer before drop (no UAF/UB).
        let mut inspectable = token.clone();
        let cap = inspectable.hex.capacity();
        assert_eq!(inspectable.hex.len(), TOKEN_HEX_LEN);
        zeroize_string(&mut inspectable.hex);
        assert!(inspectable.hex.is_empty());
        let scrubbed = unsafe { std::slice::from_raw_parts(inspectable.hex.as_ptr(), cap) };
        assert!(scrubbed.iter().all(|&b| b == 0));

        drop(inspectable);
        drop(cloned);
        drop(token);

        let after = TEST_DROP_ZEROIZED_COUNT.load(Ordering::SeqCst);
        assert!(
            after >= before + 3,
            "every BearerToken instance and clone must execute Drop zeroization (delta={})",
            after - before
        );
    }

    #[cfg(unix)]
    #[test]
    fn token_file_o_nofollow_rejects_symlinks_to_sensitive_target_and_enforces_0600() {
        use std::os::unix::fs::PermissionsExt;

        let sensitive_target = unique_test_path("sensitive-target");
        let symlink_path = unique_test_path("symlink-to-sensitive");
        let fresh_path = unique_test_path("fresh-0600");

        std::fs::write(&sensitive_target, b"ORIGINAL-SENSITIVE-DATA").unwrap();
        std::fs::set_permissions(&sensitive_target, fs::Permissions::from_mode(0o600)).unwrap();
        std::os::unix::fs::symlink(&sensitive_target, &symlink_path).unwrap();

        let tok = BearerToken::generate();

        // Writing through a symlink must fail via O_NOFOLLOW and leave the target untouched.
        let write_err = tok.write_isolated_file(&symlink_path).unwrap_err();
        assert!(matches!(write_err, TransportError::Io(_)));
        assert_eq!(
            std::fs::read(&sensitive_target).unwrap(),
            b"ORIGINAL-SENSITIVE-DATA"
        );

        // Verifying or reading through a symlink must also fail via O_NOFOLLOW.
        assert!(matches!(
            verify_token_file_permissions(&symlink_path),
            Err(TransportError::Io(_))
        ));
        assert!(matches!(
            BearerToken::read_isolated_file(&symlink_path),
            Err(TransportError::Io(_))
        ));

        // Dangling symlink must also be refused by O_NOFOLLOW (must NOT create target).
        let dangling_target = unique_test_path("dangling-target");
        let dangling_link = unique_test_path("dangling-link");
        std::os::unix::fs::symlink(&dangling_target, &dangling_link).unwrap();
        assert!(matches!(
            tok.write_isolated_file(&dangling_link),
            Err(TransportError::Io(_))
        ));
        assert!(!dangling_target.exists());

        // Creating a fresh token file must set exact 0o600 permissions and round-trip cleanly.
        tok.write_isolated_file(&fresh_path).unwrap();
        let mode = fs::metadata(&fresh_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, TOKEN_FILE_MODE);
        verify_token_file_permissions(&fresh_path).unwrap();
        let loaded = BearerToken::read_isolated_file(&fresh_path).unwrap();
        assert_eq!(loaded, tok);

        let _ = fs::remove_file(&symlink_path);
        let _ = fs::remove_file(&sensitive_target);
        let _ = fs::remove_file(&dangling_link);
        let _ = fs::remove_file(&fresh_path);
    }

    #[cfg(unix)]
    #[test]
    fn cr07_token_file_o_nonblock_rejects_fifo_without_blocking_and_creates_0700_parent() {
        use std::os::unix::fs::PermissionsExt;
        use std::process::Command;
        use std::time::{Duration, Instant};

        // 1. Parent directory creation must use owner-only 0o700 permissions.
        let nested_dir = unique_test_path("dir-0700");
        let token_path = nested_dir.join("sub").join("mcp.token");
        let tok = BearerToken::generate();
        tok.write_isolated_file(&token_path)
            .expect("write_isolated_file must create nested 0700 parent directories");
        let sub_mode = fs::metadata(token_path.parent().unwrap())
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(
            sub_mode, 0o700,
            "parent directory must be created with 0700"
        );
        let root_mode = fs::metadata(&nested_dir).unwrap().permissions().mode() & 0o777;
        assert_eq!(root_mode, 0o700, "recursive parent directory must be 0700");

        // 2. Named pipe (FIFO) must be rejected immediately without blocking `open(2)`.
        let fifo_path = unique_test_path("malicious-fifo");
        let status = Command::new("mkfifo")
            .arg(&fifo_path)
            .status()
            .expect("mkfifo command should be available on unix");
        assert!(status.success(), "mkfifo must create test FIFO");

        let started = Instant::now();
        let write_err = tok.write_isolated_file(&fifo_path).unwrap_err();
        assert!(matches!(write_err, TransportError::Io(_)));
        let verify_err = verify_token_file_permissions(&fifo_path).unwrap_err();
        assert!(matches!(verify_err, TransportError::Io(_)));
        let read_err = BearerToken::read_isolated_file(&fifo_path).unwrap_err();
        assert!(matches!(read_err, TransportError::Io(_)));
        assert!(
            started.elapsed() < Duration::from_secs(1),
            "FIFO open must fail non-blocking, took {:?}",
            started.elapsed()
        );

        let _ = fs::remove_file(&fifo_path);
        let _ = fs::remove_dir_all(&nested_dir);
    }
}

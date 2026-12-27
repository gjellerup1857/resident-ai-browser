//! CSPRNG 256-bit Bearer Token generation, constant-time verification, and `0600` isolated
//! token file persistence for the local `127.0.0.1` MCP HTTP server.

use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;

use rand::rngs::OsRng;
use rand::RngCore;

use crate::error::TransportError;

/// Entropy length in bytes (256 bits).
pub const TOKEN_BYTES_LEN: usize = 32;
/// Hex-encoded token length in ASCII characters (64 hex chars).
pub const TOKEN_HEX_LEN: usize = TOKEN_BYTES_LEN * 2;
/// Required POSIX file mode for the ephemeral local MCP token file.
pub const TOKEN_FILE_MODE: u32 = 0o600;

/// Ephemeral 256-bit CSPRNG bearer token.
///
/// [`fmt::Debug`] is deliberately redacted to avoid accidental secret leakage in logs.
#[derive(Clone)]
pub struct BearerToken {
    hex: String,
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
        Self {
            hex: encode_lower_hex(&raw),
        }
    }

    /// Parses an existing 64-character hex bearer token after validating its length and charset.
    pub fn from_hex(hex: impl Into<String>) -> Result<Self, TransportError> {
        let s = hex.into();
        if s.len() != TOKEN_HEX_LEN || !s.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(TransportError::InvalidTokenFormat(format!(
                "expected {TOKEN_HEX_LEN} hex characters"
            )));
        }
        Ok(Self {
            hex: s.to_ascii_lowercase(),
        })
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

    /// Persists the bearer token to `path` with strict `0o600` owner-only permissions on Unix,
    /// refusing symlinks and verifying the resulting permissions after writing.
    pub fn write_isolated_file(&self, path: &Path) -> Result<(), TransportError> {
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }

        // Refuse to follow symlinks to avoid symlink-overwrite / token-disclosure attacks.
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

        let mut opts = OpenOptions::new();
        opts.write(true).create(true).truncate(true);

        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(TOKEN_FILE_MODE);
        }

        let mut file = opts.open(path)?;

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            // Explicitly enforce 0600 even if the file already existed with wider permissions.
            file.set_permissions(fs::Permissions::from_mode(TOKEN_FILE_MODE))?;
        }

        file.write_all(self.hex.as_bytes())?;
        file.sync_all()?;
        drop(file);

        verify_token_file_permissions(path)
    }
}

/// Verifies that `path` exists as a regular file with exact `0o600` permissions on Unix.
pub fn verify_token_file_permissions(path: &Path) -> Result<(), TransportError> {
    let meta = fs::symlink_metadata(path)?;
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

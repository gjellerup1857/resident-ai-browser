//! Safe secret handling boundary with zero plaintext persistence.
//!
//! API keys and OAuth tokens are wrapped in [`RedactedSecret`], whose `Debug`
//! and `Display` implementations always render `[REDACTED]`. Secrets are never
//! serialized or written to disk/SQLite by `prism-router`.

use std::collections::HashMap;
use std::fmt;
use std::sync::atomic::{compiler_fence, Ordering};
use std::sync::RwLock;
use thiserror::Error;

/// Error returned by [`SecretStore`] implementations.
#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum SecretStoreError {
    #[error("secret store lock poisoned")]
    LockPoisoned,
    #[error("invalid secret key: {0}")]
    InvalidKey(String),
    #[error("secret backend failure: {0}")]
    Backend(String),
}

/// Securely overwrites every byte in `bytes` with `0u8` using volatile writes
/// followed by a sequentially consistent compiler fence so LLVM Dead-Store
/// Elimination (DSE) cannot elide the wipe.
#[inline(never)]
pub fn zeroize_bytes(bytes: &mut [u8]) {
    let ptr = bytes.as_mut_ptr();
    let len = bytes.len();
    for i in 0..len {
        // SAFETY: `i < len`, so `ptr.add(i)` is strictly within the uniquely
        // borrowed slice `bytes` and valid for byte-aligned volatile writes.
        unsafe {
            std::ptr::write_volatile(ptr.add(i), 0u8);
        }
    }
    compiler_fence(Ordering::SeqCst);
}

/// Securely overwrites the entire allocated capacity of `buf` (both active
/// length and spare capacity) with `0u8` using volatile writes + a `SeqCst`
/// compiler fence, then clears the vector length.
#[inline(never)]
pub fn zeroize_vec(buf: &mut Vec<u8>) {
    let cap = buf.capacity();
    if cap > 0 {
        let ptr = buf.as_mut_ptr();
        for i in 0..cap {
            // SAFETY: `cap > 0` guarantees `ptr` points to a live allocation
            // of at least `cap` bytes uniquely owned by `buf`. Overwriting
            // spare capacity of `Vec<u8>` with `0u8` is always valid.
            unsafe {
                std::ptr::write_volatile(ptr.add(i), 0u8);
            }
        }
        compiler_fence(Ordering::SeqCst);
    }
    buf.clear();
}

/// A secret string wrapper that redacts its contents in `Debug` and `Display`
/// output and zeroes its backing buffer on drop.
///
/// Intentionally does NOT implement `Serialize` so secrets cannot accidentally
/// be persisted into JSON, TOML, or SQLite.
#[derive(Clone, PartialEq, Eq)]
pub struct RedactedSecret {
    bytes: Vec<u8>,
}

impl RedactedSecret {
    /// Creates a new [`RedactedSecret`] from any string-like value.
    pub fn new(value: impl Into<String>) -> Self {
        Self {
            bytes: value.into().into_bytes(),
        }
    }

    /// Exposes the underlying secret value strictly for outbound request
    /// authorization header construction.
    pub fn expose_secret(&self) -> &str {
        std::str::from_utf8(&self.bytes).unwrap_or("")
    }

    /// Returns `true` if the secret is empty.
    pub fn is_empty(&self) -> bool {
        self.bytes.is_empty()
    }

    /// Returns the byte length of the secret without revealing its contents.
    pub fn len(&self) -> usize {
        self.bytes.len()
    }

    /// Securely wipes the backing buffer in place (also invoked by `Drop`).
    fn zeroize_in_place(&mut self) {
        zeroize_vec(&mut self.bytes);
    }
}

impl From<String> for RedactedSecret {
    fn from(value: String) -> Self {
        Self::new(value)
    }
}

impl From<&str> for RedactedSecret {
    fn from(value: &str) -> Self {
        Self::new(value)
    }
}

impl fmt::Debug for RedactedSecret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl fmt::Display for RedactedSecret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl Drop for RedactedSecret {
    fn drop(&mut self) {
        self.zeroize_in_place();
    }
}

/// RAII guard for ephemeral secret-bearing strings (such as `Authorization: Bearer <key>`).
///
/// Pre-allocates exact capacity to avoid unzeroed reallocation copies, redacts
/// itself in `Debug`/`Display`, and securely wipes its full capacity via
/// [`zeroize_vec`] on drop (including on early-return error paths).
pub struct ZeroizingString {
    bytes: Vec<u8>,
}

impl ZeroizingString {
    /// Takes ownership of an existing `String` so it will be securely zeroed on drop.
    pub fn new(value: String) -> Self {
        Self {
            bytes: value.into_bytes(),
        }
    }

    /// Builds `"{prefix}{secret}"` into an exact-capacity buffer without
    /// intermediate reallocations so no unzeroed copy is left behind.
    pub fn with_prefix(prefix: &str, secret: &RedactedSecret) -> Self {
        let secret_bytes = secret.expose_secret().as_bytes();
        let mut bytes = Vec::with_capacity(prefix.len() + secret_bytes.len());
        bytes.extend_from_slice(prefix.as_bytes());
        bytes.extend_from_slice(secret_bytes);
        Self { bytes }
    }

    /// Borrows the ephemeral secret string as `&str`.
    pub fn as_str(&self) -> &str {
        std::str::from_utf8(&self.bytes).unwrap_or("")
    }

    /// Borrows the ephemeral secret string as raw bytes.
    pub fn as_bytes(&self) -> &[u8] {
        &self.bytes
    }

    /// Securely wipes the backing buffer in place (also invoked by `Drop`).
    fn zeroize_in_place(&mut self) {
        zeroize_vec(&mut self.bytes);
    }
}

impl fmt::Debug for ZeroizingString {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl fmt::Display for ZeroizingString {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl Drop for ZeroizingString {
    fn drop(&mut self) {
        self.zeroize_in_place();
    }
}

/// Abstract secret storage boundary.
///
/// Sprint 1 provides [`InMemorySecretStore`] for tests and non-persistent
/// runtimes; Sprint 2 plugs in the macOS Keychain (`Security.framework`)
/// implementation behind this exact trait.
pub trait SecretStore: Send + Sync {
    /// Retrieves a secret by key, returning `Ok(None)` if absent.
    fn get_secret(&self, key: &str) -> Result<Option<RedactedSecret>, SecretStoreError>;

    /// Stores or overwrites a secret for `key`.
    fn set_secret(&self, key: &str, secret: RedactedSecret) -> Result<(), SecretStoreError>;

    /// Deletes a secret for `key`, returning `true` if an entry existed.
    fn delete_secret(&self, key: &str) -> Result<bool, SecretStoreError>;

    /// Checks whether a non-empty secret exists for `key`.
    fn has_secret(&self, key: &str) -> Result<bool, SecretStoreError> {
        Ok(self
            .get_secret(key)?
            .map(|secret| !secret.is_empty())
            .unwrap_or(false))
    }
}

/// Thread-safe, memory-only [`SecretStore`] implementation.
///
/// Never persists secrets to disk or SQLite.
#[derive(Default)]
pub struct InMemorySecretStore {
    entries: RwLock<HashMap<String, RedactedSecret>>,
}

impl InMemorySecretStore {
    /// Creates an empty in-memory secret store.
    pub fn new() -> Self {
        Self::default()
    }

    /// Creates a store pre-populated with key/secret pairs (primarily for tests).
    pub fn from_pairs<I, K, V>(pairs: I) -> Self
    where
        I: IntoIterator<Item = (K, V)>,
        K: Into<String>,
        V: Into<RedactedSecret>,
    {
        let map = pairs
            .into_iter()
            .map(|(k, v)| (k.into(), v.into()))
            .collect();
        Self {
            entries: RwLock::new(map),
        }
    }
}

impl fmt::Debug for InMemorySecretStore {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let count = self.entries.read().map(|guard| guard.len()).unwrap_or(0);
        f.debug_struct("InMemorySecretStore")
            .field("entry_count", &count)
            .field("entries", &"[REDACTED]")
            .finish()
    }
}

impl SecretStore for InMemorySecretStore {
    fn get_secret(&self, key: &str) -> Result<Option<RedactedSecret>, SecretStoreError> {
        if key.trim().is_empty() {
            return Err(SecretStoreError::InvalidKey(
                "secret key must not be empty".to_string(),
            ));
        }
        let guard = self
            .entries
            .read()
            .map_err(|_| SecretStoreError::LockPoisoned)?;
        Ok(guard.get(key).cloned())
    }

    fn set_secret(&self, key: &str, secret: RedactedSecret) -> Result<(), SecretStoreError> {
        if key.trim().is_empty() {
            return Err(SecretStoreError::InvalidKey(
                "secret key must not be empty".to_string(),
            ));
        }
        let mut guard = self
            .entries
            .write()
            .map_err(|_| SecretStoreError::LockPoisoned)?;
        guard.insert(key.to_string(), secret);
        Ok(())
    }

    fn delete_secret(&self, key: &str) -> Result<bool, SecretStoreError> {
        if key.trim().is_empty() {
            return Err(SecretStoreError::InvalidKey(
                "secret key must not be empty".to_string(),
            ));
        }
        let mut guard = self
            .entries
            .write()
            .map_err(|_| SecretStoreError::LockPoisoned)?;
        Ok(guard.remove(key).is_some())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zeroize_bytes_overwrites_entire_slice() {
        let mut buf = b"sk-ant-api03-very-sensitive-token".to_vec();
        zeroize_bytes(&mut buf);
        assert!(buf.iter().all(|&b| b == 0));
    }

    #[test]
    fn zeroize_vec_overwrites_active_and_spare_capacity() {
        let mut buf = Vec::with_capacity(64);
        buf.extend_from_slice(b"Bearer sk-or-v1-secret-payload-1234567890-extra");
        let original_cap = buf.capacity();
        assert!(original_cap >= 64);

        // Shrink length without clearing spare capacity to simulate leftover bytes.
        buf.truncate(10);
        zeroize_vec(&mut buf);

        assert!(buf.is_empty());
        assert_eq!(buf.capacity(), original_cap);
        // Inspect the entire live allocation `[0..original_cap)` before `buf` is dropped.
        let ptr = buf.as_ptr();
        for i in 0..original_cap {
            // SAFETY: `buf` still owns its live allocation of `original_cap` bytes,
            // and `zeroize_vec` initialized every byte in `[0..original_cap)` to `0u8`.
            let byte = unsafe { std::ptr::read_volatile(ptr.add(i)) };
            assert_eq!(byte, 0u8, "non-zero residual byte at offset {i}");
        }
    }

    #[test]
    fn redacted_secret_zeroize_in_place_wipes_full_capacity() {
        let mut raw = String::with_capacity(64);
        raw.push_str("sk-live-super-secret-value-0001");
        let mut secret = RedactedSecret::new(raw);
        let cap = secret.bytes.capacity();
        assert!(cap >= 64);

        secret.zeroize_in_place();
        assert!(secret.is_empty());
        let ptr = secret.bytes.as_ptr();
        for i in 0..cap {
            // SAFETY: `secret.bytes` is still live with capacity `cap` and fully initialized by `zeroize_vec`.
            let byte = unsafe { std::ptr::read_volatile(ptr.add(i)) };
            assert_eq!(byte, 0u8, "non-zero secret byte at offset {i}");
        }
    }

    #[test]
    fn zeroizing_string_bearer_guard_redacts_and_zeroes_without_reallocation() {
        let secret = RedactedSecret::new("sk-or-v1-ephemeral-bearer-token");
        let mut guard = ZeroizingString::with_prefix("Bearer ", &secret);

        assert_eq!(guard.as_str(), "Bearer sk-or-v1-ephemeral-bearer-token");
        assert_eq!(guard.as_bytes(), b"Bearer sk-or-v1-ephemeral-bearer-token");
        assert_eq!(guard.bytes.capacity(), "Bearer ".len() + secret.len());
        assert_eq!(format!("{guard:?}"), "[REDACTED]");
        assert_eq!(format!("{guard}"), "[REDACTED]");
        assert!(!format!("{guard:?}").contains("ephemeral-bearer-token"));

        let cap = guard.bytes.capacity();
        guard.zeroize_in_place();
        assert!(guard.as_bytes().is_empty());
        let ptr = guard.bytes.as_ptr();
        for i in 0..cap {
            // SAFETY: `guard.bytes` still owns its live allocation of `cap` zeroed bytes.
            let byte = unsafe { std::ptr::read_volatile(ptr.add(i)) };
            assert_eq!(byte, 0u8, "non-zero bearer byte at offset {i}");
        }
    }
}

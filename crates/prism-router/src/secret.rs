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
        self.bytes.fill(0);
        compiler_fence(Ordering::SeqCst);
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

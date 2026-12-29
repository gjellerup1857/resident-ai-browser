//! Fast lock-minimal circuit breaker for sub-100ms `:free` model failover.
//!
//! Supports `Closed -> Open -> HalfOpen -> Closed` transitions with single-probe
//! admission in `HalfOpen` to avoid thundering-herd storms during recovery.

use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Reason that triggered a circuit-breaker failure record.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TripReason {
    RateLimited429,
    ServerError5xx(u16),
    TtftTimeout {
        elapsed_ms: u64,
        timeout_ms: u64,
    },
    ConnectionError(String),
    ResponseTooLarge {
        limit_bytes: usize,
        observed_bytes: u64,
    },
}

/// High-level circuit state for observability and tests.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CircuitStateKind {
    Closed,
    Open,
    HalfOpen,
}

/// Point-in-time snapshot of an endpoint's circuit breaker state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CircuitSnapshot {
    pub state: CircuitStateKind,
    pub consecutive_failures: u32,
    pub remaining_cooldown: Option<Duration>,
    pub last_reason: Option<TripReason>,
}

/// Admission decision returned by [`CircuitBreaker::allow_request`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CircuitDecision {
    /// Circuit is closed; dispatch normally.
    Allow,
    /// Cooldown elapsed; this single caller is granted the half-open probe slot.
    AllowHalfOpenProbe,
    /// Circuit is open (or another half-open probe is already in flight); skip immediately.
    RejectOpen { remaining: Duration },
}

/// Configuration for [`CircuitBreaker`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CircuitBreakerConfig {
    /// Consecutive failures required to trip the circuit open (default: `1`).
    pub failure_threshold: u32,
    /// How long the circuit stays open before allowing a half-open probe.
    pub cooldown: Duration,
}

impl Default for CircuitBreakerConfig {
    fn default() -> Self {
        Self {
            failure_threshold: 1,
            cooldown: Duration::from_secs(30),
        }
    }
}

#[derive(Debug, Clone)]
enum EndpointCircuit {
    Closed {
        consecutive_failures: u32,
    },
    Open {
        opened_at: Instant,
        last_reason: TripReason,
    },
    HalfOpen {
        probe_in_flight: bool,
        last_reason: TripReason,
    },
}

impl Default for EndpointCircuit {
    fn default() -> Self {
        Self::Closed {
            consecutive_failures: 0,
        }
    }
}

/// Thread-safe per-endpoint circuit breaker.
///
/// All operations acquire the mutex briefly without awaiting, keeping failover
/// state transitions in the sub-millisecond range.
#[derive(Debug)]
pub struct CircuitBreaker {
    config: CircuitBreakerConfig,
    states: Mutex<HashMap<String, EndpointCircuit>>,
}

impl CircuitBreaker {
    /// Creates a new circuit breaker with the given configuration.
    pub fn new(mut config: CircuitBreakerConfig) -> Self {
        if config.failure_threshold == 0 {
            config.failure_threshold = 1;
        }
        Self {
            config,
            states: Mutex::new(HashMap::new()),
        }
    }

    /// Returns the breaker's immutable configuration.
    pub const fn config(&self) -> CircuitBreakerConfig {
        self.config
    }

    /// Checks whether a request to `endpoint_id` is permitted at `now`.
    pub fn allow_request(&self, endpoint_id: &str, now: Instant) -> CircuitDecision {
        let mut guard = self
            .states
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let entry = guard.entry(endpoint_id.to_string()).or_default();

        match entry {
            EndpointCircuit::Closed { .. } => CircuitDecision::Allow,
            EndpointCircuit::Open {
                opened_at,
                last_reason,
            } => {
                let elapsed = now.saturating_duration_since(*opened_at);
                if elapsed >= self.config.cooldown {
                    let reason = last_reason.clone();
                    *entry = EndpointCircuit::HalfOpen {
                        probe_in_flight: true,
                        last_reason: reason,
                    };
                    CircuitDecision::AllowHalfOpenProbe
                } else {
                    CircuitDecision::RejectOpen {
                        remaining: self.config.cooldown.saturating_sub(elapsed),
                    }
                }
            }
            EndpointCircuit::HalfOpen {
                probe_in_flight, ..
            } => {
                if *probe_in_flight {
                    CircuitDecision::RejectOpen {
                        remaining: Duration::from_millis(0),
                    }
                } else {
                    *probe_in_flight = true;
                    CircuitDecision::AllowHalfOpenProbe
                }
            }
        }
    }

    /// Records a successful call to `endpoint_id`, closing any open/half-open circuit.
    pub fn record_success(&self, endpoint_id: &str) {
        let mut guard = self
            .states
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        guard.insert(
            endpoint_id.to_string(),
            EndpointCircuit::Closed {
                consecutive_failures: 0,
            },
        );
    }

    /// Records a trip-worthy failure for `endpoint_id` at `now`.
    ///
    /// Returns `true` if the circuit is now `Open`.
    pub fn record_failure(&self, endpoint_id: &str, reason: TripReason, now: Instant) -> bool {
        let mut guard = self
            .states
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let entry = guard.entry(endpoint_id.to_string()).or_default();

        match entry {
            EndpointCircuit::Closed {
                consecutive_failures,
            } => {
                *consecutive_failures = consecutive_failures.saturating_add(1);
                if *consecutive_failures >= self.config.failure_threshold {
                    *entry = EndpointCircuit::Open {
                        opened_at: now,
                        last_reason: reason,
                    };
                    true
                } else {
                    false
                }
            }
            EndpointCircuit::Open { .. } | EndpointCircuit::HalfOpen { .. } => {
                *entry = EndpointCircuit::Open {
                    opened_at: now,
                    last_reason: reason,
                };
                true
            }
        }
    }

    /// Releases a half-open probe slot without tripping the breaker (for example,
    /// when a probe failed before hitting the network due to a local config issue).
    pub fn release_half_open_probe(&self, endpoint_id: &str) {
        let mut guard = self
            .states
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if let Some(EndpointCircuit::HalfOpen {
            probe_in_flight, ..
        }) = guard.get_mut(endpoint_id)
        {
            *probe_in_flight = false;
        }
    }

    /// Returns a read-only state snapshot of `endpoint_id` evaluated at `now`.
    pub fn snapshot(&self, endpoint_id: &str, now: Instant) -> CircuitSnapshot {
        let guard = self
            .states
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        match guard.get(endpoint_id) {
            None => CircuitSnapshot {
                state: CircuitStateKind::Closed,
                consecutive_failures: 0,
                remaining_cooldown: None,
                last_reason: None,
            },
            Some(EndpointCircuit::Closed {
                consecutive_failures,
            }) => CircuitSnapshot {
                state: CircuitStateKind::Closed,
                consecutive_failures: *consecutive_failures,
                remaining_cooldown: None,
                last_reason: None,
            },
            Some(EndpointCircuit::Open {
                opened_at,
                last_reason,
            }) => {
                let elapsed = now.saturating_duration_since(*opened_at);
                if elapsed >= self.config.cooldown {
                    CircuitSnapshot {
                        state: CircuitStateKind::HalfOpen,
                        consecutive_failures: self.config.failure_threshold,
                        remaining_cooldown: Some(Duration::ZERO),
                        last_reason: Some(last_reason.clone()),
                    }
                } else {
                    CircuitSnapshot {
                        state: CircuitStateKind::Open,
                        consecutive_failures: self.config.failure_threshold,
                        remaining_cooldown: Some(self.config.cooldown.saturating_sub(elapsed)),
                        last_reason: Some(last_reason.clone()),
                    }
                }
            }
            Some(EndpointCircuit::HalfOpen { last_reason, .. }) => CircuitSnapshot {
                state: CircuitStateKind::HalfOpen,
                consecutive_failures: self.config.failure_threshold,
                remaining_cooldown: Some(Duration::ZERO),
                last_reason: Some(last_reason.clone()),
            },
        }
    }

    /// Resets the state of a specific endpoint back to `Closed`.
    pub fn reset(&self, endpoint_id: &str) {
        let mut guard = self
            .states
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        guard.remove(endpoint_id);
    }
}

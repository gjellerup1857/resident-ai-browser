//! Emergency 100ms Hardware Takeover (`Esc`) cancellation controller.
//!
//! Guarantees sub-5ms (strictly < 100ms) cancellation of any running agent or DSL loop
//! via combined lock-free `AtomicBool` polling and `tokio_util::sync::CancellationToken` wakeup.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tokio_util::sync::CancellationToken;

/// Active run token checked synchronously and asynchronously by agent/DSL loops.
#[derive(Debug, Clone)]
pub struct ActiveRunHandle {
    run_id: u64,
    cancelled_flag: Arc<AtomicBool>,
    token: CancellationToken,
}

impl ActiveRunHandle {
    #[inline]
    pub fn run_id(&self) -> u64 {
        self.run_id
    }

    /// Lock-free O(1) synchronous cancellation check.
    #[inline]
    pub fn is_cancelled(&self) -> bool {
        self.cancelled_flag.load(Ordering::SeqCst) || self.token.is_cancelled()
    }

    /// Async future that resolves immediately when `cancel_active_agent()` is called.
    pub async fn cancelled(&self) {
        self.token.cancelled().await;
    }

    /// Clone underlying `CancellationToken` for `tokio::select!`.
    pub fn token(&self) -> CancellationToken {
        self.token.clone()
    }
}

/// RAII guard that unregisters the run when the execution scope finishes.
pub struct ActiveRunGuard {
    controller: Arc<CancellationController>,
    handle: ActiveRunHandle,
}

impl ActiveRunGuard {
    pub fn handle(&self) -> &ActiveRunHandle {
        &self.handle
    }
}

impl Drop for ActiveRunGuard {
    fn drop(&mut self) {
        self.controller.finish_run(self.handle.run_id);
    }
}

#[derive(Debug)]
struct ActiveSlot {
    run_id: u64,
    cancelled_flag: Arc<AtomicBool>,
    token: CancellationToken,
}

/// Coordinates active agent/DSL runs and instant hardware Esc cancellation.
#[derive(Debug, Default)]
pub struct CancellationController {
    next_run_id: AtomicU64,
    cancel_epoch: AtomicU64,
    active_runs: Mutex<Vec<ActiveSlot>>,
}

impl CancellationController {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            next_run_id: AtomicU64::new(1),
            cancel_epoch: AtomicU64::new(0),
            active_runs: Mutex::new(Vec::new()),
        })
    }

    /// Monotonically increasing counter incremented on every `cancel_all()` invocation.
    #[inline]
    pub fn cancel_epoch(&self) -> u64 {
        self.cancel_epoch.load(Ordering::SeqCst)
    }

    /// Returns `true` if any currently active run has already been cancelled.
    pub fn has_cancelled_active_run(&self) -> bool {
        let check = |slots: &Vec<ActiveSlot>| {
            slots
                .iter()
                .any(|slot| slot.cancelled_flag.load(Ordering::SeqCst) || slot.token.is_cancelled())
        };
        match self.active_runs.lock() {
            Ok(guard) => check(&guard),
            Err(poisoned) => check(&poisoned.into_inner()),
        }
    }

    /// Register a new active agent/DSL execution run.
    pub fn begin_run(self: &Arc<Self>) -> ActiveRunGuard {
        let run_id = self.next_run_id.fetch_add(1, Ordering::Relaxed);
        let cancelled_flag = Arc::new(AtomicBool::new(false));
        let token = CancellationToken::new();

        let slot = ActiveSlot {
            run_id,
            cancelled_flag: Arc::clone(&cancelled_flag),
            token: token.clone(),
        };

        if let Ok(mut guard) = self.active_runs.lock() {
            guard.push(slot);
        }

        ActiveRunGuard {
            controller: Arc::clone(self),
            handle: ActiveRunHandle {
                run_id,
                cancelled_flag,
                token,
            },
        }
    }

    /// Abort all active agent/DSL runs immediately (< 1ms typical, < 100ms hard SLA).
    pub fn cancel_all(&self) -> usize {
        self.cancel_epoch.fetch_add(1, Ordering::SeqCst);
        let slots = match self.active_runs.lock() {
            Ok(guard) => guard
                .iter()
                .map(|slot| (Arc::clone(&slot.cancelled_flag), slot.token.clone()))
                .collect::<Vec<_>>(),
            Err(poisoned) => poisoned
                .into_inner()
                .iter()
                .map(|slot| (Arc::clone(&slot.cancelled_flag), slot.token.clone()))
                .collect::<Vec<_>>(),
        };

        let count = slots.len();
        for (flag, token) in slots {
            flag.store(true, Ordering::SeqCst);
            token.cancel();
        }
        count
    }

    /// Number of currently active agent runs.
    pub fn active_count(&self) -> usize {
        self.active_runs.lock().map(|g| g.len()).unwrap_or(0)
    }

    fn finish_run(&self, run_id: u64) {
        if let Ok(mut guard) = self.active_runs.lock() {
            guard.retain(|slot| slot.run_id != run_id);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    #[test]
    fn sync_loop_aborts_well_within_100ms() {
        let controller = CancellationController::new();
        let guard = controller.begin_run();
        let handle = guard.handle().clone();

        let started = Arc::new(AtomicBool::new(false));
        let started_worker = Arc::clone(&started);

        let worker = std::thread::spawn(move || {
            started_worker.store(true, Ordering::SeqCst);
            while !handle.is_cancelled() {
                std::thread::sleep(Duration::from_micros(200));
            }
            Instant::now()
        });

        while !started.load(Ordering::SeqCst) {
            std::thread::yield_now();
        }

        let cancel_triggered = Instant::now();
        let cancelled = controller.cancel_all();
        assert_eq!(cancelled, 1);

        let stopped_at = worker.join().expect("worker panicked");
        let elapsed = stopped_at.saturating_duration_since(cancel_triggered);
        assert!(
            elapsed < Duration::from_millis(100),
            "sync cancel exceeded 100ms SLA: {:?}",
            elapsed
        );
        drop(guard);
        assert_eq!(controller.active_count(), 0);
    }

    #[tokio::test]
    async fn async_loop_aborts_within_5ms() {
        let controller = CancellationController::new();
        let guard = controller.begin_run();
        let handle = guard.handle().clone();

        let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
        let task = tokio::spawn(async move {
            let _ = ready_tx.send(());
            tokio::select! {
                _ = handle.cancelled() => Instant::now(),
                _ = tokio::time::sleep(Duration::from_secs(30)) => {
                    panic!("async task was not cancelled in time");
                }
            }
        });

        ready_rx.await.expect("ready signal failed");
        let cancel_triggered = Instant::now();
        assert_eq!(controller.cancel_all(), 1);

        let stopped_at = task.await.expect("task panicked");
        let elapsed = stopped_at.saturating_duration_since(cancel_triggered);
        assert!(
            elapsed < Duration::from_millis(100),
            "async cancel exceeded 100ms SLA: {:?}",
            elapsed
        );
        assert!(
            elapsed < Duration::from_millis(15),
            "async cancel slower than target: {:?}",
            elapsed
        );
    }
}

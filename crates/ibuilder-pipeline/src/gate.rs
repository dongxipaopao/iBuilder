//! `ShaderMemoryGate`: holds a new translation (or split job) back while less than `LOW` is left under the ceiling and another one is
//! running -- the running ones finish and give their memory back first. One always runs, so the build cannot stall. The same gate asks
//! the `ThermalGate`: a hot phone starts nothing new (state serious or worse), and Low performance mode runs at most 2 at once
//! (DECISIONS traps 71 and 76).

use crate::log::Log;
use crate::memory::MemSource;
use crate::thermal::{Clock, ThermalGate};
use crate::util::MIB;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

struct State {
    active: usize,
    waits: u64,
}

pub struct ShaderMemoryGate {
    mem: Arc<dyn MemSource>,
    log: Arc<dyn Log>,
    thermal: Option<Arc<ThermalGate>>,
    clock: Arc<dyn Clock>,
    st: Mutex<State>,
    cv: Condvar,
}

impl ShaderMemoryGate {
    /// A translation waits while less than this is left and another is running.
    pub const LOW: u64 = 1600 * MIB;
    /// Kept for reference: a wait no longer times out into low memory (that let extra jobs in
    /// exactly when memory was short and iOS killed the build). One job always runs, so the
    /// gate cannot stall: waiters proceed as running jobs finish and free their memory.
    pub const MAX_WAIT_S: f64 = 30.0;

    pub fn new(
        mem: Arc<dyn MemSource>,
        log: Arc<dyn Log>,
        thermal: Option<Arc<ThermalGate>>,
        #[allow(dead_code)] clock: Arc<dyn Clock>,
    ) -> ShaderMemoryGate {
        ShaderMemoryGate {
            mem,
            log,
            thermal,
            clock,
            st: Mutex::new(State {
                active: 0,
                waits: 0,
            }),
            cv: Condvar::new(),
        }
    }

    fn left(&self) -> u64 {
        self.mem.available()
    }

    /// How many jobs are running through the gate right now.
    pub fn active(&self) -> usize {
        self.st.lock().unwrap().active
    }

    /// How many times a job had to wait.
    pub fn waits(&self) -> u64 {
        self.st.lock().unwrap().waits
    }

    /// Run `f` when the gate lets it through (the Python `wrap(fn)(*args)`).
    pub fn run<R>(&self, f: impl FnOnce() -> R) -> R {
        if let Some(t) = &self.thermal {
            // In gentle mode, pause at serious heat (state >= 2) to stay cool in the background.
            // Otherwise only CRITICAL heat stops new work, governor or not.
            // Parallelism throttling is handled by `adaptive_parallel_cap()` below without per-call sleeps.
            t.wait(if t.gentle() { 2 } else { 3 }, "stage 3");
        }
        let mut noted_wait = false;
        loop {
            // what the app is asked (the memory, a syscall; the thermal cap) is read before the lock, and its log is written after it: the other workers never wait behind them (review r3 §5.4)
            let left = self.left();
            let cap = self
                .thermal
                .as_ref()
                .and_then(|t| t.adaptive_parallel_cap());
            let mut say = None;
            {
                let mut st = self.st.lock().unwrap();
                let capped = cap.map(|c| st.active >= c).unwrap_or(false);
                // a pause or cancel (`stop`) lets the job through at once: the build is winding down, and waiting for memory or for the other jobs would only delay it
                let stopping = crate::stop::requested() != crate::stop::NONE;
                if st.active == 0
                    || stopping
                    || (!capped && (left == 0 || left >= Self::LOW))
                {
                    st.active += 1;
                    break;
                }
                if !noted_wait && !capped {
                    noted_wait = true;
                    st.waits += 1;
                    if matches!(st.waits, 1 | 10 | 100 | 1000) {
                        say = Some(st.waits);
                    }
                }
                if say.is_none() {
                    if self.clock.is_real() {
                        let (_guard, _) = self
                            .cv
                            .wait_timeout(st, Duration::from_millis(250))
                            .unwrap();
                    } else {
                        drop(st);
                        self.clock.sleep(0.25);
                    }
                    continue;
                }
            }
            if let Some(waits) = say {
                self.log.line(&format!(
                    "stage 3 shaders: {} MiB left: a translation waits for the running ones to finish ({waits} so far)",
                    left / MIB
                ));
            }
        }
        struct Done<'a>(&'a ShaderMemoryGate);
        impl Drop for Done<'_> {
            fn drop(&mut self) {
                self.0.st.lock().unwrap().active -= 1;
                self.0.cv.notify_all();
            }
        }
        let _done = Done(self);
        f()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::MemInfo;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::{OnceLock, Weak};

    /// Counts the calls the gate makes into the app's memory source and log, and how many of them came while the gate's own lock was held.
    #[derive(Default)]
    struct Probe {
        gate: OnceLock<Weak<ShaderMemoryGate>>,
        calls: AtomicUsize,
        under_lock: AtomicUsize,
        logged: AtomicBool,
    }
    impl Probe {
        fn check(&self) {
            self.calls.fetch_add(1, Ordering::SeqCst);
            if let Some(g) = self.gate.get().and_then(Weak::upgrade)
                && g.st.try_lock().is_err()
            {
                self.under_lock.fetch_add(1, Ordering::SeqCst);
            }
        }
    }
    struct ProbeMem(Arc<Probe>);
    impl MemSource for ProbeMem {
        fn mem(&self) -> MemInfo {
            self.0.check();
            MemInfo {
                available: 100 * MIB, // below LOW: a second job waits
                ..Default::default()
            }
        }
    }
    struct ProbeLog(Arc<Probe>);
    impl Log for ProbeLog {
        fn line(&self, _s: &str) {
            self.0.check();
            self.0.logged.store(true, Ordering::SeqCst);
        }
    }
    /// a quarter second of the gate is a millisecond here
    struct FastClock;
    impl Clock for FastClock {
        fn now(&self) -> f64 {
            0.0
        }
        fn sleep(&self, _secs: f64) {
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
    }

    /// Review r4 §6.3: the gate asks the memory source for what it left alone decides on (`available`), not for every number (`mem`: two `task_info`, a `getrusage`, a `statvfs`).
    #[test]
    fn the_gate_asks_only_for_the_memory_left() {
        struct OnlyAvailable(AtomicUsize);
        impl MemSource for OnlyAvailable {
            fn mem(&self) -> MemInfo {
                panic!("the gate read every number")
            }
            fn available(&self) -> u64 {
                self.0.fetch_add(1, Ordering::SeqCst);
                100 * MIB
            }
        }
        let mem = Arc::new(OnlyAvailable(AtomicUsize::new(0)));
        let gate = ShaderMemoryGate::new(
            mem.clone(),
            Arc::new(crate::log::NullLog),
            None,
            Arc::new(FastClock),
        );
        assert_eq!(gate.run(|| 7), 7);
        assert!(mem.0.load(Ordering::SeqCst) >= 1);
        // and the default of a source that has only `mem` is its `available`
        let fake = crate::memory::FakeMem::default();
        fake.available.store(123, Ordering::SeqCst);
        assert_eq!(MemSource::available(&fake), 123);
        #[cfg(target_vendor = "apple")]
        {
            let sys = crate::sys::mem::SystemMem::new(".");
            assert_eq!(
                sys.available(),
                sys.mem().available,
                "the same number as mem() gives"
            );
        }
    }

    /// Review r3 §5.4: the memory source (a syscall in the app) and the app's log are called with the gate's lock released, so the other workers are not held behind them.
    #[test]
    fn the_memory_source_and_the_log_are_called_outside_the_gates_lock() {
        let probe = Arc::new(Probe::default());
        let gate = Arc::new(ShaderMemoryGate::new(
            Arc::new(ProbeMem(probe.clone())),
            Arc::new(ProbeLog(probe.clone())),
            None,
            Arc::new(FastClock),
        ));
        let _ = probe.gate.set(Arc::downgrade(&gate));
        let (started_tx, started_rx) = std::sync::mpsc::channel::<()>();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        std::thread::scope(|s| {
            let g = &gate;
            s.spawn(move || {
                g.run(|| {
                    started_tx.send(()).unwrap();
                    let _ = release_rx.recv();
                })
            });
            started_rx.recv().unwrap(); // one job runs (and holds no lock while it does)
            let g = &gate;
            let second = s.spawn(move || g.run(|| ()));
            while !probe.logged.load(Ordering::SeqCst) {
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
            release_tx.send(()).unwrap();
            second.join().unwrap();
        });
        assert!(probe.calls.load(Ordering::SeqCst) >= 3);
        assert_eq!(
            probe.under_lock.load(Ordering::SeqCst),
            0,
            "calls made under the gate's lock"
        );
        assert_eq!(gate.active(), 0);
    }

    /// Adaptive thermal pacing (`IBUILDER_ADAPTIVE_THERMAL`, off by default) is read from the BUILD's environment, and its sleep happens before the job takes its slot: a job that sleeps
    /// for a warm phone must not count as running (it held a place under the cap, and the memory gate's "one always runs").
    #[test]
    fn adaptive_pacing_reads_the_builds_env_and_sleeps_without_a_slot() {
        use crate::env::{Env, MapEnv};
        let dir = crate::testutil::TempDir::new("gate-pacing");
        let file = dir.join("gameapp.thermal");
        std::fs::write(&file, "1 0\n").unwrap(); // fair: a pacing of 0.05 s

        struct SlotClock {
            gate: OnceLock<Weak<ShaderMemoryGate>>,
            /// (seconds, jobs running at the time) of each sleep
            sleeps: Mutex<Vec<(f64, usize)>>,
        }
        impl Clock for SlotClock {
            fn now(&self) -> f64 {
                0.0
            }
            fn sleep(&self, secs: f64) {
                let active = self
                    .gate
                    .get()
                    .and_then(Weak::upgrade)
                    .map_or(usize::MAX, |g| g.active());
                self.sleeps.lock().unwrap().push((secs, active));
            }
        }
        let build = |env: Arc<MapEnv>| {
            let clock = Arc::new(SlotClock {
                gate: OnceLock::new(),
                sleeps: Mutex::new(Vec::new()),
            });
            let thermal = Arc::new(ThermalGate::new(
                &file,
                Arc::new(crate::log::NullLog),
                clock.clone(),
            ));
            thermal.set_env(env as Arc<dyn Env>);
            let gate = Arc::new(ShaderMemoryGate::new(
                Arc::new(crate::memory::FakeMem::new(0)),
                Arc::new(crate::log::NullLog),
                Some(thermal),
                clock.clone(),
            ));
            let _ = clock.gate.set(Arc::downgrade(&gate));
            (gate, clock)
        };

        // off: no pacing at all (and the process's own environment is not asked)
        let (gate, clock) = build(Arc::new(MapEnv::new()));
        assert_eq!(gate.run(|| 1), 1);
        assert!(clock.sleeps.lock().unwrap().is_empty());

        // on in the build's env: no per-call sleep is injected (throttling uses adaptive_parallel_cap)
        let env = Arc::new(MapEnv::new());
        env.set("IBUILDER_ADAPTIVE_THERMAL", "1");
        let (gate, clock) = build(env);
        assert_eq!(gate.run(|| 2), 2);
        let sleeps = clock.sleeps.lock().unwrap().clone();
        assert!(sleeps.is_empty(), "no per-call sleep: {sleeps:?}");
        assert_eq!(gate.active(), 0);
    }

    #[test]
    fn rapid_notify_all_wakeups_do_not_open_gate_early() {
        use std::sync::atomic::AtomicBool;

        let gate = Arc::new(ShaderMemoryGate::new(
            Arc::new(crate::memory::FakeMem::new(1)),
            Arc::new(crate::log::NullLog),
            None,
            crate::thermal::RealClock::new(),
        ));
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let second_entered = Arc::new(AtomicBool::new(false));

        std::thread::scope(|s| {
            let g1 = &gate;
            s.spawn(move || {
                g1.run(|| {
                    started_tx.send(()).unwrap();
                    let _ = release_rx.recv();
                });
            });
            started_rx.recv().unwrap();

            let g2 = &gate;
            let entered = &second_entered;
            let h2 = s.spawn(move || {
                g2.run(|| {
                    entered.store(true, Ordering::SeqCst);
                });
            });

            // Wait until second thread is waiting, then send 50 rapid notify_all() wakeups.
            while gate.waits() == 0 {
                std::thread::sleep(Duration::from_millis(1));
            }
            for _ in 0..50 {
                gate.cv.notify_all();
                std::thread::sleep(Duration::from_millis(1));
            }
            assert!(
                !second_entered.load(Ordering::SeqCst),
                "rapid notify_all() wakeups must not advance elapsed time and open the gate early"
            );
            assert_eq!(gate.active(), 1);

            release_tx.send(()).unwrap();
            h2.join().unwrap();
        });
        assert!(second_entered.load(Ordering::SeqCst));
        assert_eq!(gate.active(), 0);
    }
}

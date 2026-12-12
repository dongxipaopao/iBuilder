//! A signal-driven exit leaves a cause in the log. iOS reclaims a process in ways that all look like "the app closed by itself". A handler for the fatal signals the host does NOT own (it installs
//! its own SIGTERM handler for the graceful shutdown, docs/PIPELINE-IOS.md 6.4) writes one final line through `write(2)`, which is async-signal-safe, and then re-raises so the system still sees
//! the crash as a crash. So the next "it closed by itself" arrives with a signal name instead of a guess; `state::classify_previous_run` reads this line (`received SIG`).
//!
//! The line also carries WHERE it died, because a bare "SIGSEGV" after the chain's `documents=` line
//! (the tvOS player, 0.3.17) does not say whether the fault was a weak-imported iOS-only symbol
//! (fault address 0, PC in the main executable), the framework's initializer (PC in
//! DmGameProbe), or the guest. `SA_SIGINFO` gives the fault address and code; the arm64
//! ucontext gives PC/LR; the step buffer (`note_step`, written by every boot breadcrumb) names
//! the last step the chain reached even if its log line never landed; and the image registry
//! (`note_image`: the main executable at install, DmGameProbe after its dlopen) turns the PC
//! into `image+offset`, which is what a symbolication of the shipped binary needs. Everything
//! the handler touches is a static buffer or an atomic: no allocation, no locks, no `dladdr`
//! (dyld's lock may be the very thing held when the fault came from an initializer).

use std::sync::atomic::{AtomicI32, AtomicU64, AtomicUsize, Ordering};

static LOG_FD: AtomicI32 = AtomicI32::new(-1);

/// The last boot step reached (`note_step`): fixed buffer + length, written outside the handler,
/// read inside it. A torn read at worst garbles the tail of the name.
static STEP: [AtomicU64; 12] = [const { AtomicU64::new(0) }; 12];
static STEP_LEN: AtomicUsize = AtomicUsize::new(0);

/// Record the step the chain is about to take. Cheap (a few atomic stores); called beside every
/// `[gameapp] step:` chain-log line so the signal line can name it even when the log is lost.
pub fn note_step(step: &str) {
    let bytes = step.as_bytes();
    let n = bytes.len().min(STEP.len() * 8);
    for (i, slot) in STEP.iter().enumerate() {
        let mut word = 0u64;
        for j in 0..8 {
            if i * 8 + j < n {
                word |= (bytes[i * 8 + j] as u64) << (8 * j);
            }
        }
        slot.store(word, Ordering::Relaxed);
    }
    STEP_LEN.store(n, Ordering::Relaxed);
}

/// One loaded image the PC can be attributed to: its load base and a short name.
struct Image {
    base: AtomicUsize,
    name: [AtomicU64; 4],
    name_len: AtomicUsize,
}

static IMAGES: [Image; 2] = [
    Image {
        base: AtomicUsize::new(0),
        name: [const { AtomicU64::new(0) }; 4],
        name_len: AtomicUsize::new(0),
    },
    Image {
        base: AtomicUsize::new(0),
        name: [const { AtomicU64::new(0) }; 4],
        name_len: AtomicUsize::new(0),
    },
];

/// Register a loaded image (slot 0: the main executable, slot 1: the game framework) so the
/// signal line can print `name+0xoffset` for a PC inside it.
pub fn note_image(slot: usize, base: usize, name: &str) {
    let Some(img) = IMAGES.get(slot) else { return };
    let bytes = name.as_bytes();
    let n = bytes.len().min(img.name.len() * 8);
    for (i, cell) in img.name.iter().enumerate() {
        let mut word = 0u64;
        for j in 0..8 {
            if i * 8 + j < n {
                word |= (bytes[i * 8 + j] as u64) << (8 * j);
            }
        }
        cell.store(word, Ordering::Relaxed);
    }
    img.name_len.store(n, Ordering::Relaxed);
    img.base.store(base, Ordering::Relaxed);
}

const SIGS: [libc::c_int; 6] = [
    libc::SIGABRT,
    libc::SIGBUS,
    libc::SIGFPE,
    libc::SIGILL,
    libc::SIGSEGV,
    libc::SIGTRAP,
];

pub fn signal_name(sig: libc::c_int) -> &'static str {
    match sig {
        libc::SIGABRT => "SIGABRT",
        libc::SIGBUS => "SIGBUS",
        libc::SIGFPE => "SIGFPE",
        libc::SIGILL => "SIGILL",
        libc::SIGSEGV => "SIGSEGV",
        libc::SIGTRAP => "SIGTRAP",
        _ => "SIG?",
    }
}

/// Async-signal-safe append of `bytes` into `buf` at `n`; returns the new length.
fn put(buf: &mut [u8; 512], mut n: usize, bytes: &[u8]) -> usize {
    for &b in bytes {
        if n >= buf.len() {
            break;
        }
        buf[n] = b;
        n += 1;
    }
    n
}

/// Async-signal-safe `0x` + hex of `v` into `buf` at `n`.
fn put_hex(buf: &mut [u8; 512], mut n: usize, v: u64) -> usize {
    n = put(buf, n, b"0x");
    if v == 0 {
        return put(buf, n, b"0");
    }
    let mut digits = [0u8; 16];
    let mut d = 0;
    let mut v = v;
    while v > 0 {
        digits[d] = b"0123456789abcdef"[(v & 0xf) as usize];
        d += 1;
        v >>= 4;
    }
    while d > 0 {
        d -= 1;
        n = put(buf, n, &digits[d..d + 1]);
    }
    n
}

/// Async-signal-safe decimal of `v` (small: a signal code) into `buf` at `n`.
fn put_dec(buf: &mut [u8; 512], mut n: usize, v: i64) -> usize {
    if v < 0 {
        n = put(buf, n, b"-");
    }
    let mut v = v.unsigned_abs();
    let mut digits = [0u8; 20];
    let mut d = 0;
    loop {
        digits[d] = b'0' + (v % 10) as u8;
        d += 1;
        v /= 10;
        if v == 0 {
            break;
        }
    }
    while d > 0 {
        d -= 1;
        n = put(buf, n, &digits[d..d + 1]);
    }
    n
}

/// `name+0xoffset` for `pc` against the registered images (the nearest base at or below it),
/// or nothing when no image covers it.
fn put_image(buf: &mut [u8; 512], mut n: usize, pc: u64) -> usize {
    let mut best: Option<&Image> = None;
    let mut best_base = 0usize;
    for img in &IMAGES {
        let base = img.base.load(Ordering::Relaxed);
        if base != 0 && (base as u64) <= pc && base >= best_base {
            best = Some(img);
            best_base = base;
        }
    }
    let Some(img) = best else { return n };
    n = put(buf, n, b" in ");
    let name_len = img.name_len.load(Ordering::Relaxed).min(img.name.len() * 8);
    for i in 0..name_len {
        let word = img.name[i / 8].load(Ordering::Relaxed);
        n = put(buf, n, &[((word >> (8 * (i % 8))) & 0xff) as u8]);
    }
    n = put(buf, n, b"+");
    put_hex(buf, n, pc - best_base as u64)
}

/// The arm64 thread state out of a Darwin ucontext: `(pc, lr, far)`, zeros where the layout is
/// not the one this was written against. Offsets, not types: `__darwin_ucontext64` is
/// `{int uc_onstack; sigset_t uc_sigmask; sigaltstack uc_stack; mcontext_t uc_mcontext}` with
/// the mcontext pointer at +32; `__darwin_mcontext64` is `{arm_exception_state64 __es; // __far
/// at +0, 16 bytes; arm_thread_state64 __ss}` with `__x[29]` then `__fp/__lr/__sp/__pc` at
/// +248/+256/+264/+272 from the mcontext base.
#[cfg(all(target_vendor = "apple", target_arch = "aarch64"))]
fn ucontext_regs(ctx: *mut libc::c_void) -> (u64, u64, u64) {
    if ctx.is_null() {
        return (0, 0, 0);
    }
    // SAFETY: the kernel's ucontext for this signal; the offsets are the Darwin arm64 layout
    // above, and every read is a plain u64 load inside it.
    unsafe {
        let mctx = *((ctx as *const u8).add(32) as *const usize);
        if mctx == 0 {
            return (0, 0, 0);
        }
        let at = |off: usize| *((mctx as *const u8).add(off) as *const u64);
        (at(272), at(256), at(0))
    }
}

#[cfg(not(all(target_vendor = "apple", target_arch = "aarch64")))]
fn ucontext_regs(_ctx: *mut libc::c_void) -> (u64, u64, u64) {
    (0, 0, 0)
}

extern "C" fn fatal_signal(sig: libc::c_int, info: *mut libc::siginfo_t, ctx: *mut libc::c_void) {
    let fd = LOG_FD.load(Ordering::Relaxed);
    // SAFETY: only async-signal-safe work on statics and a stack buffer: atomic loads, plain
    // loads out of the kernel's siginfo/ucontext, then write(2), signal(2), raise(2).
    unsafe {
        if fd >= 0 {
            let (mut fault, mut code) = (0u64, 0i64);
            if !info.is_null() {
                fault = (*info).si_addr as u64;
                code = (*info).si_code as i64;
            }
            let (pc, lr, far) = ucontext_regs(ctx);
            if fault == 0 {
                fault = far;
            }
            let mut buf = [0u8; 512];
            let mut n = 0usize;
            n = put(&mut buf, n, b"\n[gameapp] received ");
            n = put(&mut buf, n, signal_name(sig).as_bytes());
            n = put(
                &mut buf,
                n,
                b": the process is terminating here (this line is the cause the log carries)",
            );
            n = put(&mut buf, n, b" fault=");
            n = put_hex(&mut buf, n, fault);
            n = put(&mut buf, n, b" code=");
            n = put_dec(&mut buf, n, code);
            n = put(&mut buf, n, b" pc=");
            n = put_hex(&mut buf, n, pc);
            n = put_image(&mut buf, n, pc);
            n = put(&mut buf, n, b" lr=");
            n = put_hex(&mut buf, n, lr);
            n = put_image(&mut buf, n, lr);
            let step_len = STEP_LEN.load(Ordering::Relaxed).min(STEP.len() * 8);
            if step_len > 0 {
                n = put(&mut buf, n, b" step=");
                for i in 0..step_len {
                    let word = STEP[i / 8].load(Ordering::Relaxed);
                    n = put(&mut buf, n, &[((word >> (8 * (i % 8))) & 0xff) as u8]);
                }
            }
            n = put(&mut buf, n, b"\n");
            let _ = libc::write(fd, buf.as_ptr() as *const libc::c_void, n);
            let _ = libc::fsync(fd);
        }
        libc::signal(sig, libc::SIG_DFL);
        libc::raise(sig);
    }
}

/// The main executable's load base, for the signal line's `image+offset` (slot 0). Read once
/// per install from dyld's image list; the name is the executable's file name.
fn note_main_image() {
    #[cfg(target_vendor = "apple")]
    {
        unsafe extern "C" {
            fn _dyld_get_image_header(index: u32) -> *const libc::c_void;
            fn _dyld_get_image_name(index: u32) -> *const libc::c_char;
        }
        // SAFETY: dyld's own image list; index 0 is the main executable, its name a C string
        // that outlives the process.
        unsafe {
            let header = _dyld_get_image_header(0);
            if header.is_null() {
                return;
            }
            let mut name = "main";
            let raw = _dyld_get_image_name(0);
            if !raw.is_null() {
                if let Ok(full) = std::ffi::CStr::from_ptr(raw).to_str() {
                    name = full.rsplit('/').next().unwrap_or(full);
                }
            }
            // Leak-free enough: the name bytes are copied into the static registry.
            let owned = name.to_string();
            note_image(0, header as usize, &owned);
        }
    }
}

/// Install the handler. `log_fd` is the chain log's descriptor; the handler keeps its OWN duplicate for the life of the process (the shim wrote through the caller's stream, which it closed at
/// the end of a run: a late signal would then have written into whatever reused that descriptor).
pub fn install_signal_logger(log_fd: i32) {
    // SAFETY: dup of a descriptor the caller owns; the duplicate is ours, the previous one (if any) is closed once.
    let own = unsafe { libc::dup(log_fd) };
    let old = LOG_FD.swap(own, Ordering::Relaxed);
    if old >= 0 {
        // SAFETY: the previous duplicate this function made.
        unsafe { libc::close(old) };
    }
    note_main_image();
    let ours = fatal_signal as *const () as libc::sighandler_t;
    for s in SIGS {
        // Only a signal nobody handles yet (or one we already hold): the engine's `crash_install` owns
        // SIGBUS/SIGSEGV once a game has booted in this process, and its handler IS the NVN write
        // tracker (a tracked page's first CPU write faults into it). Taking it back here would kill the
        // process on the first tracked write -- e.g. a DirectArchive guest read (docs/DIRECT-ARCHIVE.md).
        // SAFETY: sigaction with a null new action only reads the current disposition.
        let current = unsafe {
            let mut old: libc::sigaction = std::mem::zeroed();
            if libc::sigaction(s, std::ptr::null(), &mut old) != 0 {
                continue;
            }
            old.sa_sigaction
        };
        if current != libc::SIG_DFL && current != ours {
            continue;
        }
        // SAFETY: registers the SA_SIGINFO handler; `sa_sigaction` is the three-argument form
        // the kernel calls with siginfo + ucontext when SA_SIGINFO is set.
        unsafe {
            let mut act: libc::sigaction = std::mem::zeroed();
            act.sa_sigaction = ours;
            act.sa_flags = libc::SA_SIGINFO;
            libc::sigemptyset(&mut act.sa_mask);
            libc::sigaction(s, &act, std::ptr::null_mut());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names() {
        assert_eq!(signal_name(libc::SIGSEGV), "SIGSEGV");
        assert_eq!(signal_name(libc::SIGABRT), "SIGABRT");
        assert_eq!(signal_name(libc::SIGUSR1), "SIG?");
    }

    extern "C" fn foreign(_: libc::c_int) {}

    fn handler_of(s: libc::c_int) -> libc::sighandler_t {
        // SAFETY: reads the disposition only.
        unsafe {
            let mut old: libc::sigaction = std::mem::zeroed();
            assert_eq!(libc::sigaction(s, std::ptr::null(), &mut old), 0);
            old.sa_sigaction
        }
    }

    /// The engine's crash handler (the NVN write tracker) must survive a chain run in the same process.
    #[test]
    fn a_handler_already_installed_is_never_replaced() {
        let foreign_h = foreign as extern "C" fn(libc::c_int) as libc::sighandler_t;
        note_main_image();
    let ours = fatal_signal as *const () as libc::sighandler_t;
        // SAFETY: test-only dispositions, restored below.
        let (prev_bus, prev_segv) = unsafe {
            (
                libc::signal(libc::SIGBUS, foreign_h),
                libc::signal(libc::SIGSEGV, libc::SIG_DFL),
            )
        };
        install_signal_logger(2);
        assert_eq!(
            handler_of(libc::SIGBUS),
            foreign_h,
            "an owner's SIGBUS handler was replaced"
        );
        assert_eq!(
            handler_of(libc::SIGSEGV),
            ours,
            "a default SIGSEGV is taken"
        );
        install_signal_logger(2); // a second run keeps its own handler
        assert_eq!(handler_of(libc::SIGSEGV), ours);
        // SAFETY: restores what the test changed.
        unsafe {
            libc::signal(libc::SIGBUS, prev_bus);
            libc::signal(libc::SIGSEGV, prev_segv);
        }
    }
}

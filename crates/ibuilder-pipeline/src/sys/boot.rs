//! Stage 5: dlopen the signed framework in THIS process and call the host's `dm_host_probe_boot` (`boot_framework`, `term_after`, `py_boot`, `gameapp_quit_game`, the host-side
//! half of the live shaders and the touch pad lookups of `gameapp_shim.c`; `oneproc/chain_shim.c`'s shape). The guest runs inside this process: iOS reaps a UI-less app the moment the
//! host returns, and the guest's own SIGTERM ends the process, so `boot` may never come back -- which is fine: the evidence is already in the logs on disk.
//!
//! The host's C entry points this file uses (all looked up with `dlsym`, so an older host without one still boots, with the feature missing and a log line saying so):
//! `dm_host_probe_boot(patched, modules, profile) -> int`, `dm_front_set_layer(layer)` (the game view's CAMetalLayer: without it the engine reads "no window" and draws nothing),
//! `nvn_live_set(handler)` / `nvn_live_ready()` (live shaders, paches/0008), `dm_front_pad_create` / `dm_front_pad_layout` (the touch gamepad, looked up by the app's view),
//! `dm_lan_apply_saved_peers()` / `dm_lan_discovery_start()` (local multiplayer, engine-patches-next/0566: what the engine's own front end calls and the host's stand-in does not).

use crate::adapters::{BootHost, BootRequest, BootResult};
use crate::ctx::View;
use crate::env::{Env, RealEnv};
use crate::live::LiveQueue;
use crate::log::Log;
use crate::sys::{self, fwload, redirect, vm};
use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicPtr, Ordering};
use std::sync::{Arc, Condvar, Mutex};

/// The game view's CAMetalLayer, from the managed side: handed to the host right after the framework is dlopen'd. The caller retains it (this crate has no CoreFoundation).
static GAME_LAYER: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
/// The app's file-system seam (`hyper_fs_ops_t`, contracts/hyper_abi.h seam 1), from the C ABI crate (`ibuilder_hyper_fs_ops`, registered at `ibuilder_create`): handed to the host's
/// `dm_romfs_set_fs_ops` right after the dlopen, so a DMROMFS2 image whose sidecar is DMSRC002 (an NCA RomFS mounted in place) can be read. Static for the whole process; null = none.
static FS_OPS: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
/// The dlopen handle of the host, once the framework has landed (the managed side may then ask it for the touch gamepad).
static HOST: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
/// A boot's number: its time limit is armed for it alone (a timer whose boot is no longer the current one stands down).
static BOOT_GEN: AtomicI32 = AtomicI32::new(0);
/// The low-ceiling case: the guest block is taken right after the dlopen, not at launch.
static RESERVE_LATER: AtomicBool = AtomicBool::new(false);
/// `early_init` took the reserve decision at launch (a build or a boot-only request was there). When it did not (the first boot right after a build made in this session), the boot
/// takes it after the dlopen, with the ceiling measured at launch ([`LAUNCH_CEILING`]): measured after a build and a 137 MB dlopen, the memory left would read lower and reserve a block a
/// high-ceiling device does not need.
static EARLY_INIT_DECIDED: AtomicBool = AtomicBool::new(false);
/// `sys::mem::available_bytes()` at launch, before anything of the app ran (0: not measured).
static LAUNCH_CEILING: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
/// The queue the host's `live_handler` callback talks to.
static LIVE: Mutex<Option<Arc<LiveQueue>>> = Mutex::new(None);
/// The boot under way, as the player's in-process quit sees it: the host's entry point runs on a thread of its own ([`run_probe_boot`]) and the chain's thread waits here for it to come
/// back OR for the quit to have torn the host down (the guest's main thread is then gone: the engine's teardown ends every guest thread with `pthread_exit`).
static BOOT_STATE: Mutex<BootState> = Mutex::new(BootState {
    active: false,
    returned: None,
    tearing: false,
    quit: false,
});
static BOOT_CV: Condvar = Condvar::new();
/// The host of this process was torn down by an in-process quit: its writable data still holds the last game's state, so it is never booted again in this process (a new launch of the app
/// boots it fresh). The app checks it first ([`host_torn_down`]) and tells the player; the boot refuses as well.
static TORN_DOWN: AtomicBool = AtomicBool::new(false);
/// The host's boot ended in this process without the player's quit, after the dlopen: its entry point returned, or was never called ([`host_spent_after_boot`]). Its image and
/// writable data stay (dyld never unloads a framework), so, as after a quit, it is not booted again in this process ([`host_spent`]). Apart from [`TORN_DOWN`]: the app reads
/// that one as « the player quit » (`ibuilder_host_torn_down`), which this is not.
static ENDED: AtomicBool = AtomicBool::new(false);
/// The last boot was refused because only a new process can boot: another build of the framework is already loaded in this process (sys::fwload), or this process's host is
/// spent ([`host_spent`]). The app tells the player to close and reopen it.
static RELOAD_REFUSED: AtomicBool = AtomicBool::new(false);

/// The last boot was refused by sys::fwload (another build of the framework is loaded in this process) or because the host is spent ([`host_spent`]): only closing and reopening
/// the app lets it boot.
pub fn boot_refused_reload() -> bool {
    RELOAD_REFUSED.load(Ordering::SeqCst)
}

struct BootState {
    /// the host's entry point is running (on its own thread) and the chain's thread waits for it
    active: bool,
    /// what it returned, when it did
    returned: Option<c_int>,
    /// the player's quit started tearing the host down ([`TORN_DOWN`] set for this boot): a return that comes now does not end the wait, the teardown's end ([`Self::quit`]) does
    tearing: bool,
    /// the player's quit tore the host down: the wait ends without a return
    quit: bool,
}

/// How long the boot's wait keeps waiting for the player's quit to finish its teardown once the guest's entry point returned during it (the teardown itself takes a few seconds:
/// the GPU drained, the guest's threads ended). Past it the boot ends anyway, as a quit, rather than hang the chain's thread on a teardown that never ends.
const TEARDOWN_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

pub fn set_game_layer(layer: *mut c_void) {
    GAME_LAYER.store(layer, Ordering::SeqCst);
}

pub fn game_layer() -> *mut c_void {
    GAME_LAYER.load(Ordering::SeqCst)
}

/// Register the `hyper_fs_ops_t` table the host gets before the boot (it must live for the whole process: the C ABI's is a `static`).
pub fn set_fs_ops(ops: *const c_void) {
    FS_OPS.store(ops as *mut c_void, Ordering::SeqCst);
}

pub fn fs_ops() -> *const c_void {
    FS_OPS.load(Ordering::SeqCst)
}

/// `dm_romfs_set_fs_ops(ops)` on the loaded host, through `lookup` (`host_symbol` in the boot; a test passes its own). A host without the symbol (a prebuilt older than engine-patches/0550)
/// is logged and the boot goes on: a game whose RomFS.img is a DMSRC002 descriptor then meets the host's own refusal (ENOSYS, `[RED] ... needs the app's file-system seam`), which is what
/// the player must see -- not a crash here. Returns whether the host took the table.
///
/// # Safety
/// `ops` must be either null or a valid pointer to a `'static` `hyper_fs_ops_t` table as expected by `dm_romfs_set_fs_ops`.
pub unsafe fn register_fs_ops(
    lookup: &dyn Fn(&str) -> *mut c_void,
    ops: *const c_void,
    log: &dyn Log,
) -> bool {
    let set = lookup("dm_romfs_set_fs_ops");
    if set.is_null() {
        log.line("[gameapp] DirectArchive: this host has no dm_romfs_set_fs_ops (a host-prebuilt.dylib older than engine-patches/0550): no fs seam registered; a game whose RomFS.img is a DMSRC002 descriptor will be refused by the host (ENOSYS), a full RomFS.img reads as before");
        return false;
    }
    if ops.is_null() {
        log.line("[gameapp] DirectArchive: no hyper_fs_ops_t table in this process (the library was not created through ibuilder_create): no fs seam registered");
        return false;
    }
    // SAFETY: the host's `int dm_romfs_set_fs_ops(const hyper_fs_ops_t *ops)`; `ops` is the C ABI crate's static table, alive for the whole process.
    let r = unsafe { std::mem::transmute::<*mut c_void, SetFsOps>(set)(ops) };
    if r == 0 {
        log.line(&format!("[gameapp] DirectArchive: fs seam {ops:p} registered with the host (dm_romfs_set_fs_ops): an NCA RomFS descriptor (DMSRC002) is read through the app"));
        true
    } else {
        log.line(&format!("[gameapp] DirectArchive: dm_romfs_set_fs_ops refused the table ({r}): a DMSRC002 descriptor will be refused by the host"));
        false
    }
}

/// Local multiplayer (`DM_NETWORK=lan`, the game sheet's `lan_play` row): the typed peer addresses, then the Wi-Fi discovery (Bonjour, and the system's local
/// network prompt), before the boot -- what the engine's own front end does in its `front_run` (front_ios.m / front_mac.m), which the loadable host replaces with a
/// stand-in that only runs the guest. The engine registers its LAN hooks itself (`host_preload`) and would start the discovery on the game's first socket; starting it
/// here asks for local network access before the game is running, as the engine's front end does. Any other `DM_NETWORK`: nothing. A host without the functions
/// (the shipped series, before 0566) is logged and the game plays alone. Returns whether the discovery was started.
///
/// # Safety
/// `lookup` must return null or the host's `void (void)` function of that name.
pub unsafe fn start_lan_play(
    lookup: &dyn Fn(&str) -> *mut c_void,
    network: Option<&str>,
    log: &dyn Log,
) -> bool {
    if network != Some("lan") {
        return false;
    }
    let (peers, start) = (
        lookup("dm_lan_apply_saved_peers"),
        lookup("dm_lan_discovery_start"),
    );
    if start.is_null() {
        log.line("[gameapp] multijoueur local demandé (DM_NETWORK=lan) mais cet hôte n'a pas dm_lan_discovery_start (antérieur à engine-patches-next/0566) : pas de découverte des autres joueurs");
        return false;
    }
    // SAFETY: the host's `void dm_lan_apply_saved_peers(void)` and `void dm_lan_discovery_start(void)` (dm/host/dm_lan_peers.h).
    unsafe {
        if !peers.is_null() {
            std::mem::transmute::<*mut c_void, extern "C" fn()>(peers)();
        }
        std::mem::transmute::<*mut c_void, extern "C" fn()>(start)();
    }
    log.line("[gameapp] multijoueur local : découverte des joueurs sur le Wi-Fi lancée (DM_NETWORK=lan, Bonjour _http._tcp)");
    true
}

/// The host's dlopen handle (null before the framework is loaded).
pub fn host_handle() -> *mut c_void {
    HOST.load(Ordering::Acquire)
}

/// A game is running in this process: the host is loaded and is not spent (torn down by an in-process quit, or its boot over: [`host_spent`]). The handle alone stays set after the quit (dyld never unloads the
/// framework), so the shader preparation and the OTA engine store, which asked only for the handle, stayed « une partie est en cours » until the app was closed (2026-12-07).
pub fn game_in_process() -> bool {
    !host_handle().is_null() && !host_spent()
}

/// `dlsym` on the loaded host; null when the host is not loaded, lacks the symbol, or was torn down by an in-process quit (its code stays mapped, but its state is gone: the app's
/// timers and bridges that look a symbol up, `ibuilder_host_symbol`, must find nothing to call then).
pub fn host_symbol(name: &str) -> *mut c_void {
    if host_torn_down() {
        return std::ptr::null_mut();
    }
    raw_host_symbol(name)
}

/// `dlsym` on the loaded host whatever its state: for the in-process quit itself, which resolves what it calls before it marks the host torn down.
fn raw_host_symbol(name: &str) -> *mut c_void {
    let h = host_handle();
    let Ok(c) = CString::new(name) else {
        return std::ptr::null_mut();
    };
    if h.is_null() {
        return std::ptr::null_mut();
    }
    // SAFETY: `h` is a live handle from dlopen (never closed); `c` is NUL-terminated.
    unsafe { libc::dlsym(h, c.as_ptr()) }
}

/// The host's callback for a shader its library lacks (`nvn_live_set(handler)`): `int handler(key, ctl, nctl, code, ncode, stage, cap)`. Returns -1 refused, 0 not yet (ask again), 1 translated by
/// this ask, 2 by an earlier one; `stage` receives the stage name for 1 and 2.
///
/// # Safety
/// The host's contract: `key` is NULL or NUL-terminated, `ctl` / `code` are NULL or valid for `nctl` / `ncode` bytes, `stage` is NULL or writable for `cap` bytes, all for the duration of the call.
/// (This function is `unsafe` because it dereferences those pointers; it is the one the host is handed, so it never unwinds into the C caller: a panic is caught and answered -1.)
pub unsafe extern "C" fn live_handler(
    key: *const c_char,
    ctl: *const c_void,
    nctl: u32,
    code: *const c_void,
    ncode: u32,
    stage: *mut c_char,
    cap: c_int,
) -> c_int {
    // SAFETY: the contract above is this function's.
    let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| unsafe {
        live_handler_unguarded(key, ctl, nctl, code, ncode, stage, cap)
    }));
    r.unwrap_or(-1)
}

/// `live_handler` without the `catch_unwind`: for a caller that has its own guard AND wants the panic's message (the C ABI's `ibuilder_live_handler` runs it under `guard`, which records the
/// message for `ibuilder_last_error()`; the guarded form above swallows the panic and leaves no trace).
///
/// # Safety
/// As [`live_handler`].
pub unsafe fn live_handler_unguarded(
    key: *const c_char,
    ctl: *const c_void,
    nctl: u32,
    code: *const c_void,
    ncode: u32,
    stage: *mut c_char,
    cap: c_int,
) -> c_int {
    if key.is_null() {
        return -1;
    }
    let Some(q) = LIVE.lock().ok().and_then(|g| g.clone()) else {
        return -1;
    };
    // SAFETY: the host passes a NUL-terminated key and buffers of the stated lengths that stay valid for the call.
    let (key, ctl, code) = unsafe {
        (
            CStr::from_ptr(key).to_string_lossy().into_owned(),
            if ctl.is_null() {
                &[][..]
            } else {
                std::slice::from_raw_parts(ctl as *const u8, nctl as usize)
            },
            if code.is_null() {
                &[][..]
            } else {
                std::slice::from_raw_parts(code as *const u8, ncode as usize)
            },
        )
    };
    let (r, st) = q.handler(&key, ctl, code);
    if r > 0
        && !stage.is_null()
        && cap > 0
        && let Some(st) = st
    {
        let b = st.as_bytes();
        let n = b.len().min(cap as usize - 1);
        // SAFETY: `stage` has room for `cap` bytes; n + the terminator fit.
        unsafe {
            std::ptr::copy_nonoverlapping(b.as_ptr(), stage as *mut u8, n);
            *stage.add(n) = 0;
        }
    }
    r
}

/// Install (or clear) the queue the host's `live_handler` talks to: the boot does it, and a test of the C entry point does.
pub fn set_live(q: Option<Arc<LiveQueue>>) {
    *LIVE.lock().unwrap() = q;
}

/// Update the running `LiveQueue`'s shader mode atomically without mutating the process environment (`setenv`).
/// `Some(0)` = off, `Some(1)` = skip, `Some(2)` = pause, `None` = follow `DM_LIVE_SHADERS` from env.
pub fn set_live_mode(mode: Option<u8>) {
    if let Ok(g) = LIVE.lock()
        && let Some(q) = g.as_ref()
    {
        q.set_mode_override(mode);
    }
}

/// `consume_boot_request`: reaching the time limit IS the designed end of a boot, and the player's Quit is another: the request is honoured, so it goes.
fn consume_boot_request(docs: &Path, chain_log: &dyn Log, why: &str) {
    if std::fs::remove_file(docs.join(crate::layout::BOOT_ONLY)).is_ok() {
        chain_log.line(&format!(
            "[gameapp] Documents/gameapp.boot-only consumed: {why}, the designed end"
        ));
    }
}

/// The in-process quit (`ibuilder_quit_game_in_process`): the player leaves the game and stays in the app. The host's own teardown for a shell (`dm_host_teardown_for_shell`, the engine's
/// NX2Apple 0041: audio, graphics, the guest's threads and its address space, in that order) runs on THIS thread, then the boot's wait ends as if the host had returned, so the chain comes back
/// to the app normally. Returns false, having done nothing, when there is no boot under way, when a quit is already done, or when the host has no teardown (an older host): the caller then takes
/// [`quit_game`]'s way (SIGTERM, the app closes). Call it off the main thread: the teardown waits for the GPU and for the guest's threads.
pub fn quit_game_in_process(docs: &Path, chain_log: &dyn Log) -> bool {
    // What the quit calls is resolved first: once the host is marked torn down, `host_symbol` answers null.
    let teardown = raw_host_symbol("dm_host_teardown_for_shell");
    let lan_stop = raw_host_symbol("dm_lan_discovery_stop");
    {
        // The check and the mark under one lock: a second Quit (a double tap, the gear menu and the alert) finds the host already torn down and does nothing.
        let mut st = BOOT_STATE.lock().unwrap_or_else(|e| e.into_inner());
        if !st.active || st.quit || st.returned.is_some() || host_torn_down() {
            chain_log.line("[gameapp] in-process quit: no game is running in this process, nothing to tear down");
            return false;
        }
        if teardown.is_null() {
            chain_log.line("[gameapp] in-process quit: this host has no dm_host_teardown_for_shell (an older host): the app closes instead");
            return false;
        }
        TORN_DOWN.store(true, Ordering::SeqCst);
        // the boot's wait now ends with the teardown (`quit` below), even if the guest's entry point returns meanwhile
        st.tearing = true;
    }
    chain_log.line("[gameapp] the player ended the game: tearing the host down in this process (dm_host_teardown_for_shell), the app stays open (the CAUSE of this end, not a crash)");
    consume_boot_request(docs, chain_log, "the player ended the game");
    // The live-shader queue: a guest thread waiting in `live_handler` for a translation is let go, and the host finds no queue to ask any more (the boot's own `live.stop()` comes only
    // after the boot's wait ends, after the teardown).
    if let Some(q) = LIVE.lock().ok().and_then(|mut g| g.take()) {
        q.stop();
    }
    // Local multiplayer's Bonjour browser and advertiser (lan_discovery.m): `dm_net_teardown` does not stop them, and they would keep the game's title on the network.
    if !lan_stop.is_null() {
        // SAFETY: the host's `void dm_lan_discovery_stop(void)` (exported, idempotent: it stops what is running and returns).
        unsafe { std::mem::transmute::<*mut c_void, extern "C" fn()>(lan_stop)() };
    }
    let t0 = std::time::Instant::now();
    // SAFETY: the host's `void dm_host_teardown_for_shell(void)`, called from a thread that is not a guest thread (the engine parks and ends the guest's own).
    unsafe { std::mem::transmute::<*mut c_void, extern "C" fn()>(teardown)() };
    chain_log.line(&format!(
        "[gameapp] in-process quit: host torn down in {:.2} s (guest threads ended, GPU work drained, guest address space released)",
        t0.elapsed().as_secs_f64()
    ));
    // The game's DM_* go: a build or a shader preparation that runs next in this process would take the last game's (its shader map, its pipeline policy) as already set.
    let restored = crate::env::restore_boot_env();
    chain_log.line(&format!("[gameapp] in-process quit: {restored} environment variable(s) the boot set are back to what they were"));
    let mut st = BOOT_STATE.lock().unwrap_or_else(|e| e.into_inner());
    st.quit = true;
    BOOT_CV.notify_all();
    true
}

/// A game ran in this process and its host was torn down by an in-process quit: no boot is possible until the app is opened again.
pub fn host_torn_down() -> bool {
    TORN_DOWN.load(Ordering::SeqCst)
}

/// The host of this process is spent: torn down by an in-process quit, or its boot ended after the dlopen (the entry point returned, or was never called). No boot is possible
/// until the app is opened again, and no game is running.
pub fn host_spent() -> bool {
    host_torn_down() || ENDED.load(Ordering::SeqCst)
}

/// The loaded host's boot ended in this process without the player's quit: its entry point returned, or the boot stopped after the dlopen. dyld keeps the image and its writable
/// data (the last game's state, guest threads the return may have left behind), so the host is spent as after [`quit_game_in_process`]: no second boot in this process (the boot
/// refuses and the app says to close and reopen it), `game_in_process()` false (the shader preparation and the OTA engine store no longer wait for a game that is over), the
/// live-shader queue let go, local multiplayer's discovery stopped (it would keep announcing the game on the network) and the boot's DM_* put back. Nothing when the player's quit
/// already did it.
fn host_spent_after_boot(log: &dyn Log, why: &str) {
    let lan_stop = raw_host_symbol("dm_lan_discovery_stop");
    if host_torn_down() || ENDED.swap(true, Ordering::SeqCst) {
        return; // the in-process quit tore it down and did the rest
    }
    if let Some(q) = LIVE.lock().ok().and_then(|mut g| g.take()) {
        q.stop();
    }
    if !lan_stop.is_null() {
        // SAFETY: the host's `void dm_lan_discovery_stop(void)` (exported, idempotent: it stops what is running and returns).
        unsafe { std::mem::transmute::<*mut c_void, extern "C" fn()>(lan_stop)() };
    }
    let restored = crate::env::restore_boot_env();
    log.line(&format!("[gameapp] the host's boot is over in this process ({why}): the host is spent, another game needs the app closed and opened again; {restored} environment variable(s) the boot set are back to what they were"));
}

/// What the host's entry point is called with, on the boot's own thread.
struct ProbeCall {
    boot: ProbeBoot,
    patched: CString,
    modules: CString,
    profile: CString,
    /// `Documents`, for the boot thread's own fsync'd stage breadcrumbs: the last
    /// stage before a death inside the host names whether the boot thread even
    /// started (`play-probe-boot-enter`, the caller's) or reached the entry point
    /// (`play-probe-boot-thread`, this thread's, written immediately before the call).
    docs: std::path::PathBuf,
}

extern "C" fn probe_thread_main(arg: *mut c_void) -> *mut c_void {
    // SAFETY: `arg` is the `Box<ProbeCall>` `run_probe_boot` leaked for this thread, read once here. If the in-process quit ends this thread inside the host (`pthread_exit`), the box leaks.
    let call = unsafe { Box::from_raw(arg as *mut ProbeCall) };
    play_stage(&call.docs, "play-probe-boot-thread");
    // SAFETY: the host's `int dm_host_probe_boot(const char *patched, const char *modules, const char *profile)`, with NUL-terminated strings owned by `call`. The guest runs on this thread.
    let r = unsafe {
        (call.boot)(
            call.patched.as_ptr(),
            call.modules.as_ptr(),
            call.profile.as_ptr(),
        )
    };
    play_stage(&call.docs, "play-probe-boot-thread-returned");
    let mut st = BOOT_STATE.lock().unwrap_or_else(|e| e.into_inner());
    st.returned = Some(r);
    BOOT_CV.notify_all();
    std::ptr::null_mut()
}

/// How the host's entry point ended: `Returned(r)`, or `Quit` (the player's in-process quit tore the host down and ended the guest's thread).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ProbeEnd {
    Returned(c_int),
    Quit,
}

/// `dm_host_probe_boot` on a thread of its own (64 MB of stack, as the engine's own iOS shell gives its boot thread), waited for here. The guest's main thread is that thread, never the
/// caller's: the in-process quit ends every guest thread with `pthread_exit`, which must not happen to the chain's thread (the app's, with Rust and Swift frames on it). When the thread cannot
/// be started, the entry point runs on this thread as before (and the in-process quit is then not offered: the app closes on Quit).
fn run_probe_boot(call: ProbeCall, log: &dyn Log) -> ProbeEnd {
    {
        let mut st = BOOT_STATE.lock().unwrap_or_else(|e| e.into_inner());
        *st = BootState {
            active: false,
            returned: None,
            tearing: false,
            quit: false,
        };
    }
    let boot = call.boot;
    let arg = Box::into_raw(Box::new(call)) as *mut c_void;
    // SAFETY: plain pthread calls on a local attribute object; `probe_thread_main` takes ownership of `arg` when the thread starts.
    let started = unsafe {
        let mut attr: libc::pthread_attr_t = std::mem::zeroed();
        libc::pthread_attr_init(&mut attr);
        libc::pthread_attr_setstacksize(&mut attr, 64 << 20);
        let mut th: libc::pthread_t = std::mem::zeroed();
        let rc = libc::pthread_create(&mut th, &attr, probe_thread_main, arg);
        libc::pthread_attr_destroy(&mut attr);
        if rc == 0 {
            libc::pthread_detach(th);
        }
        rc
    };
    if started != 0 {
        log.line(&format!("[gameapp] the boot thread could not be started (pthread_create {started}): the guest runs on this thread, and Quit closes the app"));
        // SAFETY: the thread did not start, so `arg` is still ours.
        let call = unsafe { Box::from_raw(arg as *mut ProbeCall) };
        // SAFETY: as in `probe_thread_main`.
        let r = unsafe {
            boot(
                call.patched.as_ptr(),
                call.modules.as_ptr(),
                call.profile.as_ptr(),
            )
        };
        return ProbeEnd::Returned(r);
    }
    let mut st = BOOT_STATE.lock().unwrap_or_else(|e| e.into_inner());
    st.active = st.returned.is_none();
    // When the guest's entry point returns while the player's quit tears the host down (`tearing`), the wait goes on until the teardown is over (`quit`): the caller would
    // otherwise run the boot's end (the mounts closed, the output restored, back to Swift) concurrently with `dm_host_teardown_for_shell` and `restore_boot_env`.
    let mut returned_in_teardown: Option<std::time::Instant> = None;
    let mut gave_up = false;
    while !st.quit && (st.returned.is_none() || st.tearing) {
        if st.returned.is_none() {
            st = BOOT_CV.wait(st).unwrap_or_else(|e| e.into_inner());
            continue;
        }
        let since = *returned_in_teardown.get_or_insert_with(std::time::Instant::now);
        let Some(left) = TEARDOWN_WAIT.checked_sub(since.elapsed()) else {
            gave_up = true;
            break;
        };
        st = BOOT_CV
            .wait_timeout(st, left)
            .unwrap_or_else(|e| e.into_inner())
            .0;
    }
    st.active = false;
    let end = match st.returned {
        Some(r) if !st.tearing => ProbeEnd::Returned(r),
        _ => ProbeEnd::Quit,
    };
    drop(st);
    if gave_up {
        log.line(&format!("[gameapp] the host's entry point returned during the player's quit and its teardown is still not over after {} s: the boot ends anyway", TEARDOWN_WAIT.as_secs()));
    }
    end
}

/// `gameapp_quit_game`: the player's own way out of a game that has no time limit: SIGTERM to self, which the host answers with its graceful exit -- the same end as the time limit's, and the same
/// honoured boot, but its own line, so the next launch can tell a player who left from a process that died (`classify_previous_run` reads "the player ended the game").
pub fn quit_game(docs: &Path, chain_log: &dyn Log) {
    chain_log.line("[gameapp] the player ended the game: sending SIGTERM to self (the CAUSE of this exit, not a crash)");
    consume_boot_request(docs, chain_log, "the player ended the game");
    // SAFETY: signalling this process.
    unsafe {
        libc::kill(libc::getpid(), libc::SIGTERM);
    }
}

/// The boot's time limit. It belongs to ONE boot (`BOOT_GEN`): a boot that returned first is not followed, `seconds` later, by a SIGTERM into an app that has nothing left to end. It wakes every
/// second to look instead of sleeping the limit in one call.
fn arm_time_limit(
    seconds: i64,
    generation: i32,
    docs: std::path::PathBuf,
    chain_log: Arc<dyn Log>,
) {
    arm_time_limit_with(seconds, generation, docs, chain_log, |body| {
        std::thread::Builder::new()
            .name("boot-time-limit".into())
            .spawn(body)
            .map(|_| ())
    });
}

/// [`arm_time_limit`] with the thread start as a parameter (a test cannot make a real spawn fail). When the timer thread cannot be started the guest runs with NO time limit and the log says so
/// (it used to be a comment: "the caller's log is not reachable here"; the same family as the earlier review's unchecked `pthread_create`, review r2 N6).
fn arm_time_limit_with(
    seconds: i64,
    generation: i32,
    docs: std::path::PathBuf,
    chain_log: Arc<dyn Log>,
    spawn: impl FnOnce(Box<dyn FnOnce() + Send + 'static>) -> std::io::Result<()>,
) {
    if seconds <= 0 {
        return;
    }
    let log = chain_log.clone(); // the thread owns `chain_log`; a failed start still has to be able to say so
    let body: Box<dyn FnOnce() + Send + 'static> = Box::new(move || {
        for s in 1..=seconds {
            std::thread::sleep(std::time::Duration::from_secs(1));
            if BOOT_GEN.load(Ordering::SeqCst) != generation {
                chain_log.line(&format!("[gameapp] boot time limit of {seconds} s disarmed at {s} s: the boot returned first, no SIGTERM is sent"));
                return;
            }
        }
        chain_log.line(&format!("[gameapp] boot time limit {seconds} s reached: sending SIGTERM to self (the CAUSE of this exit, not a crash)"));
        consume_boot_request(&docs, &*chain_log, "the boot ran to its time limit");
        // SAFETY: signalling this process.
        unsafe {
            libc::kill(libc::getpid(), libc::SIGTERM);
        }
    });
    if let Err(e) = spawn(body) {
        log.line(&format!("[gameapp] boot time limit of {seconds} s NOT ARMED: the timer thread could not be started ({e}); the guest runs with no time limit"));
    }
}

/// `gameapp_as_reserve`: at the earliest point the app controls (a Mach-O initializer, before the managed runtime), decide whether this launch will boot and take the guest block now, later or
/// never. `docs` is `Documents`. Only on iOS unless `force`. Lines go to `Documents/gameapp.chain.log`, which the chain appends to later, so one file holds the whole launch.
pub fn early_init(docs: &Path, force: bool) {
    if !(force || cfg!(target_os = "ios")) {
        return;
    }
    LAUNCH_CEILING.store(sys::mem::available_bytes(), Ordering::SeqCst);
    let may_boot = docs.join(crate::layout::BOOT_ONLY).exists()
        || docs.join(crate::layout::FRAMEWORK_STAMP).exists();
    if !may_boot {
        return; // nothing to boot: leave the address space alone
    }
    let say = |s: &str| append_chain_log(docs, s);
    if let Some(c) = vm::census("at launch, before the .NET runtime") {
        say(&c);
    }
    let ceiling = sys::mem::available_bytes();
    EARLY_INIT_DECIDED.store(true, Ordering::SeqCst);
    match vm::reserve_decision(true, ceiling) {
        vm::ReserveWhen::SkippedHighCeiling => {
            say(&format!(
                "[gameapp] as-reserve: skipped -- this process may use {:.2} GB, so the engine keeps the guest pool in sparse files (measured at a 6132 MiB ceiling: nnMain) and a 5 GB block would only take the room the framework needs to dlopen",
                ceiling as f64 / 1_073_741_824.0
            ));
            if let Some(c) = vm::census("at launch, nothing reserved") {
                say(&c);
            }
        }
        vm::ReserveWhen::AfterDlopen => {
            RESERVE_LATER.store(true, Ordering::SeqCst);
            say(&format!(
                "[gameapp] as-reserve: deferred -- this process may use only {:.2} GB, so the 5 GB block is taken right AFTER the framework is dlopen'd: at launch first it left the 137 MB framework nowhere to land (vm_allocate(size=0x827CA000) failed with result=3, 1.50/1.00 GB holes)",
                ceiling as f64 / 1_073_741_824.0
            ));
        }
        vm::ReserveWhen::Never => {}
    }
}

/// The engine host the next boot will use, as `Documents/engine/active` names it (`bundled` or a 64-hex sha256; anything else reads as `bundled`).
/// The slots, the history and the rollback are `hc-ota`'s (`hc_ota::host`); this file only needs the pointer and the marker.
fn active_host_id(docs: &Path) -> String {
    match std::fs::read_to_string(docs.join("engine").join("active")) {
        Ok(s) => {
            let s = s.trim();
            if s.len() == 64 && s.bytes().all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f')) {
                s.to_string()
            } else {
                "bundled".to_string()
            }
        }
        Err(_) => "bundled".to_string(),
    }
}

/// What the next boot marker names instead of the active engine: `Some("previous")` when `boot_only` boots a framework with its own engine (`crate::previous_engine`), which is not the
/// active engine and must not be judged as it. `boot_only` sets it for each boot (None first).
static MARKER_HOST: Mutex<Option<&'static str>> = Mutex::new(None);

pub fn set_marker_host(host: Option<&'static str>) {
    *MARKER_HOST.lock().unwrap_or_else(|e| e.into_inner()) = host;
}

/// The marker's `host=`: the override when there is one, else the active engine.
fn marker_host(docs: &Path, over: Option<&'static str>) -> String {
    over.map_or_else(|| active_host_id(docs), str::to_string)
}

/// `Documents/engine/boot.marker`, written BEFORE the dlopen: which host this boot is about to run (`host=`), by which process (`pid=`). A game usually ends by killing the process
/// (`quit_game`), so nothing in this process can say how the boot ended; the NEXT launch reads this marker with `ibuilder_classify_previous_run_exit`'s verdict and decides whether the host
/// is confirmed or counts a failed start (`hc_ota::host::Store::reconcile`). Written aside and renamed: a torn marker would only read as "nothing to judge".
pub fn host_marker_begin(docs: &Path) {
    let dir = docs.join("engine");
    let host = marker_host(docs, *MARKER_HOST.lock().unwrap_or_else(|e| e.into_inner()));
    let text = format!("host={host}\npid={}\n", std::process::id());
    let _ = hc_core::util::write_atomic(&dir.join("boot.marker"), text.as_bytes());
}

/// The boot did return (or could not start): `ended=` is the how (`returned`, `returned-error`, `dlopen-failed`, `no-entry-point`). Without this line the marker means "the process did
/// not come back".
pub fn host_marker_end(docs: &Path, how: &str) {
    use std::io::Write;
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .append(true)
        .open(docs.join("engine").join("boot.marker"))
    {
        let _ = writeln!(f, "ended={how}");
        let _ = f.sync_all();
    }
}

/// The Play stage, fsync'd into `.diag/launch-stage.txt` (the file the Swift breadcrumb
/// reads first on the next launch) plus the history file: a death inside stage 5 -- dlopen,
/// the host's entry, jetsam -- names its exact step on the next launch's home banner and
/// diagnostics page instead of vanishing silently.
pub fn play_stage(docs: &Path, stage: &str) {
    use std::io::Write;
    let dir = docs.join(".diag");
    let _ = std::fs::create_dir_all(&dir);
    if let Ok(mut f) = std::fs::File::create(dir.join("launch-stage.txt")) {
        let _ = writeln!(f, "{stage}");
        let _ = f.sync_all();
    }
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(dir.join("launch-stage-history.txt"))
    {
        let _ = writeln!(f, "stage5 {stage}");
        let _ = f.sync_all();
    }
}

/// The boot error verbatim (dlerror / missing symbol), fsync'd for the Swift failure
/// dialog and the next launch's banner: never swallowed into a bare return code.
pub fn boot_error(docs: &Path, text: &str) {
    use std::io::Write;
    let dir = docs.join(".diag");
    let _ = std::fs::create_dir_all(&dir);
    if let Ok(mut f) = std::fs::File::create(dir.join("boot-error.txt")) {
        let _ = writeln!(f, "{text}");
        let _ = f.sync_all();
    }
}

/// `as_say`: a line straight into `Documents/gameapp.chain.log` (append, one `open` per line: usable before anything is initialised).
pub fn append_chain_log(docs: &Path, line: &str) {
    use std::io::Write;
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(docs.join(crate::layout::CHAIN_LOG))
    {
        let _ = writeln!(f, "{line}");
    }
}

/// stage 5 by `dlopen`.
pub struct DlopenBoot {
    live: Arc<LiveQueue>,
}

impl DlopenBoot {
    pub fn new(live: Arc<LiveQueue>) -> DlopenBoot {
        DlopenBoot { live }
    }
}

type ProbeBoot = unsafe extern "C" fn(*const c_char, *const c_char, *const c_char) -> c_int;
type SetLayer = unsafe extern "C" fn(*mut c_void);
type SetFsOps = unsafe extern "C" fn(*const c_void) -> c_int;
type LiveHandler = unsafe extern "C" fn(
    *const c_char,
    *const c_void,
    u32,
    *const c_void,
    u32,
    *mut c_char,
    c_int,
) -> c_int;
type LiveSet = unsafe extern "C" fn(LiveHandler);
type LiveReady = unsafe extern "C" fn();

impl BootHost for DlopenBoot {
    fn boot(&self, req: &BootRequest<'_>, v: &View<'_>) -> BootResult {
        let generation = BOOT_GEN.fetch_add(1, Ordering::SeqCst) + 1; // this boot's number: its timer is armed for it alone
        arm_time_limit(
            req.seconds,
            generation,
            v.docs.root().to_path_buf(),
            v.chain_log.clone(),
        );
        let (stage, guest) = self.boot_framework(req, v);
        BOOT_GEN.fetch_add(1, Ordering::SeqCst); // the boot is over: its timer stands down
        BootResult { stage, guest }
    }
}

impl DlopenBoot {
    fn boot_framework(&self, req: &BootRequest<'_>, v: &View<'_>) -> (i32, i32) {
        let log: &dyn Log = &**v.chain_log;
        if host_spent() {
            // its writable data still holds the last game: a second boot in this process would start from that, not from a fresh host
            log.line("[gameapp] stage 5 boot REFUSED: a game already ran in this process and its host is spent (torn down by the player's quit, or its boot already ended) -- close the app and open it again to play");
            RELOAD_REFUSED.store(true, Ordering::SeqCst); // the app's « ferme puis rouvre » (`ibuilder_boot_refused_reload`)
            crate::env::restore_boot_env(); // this refused boot's own variables (`run_boot`) do not stay in the process either
            return (3, -1);
        }
        crate::sys::signals::note_step("boot-redirect");
        log.line("[gameapp] step: boot-redirect");
        if redirect::redirect_guest_output(&v.docs.guest_log()) {
            log.line("[gameapp] the guest's fd 1/2 now go to Documents/gameapp.guest.log (not the console's)");
        } else {
            log.line("[gameapp] could not open Documents/gameapp.guest.log: the guest's output has nowhere to go");
        }
        // The host reads its runtime profile lazily, at its first `dm_profile()` call, from DM_PROFILE; a call that comes before the variable is set loads the compiled generic profile for good
        // (reserve 0x100000000, alias 0, stack 0x1000000: the guest then died right after nnosInitialize). Anything between the dlopen and the boot can make that call (`dm_front_set_layer`, the
        // touch pad's lookups of the host), so the host's variables are set BEFORE the framework is loaded, not after, as the Python shim did.
        for k in ["PROBE_MODE", "DM_PROFILE", "DM_ROMFS"] {
            crate::env::note_before_boot(k); // put back after an in-process quit (env::restore_boot_env)
        }
        sys::setenv("PROBE_MODE", "boot");
        sys::setenv("DM_PROFILE", &req.profile.to_string_lossy());
        if !req.romfs.is_empty() {
            sys::setenv("DM_ROMFS", req.romfs);
        }
        log.line(&format!(
            "[gameapp] stage 5 boot: dlopen {}",
            req.framework.display()
        ));
        if cfg!(target_os = "ios") {
            // the framework is one 137 MB image with vmaddr 0: if it does not fit, the error is `vm_allocate(size=0x827CA000) failed with result=3` and nothing says how much room was left
            if let Some(c) = vm::census("before the dlopen") {
                log.line(&c);
            }
        }
        let Ok(path) = CString::new(req.framework.as_os_str().as_encoded_bytes()) else {
            log.line("[gameapp] dlopen FAILED: the framework path has a NUL");
            crate::env::restore_boot_env(); // the host never ran: the boot's variables go
            redirect::restore_output();
            return (3, -1);
        };
        // dyld returns an image already loaded at this path whatever the file holds now (sys::fwload): the Oodle decoder of the shader extraction loaded the framework of the game it
        // built, and a game built since would boot that one's code.
        RELOAD_REFUSED.store(false, Ordering::SeqCst);
        let fw_id = fwload::identify(req.framework, None);
        if let Some(id) = &fw_id
            && let Err(e) = fwload::check(id)
        {
            log.line(&format!("[gameapp] stage 5 boot REFUSED: {e}"));
            RELOAD_REFUSED.store(true, Ordering::SeqCst);
            crate::env::restore_boot_env(); // the host never ran: the boot's variables go
            redirect::restore_output();
            return (3, -1);
        }
        // The marker the next launch judges this boot by (engine host OTA): before anything of the host can run.
        let docs_root = v.docs.root().to_path_buf();
        // Sparse file-backed guest memory (the tvOS player forces DM_GUEST_FILE +
        // DM_GUEST_FILE_DIR in Swift before the chain): env.txt re-applied by
        // prepare_boot may have put DM_GUEST_FILE=0 back, so with a guest-file dir
        // set, file backing wins unconditionally. The address-space reserve below
        // still runs: it is a PROT_NONE VA block (no footprint, no jetsam), and the
        // engine maps its sparse files MAP_FIXED over that same block
        // (guest_files_map). Cancelling the reserve for guest-file boots was the
        // 0.3.20 Everwarder TV crash: the engine mmap'd its 5 GiB block itself at
        // nnosInitialize, after the framework's 2.04 GiB span had taken the top of
        // the process's one 6 GiB hole (largest free 3.96 GiB, errno 12). Only a
        // stale DM_AS_AT from env.txt is cleared here; reserve_block sets a fresh
        // one after the dlopen. Before that, the profile is rebalanced to the hole
        // the framework will leave (vm::rebalance_profile): the profile's block and
        // the framework's 2.04 GiB span cannot both fit a TV's one 6 GiB hole in
        // either order, and shrinking the alias region to its floor starved Unity's
        // allocator (Everwarder 0.3.22, ALLOC_FAULT at nnMain) while the heap region
        // presized to the whole pool sat untouched -- so the heap gives way to the
        // alias region instead. A stale DM_ALIAS_SIZE/DM_STACK_SIZE from env.txt (a
        // phone tuning, up to 48 GiB of alias) would fight that profile, so both go
        // too; reserve_block sets them again only if the block still lands short.
        let guest_file = std::env::var_os("DM_GUEST_FILE_DIR")
            .is_some_and(|d| !d.is_empty())
            || std::env::var("DM_GUEST_FILE").is_ok_and(|v| !v.is_empty() && v != "0");
        if guest_file {
            sys::setenv("DM_GUEST_FILE", "1");
            for k in ["DM_AS_AT", "DM_ALIAS_SIZE", "DM_STACK_SIZE"] {
                crate::env::note_before_boot(k);
                sys::unsetenv(k);
            }
            log.line("[gameapp] guest memory is sparse-file backed (DM_GUEST_FILE=1): the VA block is still reserved after the dlopen (PROT_NONE, no footprint) and the files map over it");
            vm::rebalance_profile(req.profile, req.framework, Some(&v.docs.guest_log()), &|line| log.line(line));
        }
        crate::sys::signals::note_step("dlopen-framework");
        log.line("[gameapp] step: dlopen-framework");
        play_stage(&docs_root, "play-stage5-dlopen");
        host_marker_begin(&docs_root);
        log.line(&format!(
            "[gameapp] engine host: {} (Documents/engine/boot.marker written)",
            active_host_id(&docs_root)
        ));
        // SAFETY: dlopen of a NUL-terminated path.
        let h = unsafe { libc::dlopen(path.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL) };
        if h.is_null() {
            host_marker_end(&docs_root, "dlopen-failed");
            play_stage(&docs_root, "play-dlopen-failed");
            boot_error(&docs_root, &format!("dlopen FAILED: {}", dlerror_text()));
            let line = format!("[gameapp] dlopen FAILED: {}", dlerror_text());
            log.line(&line);
            // The same line on fd 2, which is the guest log until `restore_output`: `markers::note_boot_result` reads the refusal ("file system sandbox blocked mmap()") from THERE, as the
            // C shim's `logln` (chain log + stderr) put it there. The chain log alone never reached it (review r5 P1 follow-up: in the Rust build the load-blocked record was never written).
            redirect::write_fd2(&line);
            crate::env::restore_boot_env(); // the host never ran: the boot's variables go
            redirect::restore_output();
            return (3, -1);
        }
        log.line("[gameapp] dlopen OK");
        play_stage(&docs_root, "play-dlopen-ok");
        crate::sys::signals::note_step("dlopen-ok");
        // The framework's base for the signal line's `DmGameProbe+0xoffset`: dlsym of the entry
        // point, then dladdr for its image base (outside the handler, where dyld locks are fine).
        {
            // SAFETY: `h` is the live dlopen handle; the name is NUL-terminated.
            let sym = unsafe { libc::dlsym(h, c"dm_host_probe_boot".as_ptr()) };
            if !sym.is_null() {
                let mut info: libc::Dl_info = unsafe { std::mem::zeroed() };
                // SAFETY: `sym` is a loaded image's symbol; dladdr fills `info` or returns 0.
                if unsafe { libc::dladdr(sym, &mut info) } != 0 && !info.dli_fbase.is_null() {
                    crate::sys::signals::note_image(1, info.dli_fbase as usize, "DmGameProbe");
                }
            }
        }
        if let Some(id) = fw_id {
            fwload::record(id);
        }
        HOST.store(h, Ordering::Release); // the managed side may now ask it for the touch gamepad
        let mut do_reserve = RESERVE_LATER.swap(false, Ordering::SeqCst);
        if !do_reserve
            && cfg!(target_os = "ios")
            && !EARLY_INIT_DECIDED.swap(true, Ordering::SeqCst)
        {
            // The first boot right after a build made in this session: at launch there was nothing to boot, so early_init decided nothing. The decision is taken now, with the
            // ceiling measured at launch (now it would read lower: the build and the dlopen used memory).
            let at_launch = LAUNCH_CEILING.load(Ordering::SeqCst);
            let ceiling = if at_launch > 0 {
                at_launch
            } else {
                sys::mem::available_bytes()
            };
            do_reserve = matches!(
                vm::reserve_decision(true, ceiling),
                vm::ReserveWhen::AfterDlopen
            );
            log.line(&format!(
                "[gameapp] as-reserve: first boot after a build in this session, ceiling {:.2} GB at launch: {}",
                ceiling as f64 / 1_073_741_824.0,
                if do_reserve { "the block goes in after the dlopen" } else { "no block" }
            ));
        }
        if do_reserve {
            // the low-ceiling case: the block goes in now that the framework has landed; what it sets is put back after an in-process quit (env::restore_boot_env)
            for k in ["DM_AS_AT", "DM_ALIAS_SIZE", "DM_AS_SIZE", "DM_STACK_SIZE"] {
                crate::env::note_before_boot(k);
            }
            play_stage(&docs_root, "play-as-reserve");
            crate::sys::signals::note_step("as-reserve");
            let env = RealEnv;
            let docs = v.docs.root().to_path_buf();
            let reserved = vm::reserve_block(req.profile, &env, &|s| append_chain_log(&docs, s));
            play_stage(
                &docs_root,
                if reserved.is_some() {
                    "play-as-reserved"
                } else {
                    "play-as-reserve-failed"
                },
            );
        }
        // The window. The engine presents into front_metal_layer(), which the host answers from what dm_front_set_layer was given; with none, the engine reads "no window" and draws nothing, which is
        // how a game that ran and played its audio was never seen (device, 2026-11-17).
        crate::sys::signals::note_step("boot-set-layer");
        log.line("[gameapp] step: boot-set-layer");
        play_stage(&docs_root, "play-set-layer");
        let set_layer = host_symbol("dm_front_set_layer");
        let layer = game_layer();
        if !set_layer.is_null() && !layer.is_null() {
            // SAFETY: the host's `void dm_front_set_layer(void *layer)`.
            unsafe { std::mem::transmute::<*mut c_void, SetLayer>(set_layer)(layer) };
            log.line(&format!("[gameapp] the game layer {layer:p} was handed to the host: the engine has a window and presents into it"));
        } else {
            log.line(&format!(
                "[gameapp] no game layer handed to the host ({}): the guest runs with no window and nothing is drawn",
                if set_layer.is_null() { "this host has no dm_front_set_layer: an older host-prebuilt.dylib" } else { "the app created none" }
            ));
        }
        // DirectArchive for .nsp/.xci (engine-patches/0550): the app's file-system seam, before anything can open the game's RomFS image.
        // SAFETY: `fs_ops()` returns either null or the FFI crate's static `hyper_fs_ops_t` table.
        unsafe { register_fs_ops(&host_symbol, fs_ops(), log) };
        // Local multiplayer: the Wi-Fi discovery before the guest starts.
        // SAFETY: `host_symbol` returns null or the loaded host's function of that name.
        unsafe {
            start_lan_play(
                &host_symbol,
                std::env::var("DM_NETWORK").ok().as_deref(),
                log,
            )
        };
        // Shaders the game's library lacks, translated while it runs (paches/0008). A host without it draws without them, as before.
        let live_set = host_symbol("nvn_live_set");
        let live_ready = host_symbol("nvn_live_ready");
        set_live(Some(self.live.clone()));
        if !live_ready.is_null() {
            // SAFETY: the host's `void nvn_live_ready(void)`.
            let ready: LiveReady =
                unsafe { std::mem::transmute::<*mut c_void, LiveReady>(live_ready) };
            self.live.set_ready(Arc::new(move || unsafe { ready() }));
        }
        if !live_set.is_null()
            && !live_ready.is_null()
            && std::env::var_os("GAMEAPP_LIVE_THREAD").is_some()
        {
            // SAFETY: the host's `void nvn_live_set(handler)`; `live_handler` has the C signature it expects and lives for the whole process.
            unsafe { std::mem::transmute::<*mut c_void, LiveSet>(live_set)(live_handler) };
            log.line(&format!("[gameapp] shaders missing from the library: translated while the game runs (DM_LIVE_SHADERS={})", std::env::var("DM_LIVE_SHADERS").unwrap_or_else(|_| "pause".into())));
        } else {
            log.line(&format!(
                "[gameapp] shaders missing from the library are drawn without ({})",
                if live_set.is_null() {
                    "this host has no nvn_live_set: built without paches/0008"
                } else {
                    "the chain started no live translation thread"
                }
            ));
        }
        crate::sys::signals::note_step("boot-probe-lookup");
        log.line("[gameapp] step: boot-probe-lookup");
        play_stage(&docs_root, "play-entry-lookup");
        let boot = host_symbol("dm_host_probe_boot");
        if boot.is_null() {
            host_marker_end(&docs_root, "no-entry-point");
            play_stage(&docs_root, "play-no-entry-point");
            boot_error(
                &docs_root,
                &format!("dlsym dm_host_probe_boot FAILED: {}", dlerror_text()),
            );
            log.line(&format!(
                "[gameapp] dlsym dm_host_probe_boot FAILED: {}",
                dlerror_text()
            ));
            host_spent_after_boot(log, "its entry point was not found");
            redirect::restore_output();
            return (4, -1);
        }
        log.line(&format!(
            "[gameapp] dm_host_probe_boot(patched=\"{}\", modules=\"{}\", profile=\"{}\")",
            req.patched.display(),
            req.modules,
            req.profile.display()
        ));
        let (Ok(p), Ok(m), Ok(pr)) = (
            CString::new(req.patched.as_os_str().as_encoded_bytes()),
            CString::new(req.modules),
            CString::new(req.profile.as_os_str().as_encoded_bytes()),
        ) else {
            log.line("[gameapp] dm_host_probe_boot: an argument has a NUL");
            host_spent_after_boot(
                log,
                "its entry point could not be given the boot's arguments",
            );
            redirect::restore_output();
            return (4, -1);
        };
        crate::sys::signals::note_step("dm-host-probe-boot");
        log.line("[gameapp] step: dm-host-probe-boot");
        play_stage(&docs_root, "play-probe-boot-enter");
        // SAFETY: `boot` is the host's `int dm_host_probe_boot(const char *patched, const char *modules, const char *profile)`.
        let boot = unsafe { std::mem::transmute::<*mut c_void, ProbeBoot>(boot) };
        let end = run_probe_boot(
            ProbeCall {
                boot,
                patched: p,
                modules: m,
                profile: pr,
                docs: docs_root.clone(),
            },
            log,
        );
        host_marker_end(&docs_root, marker_end(end));
        play_stage(&docs_root, "play-probe-boot-returned");
        let r = match end {
            ProbeEnd::Returned(r) => {
                log.line(&format!("[gameapp] dm_host_probe_boot returned {r}"));
                host_spent_after_boot(log, "its entry point returned");
                r
            }
            ProbeEnd::Quit => {
                log.line("[gameapp] the player quit the game: the host was torn down in this process and the boot ends here, back to the app");
                0
            }
        };
        redirect::restore_output();
        (0, r)
    }
}

/// The marker's `ended=` for a boot whose entry point came back: `returned` when the guest returned 0 or the player quit, `returned-error` when the entry point returned an error.
/// The next launch confirms a pending OTA host on `returned` only (`hc_ota::host::Store::reconcile`): an error return confirmed it as a clean end.
fn marker_end(end: ProbeEnd) -> &'static str {
    match end {
        ProbeEnd::Returned(0) | ProbeEnd::Quit => "returned",
        ProbeEnd::Returned(_) => "returned-error",
    }
}

fn dlerror_text() -> String {
    // SAFETY: dlerror returns NULL or a NUL-terminated string valid until the next dl* call on this thread.
    unsafe {
        let e = libc::dlerror();
        if e.is_null() {
            "(no message)".to_string()
        } else {
            CStr::from_ptr(e).to_string_lossy().into_owned()
        }
    }
}

#[allow(dead_code)]
fn _assert_env_is_object_safe(_: &dyn Env) {}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::log::MemLog;

    /// The boot's wait is one per process: the tests that use it take turns.
    static PROBE_TESTS: Mutex<()> = Mutex::new(());
    static RELEASE: AtomicBool = AtomicBool::new(false);
    static SEEN_THREAD: AtomicBool = AtomicBool::new(false);

    unsafe extern "C" fn probe_returns_7(
        _: *const c_char,
        m: *const c_char,
        _: *const c_char,
    ) -> c_int {
        // SAFETY: the test passes NUL-terminated strings.
        let m = unsafe { CStr::from_ptr(m) }.to_string_lossy().into_owned();
        assert_eq!(m, "main sdk");
        SEEN_THREAD.store(std::thread::current().name().is_none(), Ordering::SeqCst); // a pthread of its own, not the test's named thread
        7
    }

    unsafe extern "C" fn probe_blocks(
        _: *const c_char,
        _: *const c_char,
        _: *const c_char,
    ) -> c_int {
        while !RELEASE.load(Ordering::SeqCst) {
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        1
    }

    fn call(boot: ProbeBoot) -> ProbeCall {
        ProbeCall {
            boot,
            patched: CString::new("/flat").unwrap(),
            modules: CString::new("main sdk").unwrap(),
            profile: CString::new("/profile.tsv").unwrap(),
            docs: std::env::temp_dir(),
        }
    }

    #[test]
    fn the_host_entry_point_runs_on_its_own_thread_and_its_return_comes_back() {
        let _g = PROBE_TESTS.lock().unwrap_or_else(|e| e.into_inner());
        let log = MemLog::new();
        assert_eq!(
            run_probe_boot(call(probe_returns_7), &*log),
            ProbeEnd::Returned(7)
        );
        assert!(
            SEEN_THREAD.load(Ordering::SeqCst),
            "dm_host_probe_boot ran on the caller's thread"
        );
        assert!(!BOOT_STATE.lock().unwrap().active, "the wait is over");
    }

    #[test]
    fn an_in_process_quit_ends_the_wait_without_a_return_and_needs_a_boot_under_way() {
        let _g = PROBE_TESTS.lock().unwrap_or_else(|e| e.into_inner());
        let log = MemLog::new();
        // no boot under way: nothing to tear down, the caller closes the app as before
        assert!(!quit_game_in_process(Path::new("/nonexistent"), &*log));
        assert!(log.text().contains("no game is running"), "{}", log.text());
        RELEASE.store(false, Ordering::SeqCst);
        let waiter = std::thread::spawn(|| run_probe_boot(call(probe_blocks), &*MemLog::new()));
        // what quit_game_in_process does once the host is torn down (the teardown itself needs a loaded host)
        loop {
            let mut st = BOOT_STATE.lock().unwrap();
            if st.active {
                st.quit = true;
                BOOT_CV.notify_all();
                break;
            }
            drop(st);
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        assert_eq!(waiter.join().unwrap(), ProbeEnd::Quit);
        RELEASE.store(true, Ordering::SeqCst); // the stand-in guest thread ends (the real one is ended by the engine's teardown)
        // and writes its return before the next test's boot resets the state
        while BOOT_STATE.lock().unwrap().returned.is_none() {
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
    }

    #[test]
    fn a_return_during_the_quit_s_teardown_waits_for_the_teardown_to_end() {
        let _g = PROBE_TESTS.lock().unwrap_or_else(|e| e.into_inner());
        RELEASE.store(false, Ordering::SeqCst);
        let waiter = std::thread::spawn(|| run_probe_boot(call(probe_blocks), &*MemLog::new()));
        // what quit_game_in_process does under the lock when it marks the host torn down (the teardown itself needs a loaded host)
        loop {
            let mut st = BOOT_STATE.lock().unwrap();
            if st.active {
                st.tearing = true;
                break;
            }
            drop(st);
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        // the guest's entry point returns while the teardown runs
        RELEASE.store(true, Ordering::SeqCst);
        while BOOT_STATE.lock().unwrap().returned.is_none() {
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
        assert!(
            !waiter.is_finished(),
            "the boot ended while the player's quit was still tearing the host down"
        );
        // the teardown is over
        {
            let mut st = BOOT_STATE.lock().unwrap();
            st.quit = true;
            BOOT_CV.notify_all();
        }
        assert_eq!(waiter.join().unwrap(), ProbeEnd::Quit);
        assert!(!BOOT_STATE.lock().unwrap().active, "the wait is over");
    }

    static SEEN: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    unsafe extern "C" fn fake_set_fs_ops(ops: *const c_void) -> c_int {
        SEEN.store(ops as *mut c_void, Ordering::SeqCst);
        0
    }

    #[test]
    fn the_fs_seam_is_handed_to_a_host_that_has_the_symbol_and_skipped_otherwise() {
        let table = 0x1234usize as *const c_void;
        let log = MemLog::new();
        let none = |_: &str| std::ptr::null_mut();
        // SAFETY: `none` returns null so `table` is never dereferenced by `fake_set_fs_ops`, and `fake_set_fs_ops` only records the pointer address.
        unsafe {
            assert!(!register_fs_ops(&none, table, &*log));
            assert!(
                log.text().contains("no dm_romfs_set_fs_ops") && log.text().contains("ENOSYS"),
                "{}",
                log.text()
            );
            let log = MemLog::new();
            let host = |n: &str| {
                assert_eq!(n, "dm_romfs_set_fs_ops");
                fake_set_fs_ops as *mut c_void
            };
            assert!(register_fs_ops(&host, table, &*log));
            assert_eq!(SEEN.load(Ordering::SeqCst) as usize, 0x1234);
            assert!(
                log.text().contains("registered with the host"),
                "{}",
                log.text()
            );
            let log = MemLog::new();
            assert!(!register_fs_ops(&host, std::ptr::null(), &*log));
            assert!(
                log.text().contains("no hyper_fs_ops_t table"),
                "{}",
                log.text()
            );
        }
    }

    static LAN_CALLS: Mutex<Vec<&'static str>> = Mutex::new(Vec::new());
    extern "C" fn fake_peers() {
        LAN_CALLS.lock().unwrap().push("peers");
    }
    extern "C" fn fake_start() {
        LAN_CALLS.lock().unwrap().push("start");
    }

    #[test]
    fn lan_play_starts_the_discovery_only_for_lan_and_only_on_a_host_that_has_it() {
        let host = |n: &str| match n {
            "dm_lan_apply_saved_peers" => fake_peers as *mut c_void,
            "dm_lan_discovery_start" => fake_start as *mut c_void,
            _ => std::ptr::null_mut(),
        };
        let none = |_: &str| std::ptr::null_mut();
        // SAFETY: the lookups return null or `extern "C" fn()` stand-ins.
        unsafe {
            for net in [None, Some("off"), Some("online"), Some("LAN"), Some("")] {
                let log = MemLog::new();
                assert!(!start_lan_play(&host, net, &*log), "{net:?}");
                assert!(log.text().is_empty(), "{net:?}: {}", log.text());
            }
            assert!(LAN_CALLS.lock().unwrap().is_empty());
            let log = MemLog::new();
            assert!(!start_lan_play(&none, Some("lan"), &*log));
            assert!(log.text().contains("0566"), "{}", log.text());
            assert!(LAN_CALLS.lock().unwrap().is_empty());
            let log = MemLog::new();
            assert!(start_lan_play(&host, Some("lan"), &*log));
            // the typed peers first, as the engine's front end does
            assert_eq!(*LAN_CALLS.lock().unwrap(), vec!["peers", "start"]);
            assert!(log.text().contains("découverte"), "{}", log.text());
        }
    }

    #[test]
    fn the_boot_marker_names_the_active_host_and_ends_only_when_the_boot_returns() {
        let d = std::env::temp_dir().join(format!("boot-marker-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        // no pointer: the bundled host
        host_marker_begin(&d);
        let m = std::fs::read_to_string(d.join("engine/boot.marker")).unwrap();
        assert!(m.starts_with("host=bundled\npid="), "{m}");
        assert!(
            !m.contains("ended="),
            "a marker with no end means the process did not come back"
        );
        // a pointer to an OTA host (64 hex), and a pointer that is not one
        let sha = "ab".repeat(32);
        std::fs::write(d.join("engine/active"), format!("{sha}\n")).unwrap();
        host_marker_begin(&d);
        host_marker_end(&d, "returned");
        let m = std::fs::read_to_string(d.join("engine/boot.marker")).unwrap();
        assert!(
            m.starts_with(&format!("host={sha}\n")) && m.trim_end().ends_with("ended=returned"),
            "{m}"
        );
        // a framework booted with its own engine: the marker names it, not the active OTA engine
        assert_eq!(
            marker_host(&d, Some(crate::previous_engine::PREVIOUS_ENGINE_MARKER)),
            "previous"
        );
        assert_eq!(marker_host(&d, None), sha);
        std::fs::write(d.join("engine/active"), "../../etc/passwd\n").unwrap();
        // A blocking directory at the legacy fixed temp name `.boot.marker.tmp` must not prevent host_marker_begin from writing atomically.
        std::fs::create_dir_all(d.join("engine/.boot.marker.tmp")).unwrap();
        host_marker_begin(&d);
        assert!(
            std::fs::read_to_string(d.join("engine/boot.marker"))
                .unwrap()
                .starts_with("host=bundled\n")
        );
        assert!(hc_core::util::stray_temps(&d.join("engine"), "boot.marker").is_empty());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_boot_whose_entry_point_returned_an_error_does_not_end_the_marker_as_a_clean_return() {
        assert_eq!(marker_end(ProbeEnd::Returned(0)), "returned");
        assert_eq!(marker_end(ProbeEnd::Quit), "returned");
        assert_eq!(marker_end(ProbeEnd::Returned(7)), "returned-error");
        assert_eq!(marker_end(ProbeEnd::Returned(-1)), "returned-error");
    }

    #[test]
    fn a_time_limit_whose_thread_cannot_start_says_so() {
        let log = MemLog::new();
        arm_time_limit_with(45, 7, std::env::temp_dir(), log.clone(), |_body| {
            Err(std::io::Error::other("no threads left"))
        });
        let text = log.text();
        assert!(
            text.contains("boot time limit of 45 s NOT ARMED")
                && text.contains("no threads left")
                && text.contains("no time limit"),
            "{text}"
        );
    }

    #[test]
    fn a_time_limit_that_starts_says_nothing_and_none_is_armed_for_zero_seconds() {
        let log = MemLog::new();
        let started = std::cell::Cell::new(false);
        arm_time_limit_with(0, 1, std::env::temp_dir(), log.clone(), |_body| {
            started.set(true);
            Ok(())
        });
        assert!(
            !started.get() && log.lines().is_empty(),
            "no limit asked for: no thread"
        );
        arm_time_limit_with(30, 1, std::env::temp_dir(), log.clone(), |_body| {
            started.set(true);
            Ok(()) // the body is dropped, not run: nothing is signalled
        });
        assert!(started.get() && log.lines().is_empty(), "{:?}", log.lines());
    }
}

//! The address space, and the guest block taken before the app's own loading fragments it (DECISIONS traps 22, 24, 25, 27). Port of `as_census`, `as_profile_hex`,
//! `gameapp_as_reserve`, `as_reserve_block`, `gameapp_address_space` of `gameapp_shim.c`.
//!
//! An iPhone gives a process under 450 GB of address space and the system itself reserves almost all of it before `main()` runs (measured 2026-11-17: 445.94 GB in use, of which 385.0 GB is
//! one VM_MEMORY_GUARD region and 54.8 GB an untagged one; 4.02 GB free in gaps of 2.96, 0.58 and 0.28 GB). The engine asks for ONE contiguous block (the profile's `mem_reserve`, 5 GB) when
//! the guest reaches `nnosInitialize`, and by then this app has loaded the runtime and the 195 MB framework, so no 5 GB hole is left: `die("reserve guest AS")`. So the block is taken at the
//! earliest point this app controls (a Mach-O initializer: `ibuilder-ffi`'s `__mod_init_func`) and the engine is told where it is: `DM_AS_AT`, mapped `MAP_FIXED` over this reservation
//! (paches/0006). Nothing is committed -- PROT_NONE costs address space only, no memory, no jetsam.
//!
//! Only a launch that BOOTS takes it, and only below a ceiling of 5 GiB (above it the engine keeps the guest pool in sparse files and a 5 GB block would only take the room the framework
//! needs to dlopen). At a low ceiling the block goes right AFTER the framework is dlopen'd (trap 25: framework first, block immediately after).
//!
//! Sparse-file guest memory (DM_GUEST_FILE, forced on a TV) does NOT remove the need for this block: the files are mapped MAP_FIXED over the same contiguous
//! reservation (`guest_files_map` in hle_svc.c), and the reservation itself is PROT_NONE address space that costs no footprint. Cancelling the reserve for a
//! guest-file boot left the engine to mmap its 5 GiB block at nnosInitialize, after the framework's 2.04 GiB segment span had taken the top of the tvOS
//! process's one 6 GiB hole: largest free 3.96 GiB, `FATAL reserve guest AS (5.00 GiB, errno 12)` (Everwarder on Apple TV, 0.3.20). So a guest-file boot
//! reserves exactly like an anonymous one, and when the remaining hole is smaller than the profile's block the alias region shrinks in 128 MB steps and
//! then the stack region to 128 MB (DM_ALIAS_SIZE / DM_STACK_SIZE tell the engine the sizes it actually got; the heap is never shrunk).
//!
//! That order is wrong when the heap region is the oversized part. Everwarder on Apple TV (0.3.22): the process has ONE 6 GiB hole, the framework's
//! segment span takes 2.04 GiB of it (the host's __DATA_CONST/__DATA are linked at 0x7ffc0000/0x80000000, so the span is mostly the empty game hole),
//! and the profile's 5 GiB block (256 MB front + 3.25 GiB heap + 256 MB stack + 1.25 GiB alias, the heap presized to the whole application pool)
//! cannot fit beside it in either order -- 5 + 2.04 > 6, so reserving the guest block BEFORE the dlopen only leaves the framework nowhere to land
//! (trap 25: `vm_allocate(size=0x827CA000)` fails). Shrinking the alias to its 256 MB floor left Unity's allocator no room: it mapped 2.01 GiB of
//! alias before its first frames on the simulator and died on the TV with ALLOC_FAULT / SIGSEGV at nnMain, the 3.25 GiB heap region untouched.
//! So a guest-file (TV) boot first REBALANCES the profile to the hole that will actually be left after the dlopen ([`rebalance_profile`], before
//! the dlopen, in the profile file the engine reads): the block is what fits, the heap region gives way down to a 1 GiB floor, the stack region to
//! 128 MB, and everything else goes to the alias region (Everwarder: 3.875 GiB block, 1 GiB heap, 2.5 GiB alias). Only when that gives the alias
//! region MORE than the profile had; otherwise the profile and the old shrink order stand.

use crate::env::Env;
use crate::tsv::profile_hex;
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};

#[cfg(target_vendor = "apple")]
mod mach {
    unsafe extern "C" {
        pub static mach_task_self_: u32;
        pub fn task_info(task: u32, flavor: u32, info: *mut i32, count: *mut u32) -> i32;
        pub fn vm_region_recurse_64(
            task: u32,
            address: *mut usize,
            size: *mut usize,
            depth: *mut u32,
            info: *mut i32,
            count: *mut u32,
        ) -> i32;
    }
    pub const TASK_VM_INFO: u32 = 22;
}

/// One region of the map.
#[derive(Clone, Copy, Debug)]
pub struct Region {
    pub start: u64,
    pub size: u64,
    pub tag: u32,
}

/// `(min_address, max_address)` of this task's map.
#[cfg(target_vendor = "apple")]
fn bounds() -> (u64, u64) {
    // SAFETY: a 64-bit aligned buffer large enough for task_vm_info (372 bytes = 93 ints); count is in ints; the port is this task's own.
    unsafe {
        let mut vm = [0u64; 48];
        let mut n: u32 = 93;
        if mach::task_info(
            mach::mach_task_self_,
            mach::TASK_VM_INFO,
            vm.as_mut_ptr() as *mut i32,
            &mut n,
        ) == 0
            && n >= 42
        {
            return (vm[19], vm[20]); // min_address at 152, max_address at 160
        }
    }
    (0, 0)
}

/// Walk the map with `vm_region_recurse_64`, calling `f(region)` for every leaf region in address order.
#[cfg(target_vendor = "apple")]
fn walk(f: impl FnMut(Region)) {
    walk_regions(
        |addr, size, depth| {
            let mut info = [0u32; 21]; // vm_region_submap_info_64, packed(4): 84 bytes
            let mut cnt: u32 = 21;
            // SAFETY: `info` is VM_REGION_SUBMAP_INFO_COUNT_64 ints; the other out-params are valid for writes; the task port is this task's own.
            let kr = unsafe {
                mach::vm_region_recurse_64(
                    mach::mach_task_self_,
                    addr,
                    size,
                    depth,
                    info.as_mut_ptr() as *mut i32,
                    &mut cnt,
                )
            };
            // is_submap at offset 48, user_tag at offset 20
            (kr == 0).then(|| (info[12] != 0, info[5] & 255))
        },
        f,
    );
}

/// The loop of `walk`, over `region_at(addr, size, depth)`: the region at or after `addr` (the call updates the three), `Some((is_submap, user_tag))`, or `None` at the end of the map.
#[cfg_attr(not(target_vendor = "apple"), allow(dead_code))]
fn walk_regions(
    mut region_at: impl FnMut(&mut usize, &mut usize, &mut u32) -> Option<(bool, u32)>,
    mut f: impl FnMut(Region),
) {
    let (mut addr, mut size, mut depth) = (0usize, 0usize, 0u32);
    while let Some((is_submap, tag)) = region_at(&mut addr, &mut size, &mut depth) {
        if is_submap {
            depth += 1;
            continue;
        }
        f(Region {
            start: addr as u64,
            size: size as u64,
            tag,
        });
        // a region of size 0 would be asked for again forever, and one that ends at the top of the address space has nothing after it (review r3 §5.6)
        match addr.checked_add(size) {
            Some(next) if size > 0 => addr = next,
            _ => break,
        }
    }
}

#[cfg(not(target_vendor = "apple"))]
fn bounds() -> (u64, u64) {
    (0, 0)
}
#[cfg(not(target_vendor = "apple"))]
fn walk(_f: impl FnMut(Region)) {}

/// `gameapp_address_space`: the free address space now: the sum of the holes between regions and the largest one, in bytes. `None` off Apple platforms.
pub fn address_space() -> Option<(u64, u64)> {
    if !cfg!(target_vendor = "apple") {
        return None;
    }
    let (lo, hi) = bounds();
    let (mut prev, mut total, mut big) = (lo, 0u64, 0u64);
    walk(|r| {
        let e = r.start + r.size;
        if r.start > prev {
            let g = r.start - prev;
            total += g;
            big = big.max(g);
        }
        prev = prev.max(e);
    });
    if hi > prev {
        let g = hi - prev;
        total += g;
        big = big.max(g);
    }
    Some((total, big))
}

/// `as_census`: how full the address space is, the way the engine's crash handler measures it (`dm/host/memstat.m dm_vm_census`): bytes in regions, the largest free gaps, and the three largest
/// regions with their VM tag (31 is VM_MEMORY_GUARD, 0 untagged, 30 stacks, 21 IOKit). The line is the measurement trap 22 rests on.
pub fn census(when: &str) -> Option<String> {
    if !cfg!(target_vendor = "apple") {
        return None;
    }
    let (lo, hi) = bounds();
    let (mut used, mut prev, mut nreg) = (0u64, lo, 0u32);
    let (mut gap0, mut gap1, mut gap_at) = (0u64, 0u64, 0u64);
    let mut top: [Option<Region>; 3] = [None; 3];
    let mut note_gap = |g: u64, at: u64| {
        if g > gap0 {
            gap1 = gap0;
            gap0 = g;
            gap_at = at;
        } else if g > gap1 {
            gap1 = g;
        }
    };
    walk(|r| {
        if r.start > prev {
            note_gap(r.start - prev, prev);
        }
        prev = prev.max(r.start + r.size);
        used += r.size;
        nreg += 1;
        for k in 0..3 {
            if top[k].map(|t| r.size > t.size).unwrap_or(true) {
                for j in (k + 1..3).rev() {
                    top[j] = top[j - 1];
                }
                top[k] = Some(r);
                break;
            }
        }
    });
    if hi > prev {
        note_gap(hi - prev, prev);
    }
    let g = |v: u64| v as f64 / 1_073_741_824.0;
    let t = |k: usize| {
        top[k]
            .map(|r| format!("{:#x} {:.2} GB tag {}", r.start, g(r.size), r.tag))
            .unwrap_or_else(|| "0x0 0.00 GB tag -1".into())
    };
    Some(format!(
        "[gameapp] as-census {when}: {:.2} GB in {nreg} regions between {lo:#x} and {hi:#x} ({:.2} GB); free {:.2} GB at {gap_at:#x} then {:.2} GB; largest {}, {}, {}",
        g(used),
        g(hi - lo),
        g(gap0),
        g(gap1),
        t(0),
        t(1),
        t(2)
    ))
}

// ---- the reservation ------------------------------------------------------------------------------------------------------------------------

/// The block this launch holds for the boot (0 when it took none).
static EARLY: AtomicUsize = AtomicUsize::new(0);
static EARLY_SIZE: AtomicUsize = AtomicUsize::new(0);

pub fn early_block() -> Option<(usize, usize)> {
    match EARLY.load(Ordering::SeqCst) {
        0 => None,
        p => Some((p, EARLY_SIZE.load(Ordering::SeqCst))),
    }
}

/// How the block is sized, from the profile and the environment (pure: the part of `as_reserve_block` worth testing).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ReservePlan {
    /// the size the engine would ask for (or `DM_AS_SIZE`)
    pub want: usize,
    /// the least it accepts: the engine refuses an alias region under 256 MB
    pub floor: usize,
    /// the part of the block that is not alias region (256 MB front + heap + stacks)
    pub base_rest: usize,
    pub engine_alias: usize,
    /// the stack region the engine would use (DM_STACK_SIZE, else the profile's mem_stack)
    pub engine_stack: usize,
    /// DM_AS_SIZE forced the block size: take exactly that, no alias/stack shrinking
    pub forced: bool,
    /// no usable profile: sized as the 5 GB / 4.375 GB alias profile the phone-proven ones carry
    pub default_profile: bool,
}

pub fn plan_reserve(profile: &Path, env: &dyn Env) -> ReservePlan {
    let (mut reserve, mut alias) = (
        profile_hex(profile, "mem_reserve") as u64,
        profile_hex(profile, "mem_alias") as u64,
    );
    let mut default_profile = false;
    if reserve < 0x1000_0000 || alias < 0x1000_0000 || alias >= reserve {
        reserve = 0x1_4000_0000;
        alias = 0x1_1800_0000;
        default_profile = true;
    }
    // The engine reserves mem_reserve - mem_alias - mem_stack + stack + alias (hle_svc.c mem_init_once: the heap is what the profile leaves between the
    // 256 MB front and the stack region, and DM_STACK_SIZE / DM_ALIAS_SIZE replace those two regions), so with no overrides the block is mem_reserve itself.
    let engine_alias = env
        .get("DM_ALIAS_SIZE")
        .filter(|s| !s.is_empty())
        .and_then(|s| crate::util::parse_int0(&s))
        .map(|v| v as usize)
        .unwrap_or(alias as usize);
    let profile_stack = profile_hex(profile, "mem_stack");
    let profile_stack = if profile_stack >= 0x400_0000 && profile_stack < reserve as i128 {
        profile_stack as usize
    } else {
        0x1000_0000 // the profiles' usual 256 MB stack region
    };
    let engine_stack = env
        .get("DM_STACK_SIZE")
        .filter(|s| !s.is_empty())
        .and_then(|s| crate::util::parse_int0(&s))
        .map(|v| v as usize)
        .unwrap_or(profile_stack);
    let base_rest = (reserve - alias) as usize - profile_stack + engine_stack; // 256 MB front + heap + stacks
    let mut want = base_rest + engine_alias;
    let mut forced = false;
    if let Some(size) = env
        .get("DM_AS_SIZE")
        .filter(|s| !s.is_empty())
        .and_then(|s| crate::util::parse_int0(&s))
    {
        want = size as usize;
        forced = true;
    }
    ReservePlan {
        want,
        // the least the engine accepts: a 256 MB alias region and (when shrinking got that far) a 128 MB stack region; the heap is never shrunk
        floor: base_rest - engine_stack + engine_stack.min(0x800_0000) + 0x1000_0000,
        base_rest,
        engine_alias,
        engine_stack,
        forced,
        default_profile,
    }
}

/// The (alias, stack) sizes `reserve_block` tries, best first: the engine's own, then the alias region shrinking in 128 MB steps to its 256 MB floor,
/// then the same with the stack region at 128 MB. The heap is never shrunk. Pure, so the Everwarder-on-tvOS arithmetic is testable: profile reserve
/// 5 GiB / alias 1.25 GiB / stack 256 MB, a 3.96 GiB hole left after the framework's dlopen, lands on alias 256 MB + stack 128 MB = a 3.875 GiB block.
pub fn reserve_candidates(plan: &ReservePlan) -> Vec<(usize, usize)> {
    if plan.forced {
        return vec![(plan.engine_alias, plan.engine_stack)];
    }
    let mut stacks = vec![plan.engine_stack];
    if plan.engine_stack > 0x800_0000 {
        stacks.push(0x800_0000);
    }
    let mut out = Vec::new();
    for stack in stacks {
        let mut alias = plan.engine_alias;
        loop {
            out.push((alias, stack));
            if alias <= 0x1000_0000 {
                break;
            }
            alias = (alias - 0x800_0000).max(0x1000_0000);
        }
    }
    out
}

/// `as_reserve_block`: take the block (shrinking the alias region, then the stack region, in 128 MB steps down to `floor`), set `DM_AS_AT` (and
/// `DM_ALIAS_SIZE` / `DM_STACK_SIZE` when it landed short) in the real process environment and say what happened, with the census after. `say`
/// receives the `[gameapp] as-...` lines. Returns `(address, size)`.
pub fn reserve_block(profile: &Path, env: &dyn Env, say: &dyn Fn(&str)) -> Option<(usize, usize)> {
    let plan = plan_reserve(profile, env);
    let g = |v: usize| v as f64 / 1_073_741_824.0;
    if plan.default_profile {
        say(&format!(
            "[gameapp] as-reserve: no usable profile ({}): sizing the block as a 5 GB / 4.375 GB alias profile",
            profile.display()
        ));
    }
    let rest_no_stack = plan.base_rest - plan.engine_stack; // 256 MB front + heap
    let mut got: Option<(usize, usize, usize, usize)> = None; // address, size, alias, stack
    for (alias, stack) in reserve_candidates(&plan) {
        let size = if plan.forced {
            plan.want
        } else {
            rest_no_stack + stack + alias
        };
        // SAFETY: an anonymous PROT_NONE private mapping: no file, no access, costs address space only. The result is checked against MAP_FAILED.
        let p = unsafe {
            libc::mmap(
                std::ptr::null_mut(),
                size,
                libc::PROT_NONE,
                libc::MAP_PRIVATE | libc::MAP_ANON,
                -1,
                0,
            )
        };
        if p != libc::MAP_FAILED {
            got = Some((p as usize, size, alias, stack));
            break;
        }
        let errno = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
        say(&format!(
            "[gameapp] as-reserve: {:.2} GB refused (errno {errno}; alias {:.2} GB, stack {:.2} GB)",
            g(size),
            g(alias),
            g(stack)
        ));
    }
    let Some((addr, size, alias, stack)) = got else {
        say(&format!(
            "[gameapp] as-reserve: nothing fits, not even {:.2} GB -- the boot below will ask for its own block and fail the way the three runs of 2026-11-17 did",
            g(plan.floor)
        ));
        if let Some(c) = census("after the refused reservation") {
            say(&c);
        }
        return None;
    };
    EARLY.store(addr, Ordering::SeqCst);
    EARLY_SIZE.store(size, Ordering::SeqCst);
    let hex = format!("{addr:#x}");
    env.set("DM_AS_AT", &hex);
    say(&format!(
        "[gameapp] as-reserve: took {:.2} GB at {hex} for the guest ({}), DM_AS_AT set: the engine maps its block there with MAP_FIXED",
        g(size),
        if size == plan.want {
            "the profile's block"
        } else {
            "less than the profile's block"
        }
    ));
    if !plan.forced && alias != plan.engine_alias {
        let hexa = format!("{alias:#x}");
        env.set("DM_ALIAS_SIZE", &hexa);
        say(&format!(
            "[gameapp] as-reserve: the alias region follows at {:.2} GB instead of {:.2} GB (DM_ALIAS_SIZE {hexa}); the guest mapped 2.01 GB of it before its first frames on the simulator",
            g(alias),
            g(plan.engine_alias)
        ));
    }
    if !plan.forced && stack != plan.engine_stack {
        let hexs = format!("{stack:#x}");
        env.set("DM_STACK_SIZE", &hexs);
        say(&format!(
            "[gameapp] as-reserve: the stack region follows at {:.2} GB instead of {:.2} GB (DM_STACK_SIZE {hexs}): the hole left after the framework's dlopen fits nothing larger (a TV's 6 GB hole less the framework's 2.04 GB span)",
            g(stack),
            g(plan.engine_stack)
        ));
    }
    if let Some(c) = census("after the reservation") {
        say(&c);
    }
    Some((addr, size))
}

/// The fixed 256 MB in front of the heap region (`hle_svc.c` mem_init_once's partition).
pub const FRONT: u64 = 0x1000_0000;
/// The heap region is never rebalanced below this: a game that sets a heap still gets a real one, and the heap check can grow it next boot.
pub const HEAP_FLOOR: u64 = 0x4000_0000;
/// The stack region a rebalanced profile takes (the floor `reserve_candidates` already shrinks to).
pub const STACK_FLOOR: u64 = 0x800_0000;

/// How a profile's block is rebalanced to the hole left after the framework's dlopen, pure: `(reserve, alias, stack)` for the profile file, or
/// `None` to leave the profile alone. The block is the hole less the framework's segment span, rounded down to the 128 MB steps the reserve
/// shrinks in; the heap region gives way to [`HEAP_FLOOR`] and the stack region to [`STACK_FLOOR`], the rest is alias region. `None` when the
/// profile's block already fits beside the framework, when its heap region is already at the floor (nothing to give), or when the alias region
/// would not grow (the old shrink order is then at least as good). Everwarder on a TV: reserve 5 GiB / alias 1.25 GiB / stack 256 MB, a 6 GiB
/// hole and a 0x82918000 framework span give a 3.875 GiB block with a 2.5 GiB alias region and a 1 GiB heap region.
pub fn rebalance(reserve: u64, alias: u64, stack: u64, hole: u64, framework_span: u64) -> Option<(u64, u64, u64)> {
    rebalance_learned(reserve, alias, stack, hole, framework_span, None, 0)
}

/// [`rebalance`] with what the last boot proved the game needs. The two ways a game uses the block fight over the same 3.875 GiB:
/// Unity (Everwarder) maps gigabytes of alias region and leaves the presized heap untouched, while a heap-setting game (Mario Tennis
/// Aces, 0.3.23 TV log) dies at `nninitStartup` with `SetHeapSize OOM: req 0xc9400000 > cap 0x40000000` when the heap region gave
/// way to the alias region. `heap_need` is that request from the previous guest log: when present and above the floor, the heap
/// region keeps it (rounded up to the 128 MB steps, never above the profile's own heap) and the alias region takes what is left,
/// down to its 256 MB floor. Without it the alias-priority layout stands.
pub fn rebalance_learned(
    reserve: u64,
    alias: u64,
    stack: u64,
    hole: u64,
    framework_span: u64,
    heap_need: Option<u64>,
    alias_abort: u8,
) -> Option<(u64, u64, u64)> {
    if reserve == 0 || alias == 0 || alias >= reserve || stack >= reserve {
        return None;
    }
    let heap = reserve.checked_sub(FRONT.checked_add(stack)?.checked_add(alias)?)?;
    let fit = hole.checked_sub(framework_span)? & !(STACK_FLOOR - 1);
    if fit >= reserve {
        return None; // the profile's block fits beside the framework: nothing to rebalance
    }
    let stack = stack.min(STACK_FLOOR);
    if let Some(need) = heap_need.filter(|n| *n > HEAP_FLOOR) {
        let heap_new = need
            .checked_add(STACK_FLOOR - 1)?
            & !(STACK_FLOOR - 1);
        let heap_new = heap_new.min(heap);
        let alias_new = fit.checked_sub(FRONT + stack + heap_new)?;
        if alias_new >= 0x1000_0000 {
            return Some((fit, alias_new, stack));
        }
        // even the alias floor does not fit beside the proven heap: alias floor, heap takes the rest (the most either can get)
        let alias_new = 0x1000_0000;
        let heap_max = fit.checked_sub(FRONT + stack + alias_new)?;
        if heap_max > HEAP_FLOOR {
            return Some((fit, alias_new, stack));
        }
        return None;
    }
    if alias_abort >= 2 && alias > 0x1000_0000 {
        // MotoGP23 again (TV 2026-12-14, 0.3.35): the heap-priority partition
        // (alias 1.25 GiB / heap 2.25 GiB) got further -- music started -- then
        // crashed while loading. Both extremes have now failed: the game maps
        // more alias than the profile sized and sets a heap bigger than the
        // alias-priority floor. Split what is left evenly (1.75 / 1.75 GiB
        // here) and stay there (stage 3: the balanced layout itself aborted,
        // there is no fourth partition to learn, do not oscillate back).
        let avail = fit.checked_sub(FRONT + stack)?;
        let alias_new = (avail / 2) & !(STACK_FLOOR - 1);
        if alias_new > alias && avail - alias_new > HEAP_FLOOR {
            return Some((fit, alias_new, stack));
        }
    }
    if alias_abort == 1 && alias > 0x1000_0000 {
        // MotoGP23 (UE, TV 2026-12-14): alias-priority 2.50 GiB / heap 1.00 GiB mapped 2.00 GiB of
        // alias then the game aborted while loading, footprint ~1 GiB (not jetsam). The profile
        // sized alias 1.25 GiB / heap 3.25 GiB; the block cannot hold both, so after a proven
        // abort keep the profile's alias and give the rest to the heap (2.25 GiB here). 0.3.34
        // also gave this partition from the first boot to every game whose survey says it sets
        // a heap: too broad -- a <1 GB game (Super Impossible Road) then flash-crashed while
        // loading, where the alias-priority layout had worked. The survey alone no longer
        // triggers it; only a learned abort does (a profile that already floored the alias
        // region and sized a large heap still keeps that heap, below).
        let heap_new = fit.checked_sub(FRONT + stack + alias)?;
        if heap_new > HEAP_FLOOR {
            return Some((fit, alias, stack));
        }
    }
    if heap <= HEAP_FLOOR {
        return None;
    }
    if alias <= 0x1000_0000 {
        // The profile already put the alias region at its floor and sized the heap region for the game (a heap-setting game
        // with no virtual-address memory, Snowboarding the Next Phase on Apple TV 2026-12-13: reserve 4 GiB / alias 256 MB /
        // heap 3.25 GiB). Trading that heap for a 2.5 GiB alias region nobody asked for killed the first boot at
        // SetHeapSize; the second boot only worked because the learned heap need above undid it. Keep the alias region
        // where the profile put it and give the rest of the block to the heap, from the first boot.
        let heap_new = fit.checked_sub(FRONT + stack + alias)?;
        return (heap_new > HEAP_FLOOR).then_some((fit, alias, stack));
    }
    let alias_new = fit.checked_sub(FRONT + stack + HEAP_FLOOR)?;
    (alias_new > alias).then_some((fit, alias_new, stack))
}

/// The heap size the previous boot proved this game asks for: the last `SetHeapSize OOM: req 0x...` in the guest log's tail.
pub fn learned_heap_need(guest_log: &Path) -> Option<u64> {
    let bytes = std::fs::read(guest_log).ok()?;
    let tail = &bytes[bytes.len().saturating_sub(2 << 20)..];
    let marker = b"SetHeapSize OOM: req 0x";
    let at = tail.windows(marker.len()).rposition(|w| w == marker)?;
    let hex: String = tail[at + marker.len()..]
        .iter()
        .take_while(|b| b.is_ascii_hexdigit())
        .map(|b| *b as char)
        .collect();
    u64::from_str_radix(&hex, 16).ok()
}

/// Which partition the previous boot proved wrong, from the guest log tail:
/// 1 = aborted under the alias-priority layout (alias region grown past the
/// profile's, high-water at or past 1.5 GiB), 2 = crashed under the
/// heap-priority layout (profile alias kept), 3 = crashed under the balanced
/// layout (alias ~= heap). 0 = no proven crash. The layout is read back from
/// the boot's own `as-rebalance` line; without it, a high alias high-water
/// still proves stage 1. (MotoGP23 oscillated before this: the heap-priority
/// crash maps under 1.5 GiB of alias, so the old boolean read it as "no
/// abort" and the next boot reverted to alias-priority.)
pub fn learned_abort_stage(guest_log: &Path, profile_alias: u64) -> u8 {
    let Ok(bytes) = std::fs::read(guest_log) else { return 0 };
    let tail = &bytes[bytes.len().saturating_sub(2 << 20)..];
    let text = String::from_utf8_lossy(tail);
    if !text.contains("FATAL game aborted") && !text.contains("CRASH sig=") {
        return 0;
    }
    let gb = |line: &str, key: &str| -> Option<f64> {
        let at = line.find(key)? + key.len();
        line[at..].split_whitespace().next()?.parse().ok()
    };
    if let Some(line) = text.lines().rev().find(|l| l.contains("as-rebalance:")) {
        if let (Some(a), Some(h)) = (gb(line, "alias "), gb(line, "heap ")) {
            let profile_gb = profile_alias as f64 / 1_073_741_824.0;
            if (a - h).abs() <= 0.13 && a > profile_gb + 0.1 {
                return 3;
            }
            return if a > profile_gb + 0.1 { 1 } else { 2 };
        }
    }
    let high = text.match_indices("alias region mapped up to +").any(|(at, m)| {
        text[at + m.len()..].split_whitespace().next()
            .and_then(|v| v.parse::<f64>().ok()).is_some_and(|v| v >= 1.5)
    });
    if high { 1 } else { 0 }
}

/// The address-space span a Mach-O image will occupy when dyld maps it: the highest segment end less the lowest segment start (the framework's
/// 2.04 GiB, mostly the empty range below the host's high __DATA_CONST/__DATA). `None` when the file is not a thin 64-bit Mach-O we can read.
pub fn framework_span(path: &Path) -> Option<u64> {
    use std::io::Read;
    let mut head = vec![0u8; 256 << 10];
    let n = std::fs::File::open(path).ok()?.read(&mut head).ok()?;
    head.truncate(n);
    let u32le = |at: usize| -> Option<u32> {
        head.get(at..at + 4)
            .map(|b| u32::from_le_bytes(b.try_into().unwrap()))
    };
    let u64le = |at: usize| -> Option<u64> {
        head.get(at..at + 8)
            .map(|b| u64::from_le_bytes(b.try_into().unwrap()))
    };
    if u32le(0)? != 0xfeed_facf {
        return None; // MH_MAGIC_64, little-endian: the only shape the assembler writes
    }
    let ncmds = u32le(16)? as usize;
    let (mut lo, mut hi, mut at) = (u64::MAX, 0u64, 32usize); // mach_header_64 is 32 bytes
    for _ in 0..ncmds {
        let (cmd, size) = (u32le(at)?, u32le(at + 4)? as usize);
        if size < 8 {
            return None;
        }
        if cmd == 0x19 {
            // LC_SEGMENT_64: vmaddr at +24, vmsize at +32
            let (vmaddr, vmsize) = (u64le(at + 24)?, u64le(at + 32)?);
            if vmsize > 0 {
                lo = lo.min(vmaddr);
                hi = hi.max(vmaddr.checked_add(vmsize)?);
            }
        }
        at += size;
    }
    (hi > lo).then(|| hi - lo)
}

/// Rebalance the profile file itself to this launch's hole (see the module doc): before the dlopen, so the engine and `reserve_block` read the
/// same numbers. The original values ride in a `# as-rebalance orig ...` comment, so a second boot in a process whose profile was not rendered
/// again rebalances from the original profile, not from last boot's fit. Returns whether the profile was rewritten.
pub fn rebalance_profile(profile: &Path, framework: &Path, guest_log: Option<&Path>, say: &dyn Fn(&str)) -> bool {
    let Ok(text) = std::fs::read_to_string(profile) else {
        return false;
    };
    let orig = text.lines().find_map(|l| {
        let rest = l.strip_prefix("# as-rebalance orig ")?;
        let get = |k: &str| {
            rest.split_whitespace()
                .find_map(|t| t.strip_prefix(k))
                .and_then(|v| u64::from_str_radix(v.trim_start_matches("0x"), 16).ok())
        };
        Some((get("reserve=")?, get("alias=")?, get("stack=")?))
    });
    let (reserve, alias, stack) = orig.unwrap_or_else(|| {
        (
            profile_hex(profile, "mem_reserve").max(0) as u64,
            profile_hex(profile, "mem_alias").max(0) as u64,
            profile_hex(profile, "mem_stack").max(0) as u64,
        )
    });
    let stack = if stack >= 0x400_0000 { stack } else { 0x1000_0000 };
    let (Some((_, hole)), Some(span)) = (address_space(), framework_span(framework)) else {
        return false;
    };
    // the engine's block carries mem_alias_align's padding on top of the profile's reserve (memfit::guest_block): it comes out of the hole too
    let pad = (profile_hex(profile, "mem_alias_align") - 0x4000).max(0) as u64;
    let hole = hole.saturating_sub(pad);
    let heap_need = guest_log.and_then(learned_heap_need);
    // Heap-first partition only for a game that has already aborted under the alias-priority
    // layout (learned_alias_abort) or whose profile itself floored the alias region for a
    // large heap (rebalance_learned's alias-floor branch). A survey "sets a heap" alone is
    // not enough (0.3.34 regression: small games flash-crashed while loading).
    let alias_abort = guest_log.map_or(0, |log| learned_abort_stage(log, alias));
    let Some((fit, alias_new, stack_new)) = rebalance_learned(reserve, alias, stack, hole, span, heap_need, alias_abort) else {
        return false;
    };
    let heap_new = fit - FRONT - stack_new - alias_new;
    let mut out: Vec<String> = Vec::new();
    let mut done = std::collections::BTreeSet::new();
    for line in text.lines() {
        if line.starts_with("# as-rebalance orig ") {
            continue;
        }
        let key = line.split('\t').next().unwrap_or("").trim();
        let value = match key {
            "mem_reserve" => Some(fit),
            "mem_alias" => Some(alias_new),
            "mem_stack" => Some(stack_new),
            _ => None,
        };
        match value {
            Some(v) if !line.starts_with('#') => {
                out.push(format!("{key}\t{v:#x}"));
                done.insert(key.to_string());
            }
            _ => out.push(line.to_string()),
        }
    }
    for (key, v) in [
        ("mem_reserve", fit),
        ("mem_alias", alias_new),
        ("mem_stack", stack_new),
    ] {
        if !done.contains(key) {
            out.push(format!("{key}\t{v:#x}"));
        }
    }
    out.push(format!(
        "# as-rebalance orig reserve={reserve:#x} alias={alias:#x} stack={stack:#x}"
    ));
    if std::fs::write(profile, out.join("\n") + "\n").is_err() {
        say("[gameapp] as-rebalance: the profile could not be rewritten, the block will shrink the alias region as before");
        return false;
    }
    let g = |v: u64| v as f64 / 1_073_741_824.0;
    say(&format!(
        "[gameapp] as-rebalance: the profile's {:.2} GB block cannot fit beside the framework's {:.2} GB span in this process's {:.2} GB hole (in either order), {}: block {:.2} GB, alias {:.2} GB instead of {:.2} GB, heap {:.2} GB, stack {:.2} GB",
        g(reserve), g(span), g(hole),
        if heap_need.is_some_and(|n| n > HEAP_FLOOR) { "the last boot proved the game sets a heap that size, so the alias region gives way" } else if alias_abort >= 2 && alias > 0x1000_0000 { "both extreme layouts crashed, so alias and heap split the block evenly" } else if alias_abort == 1 && alias > 0x1000_0000 { "the last boot aborted under the alias-priority layout, so the profile alias stands and the heap takes the rest" } else if alias <= 0x1000_0000 { "the profile already floored the alias region and sized the heap, so the heap keeps the rest" } else { "so the heap region gives way" },
        g(fit), g(alias_new), g(alias), g(heap_new), g(stack_new)
    ));
    true
}

/// `gameapp_as_reserve`'s decision, before anything is taken: does this launch reserve now, later (right after the dlopen), or never?
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReserveWhen {
    /// nothing to boot: leave the address space alone
    Never,
    /// the ceiling is 5 GiB or more: the engine keeps the guest pool in sparse files; a 5 GB block would only take the room the framework needs to dlopen
    SkippedHighCeiling,
    /// below that ceiling the block is taken right after the dlopen
    AfterDlopen,
}

/// `may_boot`: a boot request is pending OR a framework is on disk (the screen offers "Boot again (no rebuild)" whenever the framework this build made is there, and a boot that ran to its
/// time limit has consumed its request); `ceiling`: `os_proc_available_memory()` in bytes (0 = none).
pub fn reserve_decision(may_boot: bool, ceiling: u64) -> ReserveWhen {
    if !may_boot {
        ReserveWhen::Never
    } else if ceiling >= 5 * (1 << 30) {
        ReserveWhen::SkippedHighCeiling
    } else {
        ReserveWhen::AfterDlopen
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::env::MapEnv;
    use crate::testutil::{TempDir, write};

    /// Review r3 §5.6: a region of size 0 (or one that ends at the top of the address space) ends the walk instead of asking for the same address forever.
    #[test]
    fn a_region_of_size_zero_or_at_the_top_ends_the_walk() {
        for (start, len) in [(0x1000usize, 0usize), (usize::MAX - 0xfff, 0x1000)] {
            let mut calls = 0;
            let mut seen = Vec::new();
            walk_regions(
                |addr, size, _depth| {
                    calls += 1;
                    assert!(
                        calls < 100,
                        "the walk does not end (asked {calls} times at {addr:#x})"
                    );
                    if *addr > start {
                        return None;
                    }
                    *addr = start;
                    *size = len;
                    Some((false, 7))
                },
                |r| seen.push((r.start, r.size)),
            );
            assert_eq!(seen, [(start as u64, len as u64)]);
        }
    }

    #[test]
    fn address_space_and_census_on_apple() {
        if !cfg!(target_vendor = "apple") {
            assert!(address_space().is_none());
            return;
        }
        let (free, largest) = address_space().unwrap();
        assert!(
            free >= largest && largest > 0,
            "free {free} largest {largest}"
        );
        let c = census("test").unwrap();
        assert!(
            c.starts_with("[gameapp] as-census test: ")
                && c.contains(" regions between ")
                && c.contains("tag "),
            "{c}"
        );
    }

    #[test]
    fn plan_uses_the_profile_or_the_phone_proven_default() {
        let d = TempDir::new("vmplan");
        let p = d.join("profile.tsv");
        let env = MapEnv::new();
        write(&p, "mem_reserve\t0x140000000\nmem_alias\t0x118000000\n");
        let plan = plan_reserve(&p, &env);
        assert_eq!(
            (plan.want, plan.floor, plan.base_rest, plan.default_profile),
            (0x1_4000_0000, 0x1800_0000 + 0x800_0000 + 0x1000_0000, 0x2800_0000, false)
        );
        write(&p, "nothing useful\n");
        let plan = plan_reserve(&p, &env);
        assert!(plan.default_profile && plan.want == 0x1_4000_0000);
        // an alias override moves the block: base + the override
        write(&p, "mem_reserve\t0x140000000\nmem_alias\t0x118000000\n");
        env.set("DM_ALIAS_SIZE", "0xc00000000");
        assert_eq!(plan_reserve(&p, &env).want, 0x2800_0000 + 0xc_0000_0000);
        env.set("DM_AS_SIZE", "0x30000000");
        assert_eq!(
            plan_reserve(&p, &env).want,
            0x3000_0000,
            "DM_AS_SIZE forces it"
        );
    }

    #[test]
    fn reserve_candidates_shrink_alias_then_stack_for_the_tv_hole() {
        // Everwarder's profile (reserve 5 GiB, alias 1.25 GiB, stack 256 MB) and the 3.96 GiB hole the 0.3.20 TV run had left after the dlopen:
        // the first candidate that fits it is alias 256 MB + stack 128 MB, a 3.875 GiB block; the heap (3.25 GiB) is untouched.
        let d = TempDir::new("vmcand");
        let p = d.join("profile.tsv");
        write(
            &p,
            "mem_reserve\t0x140000000\nmem_alias\t0x50000000\nmem_stack\t0x10000000\n",
        );
        let env = MapEnv::new();
        let plan = plan_reserve(&p, &env);
        assert_eq!(
            (plan.want, plan.engine_alias, plan.engine_stack),
            (0x1_4000_0000, 0x5000_0000, 0x1000_0000)
        );
        let rest = plan.base_rest - plan.engine_stack;
        let hole = 0xFD80_0000usize; // 3.96 GiB
        let fit = reserve_candidates(&plan)
            .into_iter()
            .find(|(alias, stack)| rest + stack + alias <= hole)
            .unwrap();
        assert_eq!(fit, (0x1000_0000, 0x800_0000));
        assert_eq!(rest + fit.1 + fit.0, 0xF800_0000); // 3.875 GiB
    }

    #[test]
    fn rebalance_gives_the_heap_to_the_alias_in_the_tv_hole() {
        // Everwarder on Apple TV (0.3.22 log): profile reserve 5 GiB / alias 1.25 GiB / stack 256 MB (heap 3.25 GiB), one 6 GiB hole,
        // framework span 0x82918000. The block that fits is 3.875 GiB; rebalanced it holds a 2.5 GiB alias region (the guest mapped 2.01 GiB
        // of it before its first frames on the simulator) beside a 1 GiB heap region, instead of a 256 MB alias region and ALLOC_FAULT.
        assert_eq!(
            rebalance(0x1_4000_0000, 0x5000_0000, 0x1000_0000, 0x1_8000_0000, 0x8291_8000),
            Some((0xf800_0000, 0xa000_0000, 0x800_0000))
        );
        // a hole the profile's block already fits beside the framework (an extended address space): untouched
        assert_eq!(
            rebalance(0x1_4000_0000, 0x5000_0000, 0x1000_0000, 64 << 30, 0x8291_8000),
            None
        );
        // a heap region already at the floor has nothing to give: the old shrink order stands
        assert_eq!(
            rebalance(0x1_4000_0000, 0x1180_0000, 0x1000_0000, 0x1_8000_0000, 0x8291_8000),
            None
        );
        // a hole so small the alias region would not grow: untouched
        assert_eq!(
            rebalance(0x1_4000_0000, 0x5000_0000, 0x1000_0000, 0xc000_0000, 0x8291_8000),
            None
        );
    }

    #[test]
    fn rebalance_learned_keeps_the_heap_a_game_proved_it_sets() {
        // Mario Tennis Aces on Apple TV (0.3.23 log): profile reserve 4.75 GiB / alias 1 GiB / stack 256 MB (heap 3.375 GiB), the
        // alias-priority rebalance left a 1 GiB heap region and the game died at nninitStartup: SetHeapSize OOM req 0xc9400000.
        // Learned, the heap region keeps 3.25 GiB and the alias region takes the 256 MB that is left.
        assert_eq!(
            rebalance_learned(0x1_3000_0000, 0x4000_0000, 0x1000_0000, 0x1_8000_0000, 0x8291_8000, Some(0xc940_0000), 0),
            Some((0xf800_0000, 0x1000_0000, 0x800_0000))
        );
        // no proven heap: the Everwarder alias-priority layout stands
        assert_eq!(
            rebalance_learned(0x1_4000_0000, 0x5000_0000, 0x1000_0000, 0x1_8000_0000, 0x8291_8000, None, 0),
            Some((0xf800_0000, 0xa000_0000, 0x800_0000))
        );
        // Snowboarding the Next Phase (Apple TV 2026-12-13): profile reserve 4 GiB / alias 256 MB (already at the floor) /
        // heap 3.25 GiB. No learned heap yet on the first boot: the alias region stays floored and the heap keeps 3.25 GiB,
        // instead of the alias-priority layout (alias 2.5 GiB / heap 1 GiB) that crashed that first boot.
        assert_eq!(
            rebalance_learned(0x1_0000_0000, 0x1000_0000, 0x1000_0000, 0x1_8000_0000, 0x8291_8000, None, 0),
            Some((0xf800_0000, 0x1000_0000, 0x800_0000))
        );
        // MotoGP23 (UE, TV 2026-12-14): profile alias 1.25 GiB / heap 3.25 GiB; alias-priority
        // (2.5/1.0) aborted loading after mapping 2.0 GiB of alias. Learned abort: profile alias
        // stands, heap takes the rest (2.25 GiB).
        assert_eq!(
            rebalance_learned(0x1_4000_0000, 0x5000_0000, 0x1000_0000, 0x1_8000_0000, 0x8291_8000, None, 1),
            Some((0xf800_0000, 0x5000_0000, 0x800_0000))
        );
        // MotoGP23 stage 2 (0.3.35): heap-priority (1.25/2.25) crashed after
        // the music started; both extremes failed, split evenly (1.75/1.75).
        assert_eq!(
            rebalance_learned(0x1_4000_0000, 0x5000_0000, 0x1000_0000, 0x1_8000_0000, 0x8291_8000, None, 2),
            Some((0xf800_0000, 0x7000_0000, 0x800_0000))
        );
        // a proven heap at or below the floor changes nothing
        assert_eq!(
            rebalance_learned(0x1_4000_0000, 0x5000_0000, 0x1000_0000, 0x1_8000_0000, 0x8291_8000, Some(0x2000_0000), 0),
            Some((0xf800_0000, 0xa000_0000, 0x800_0000))
        );
    }

    #[test]
    fn framework_span_reads_the_segment_extent() {
        let d = TempDir::new("vmspan");
        let p = d.join("DmGameProbe");
        // a thin arm64 Mach-O: __TEXT at 0 (93 MB), __DATA_CONST at 0x7ffc0000, __DATA at 0x80000000 (41 MB) -- the shipped host's layout
        let mut img = vec![0u8; 32 + 3 * 72];
        img[0..4].copy_from_slice(&0xfeed_facfu32.to_le_bytes());
        img[16..20].copy_from_slice(&3u32.to_le_bytes());
        for (i, (vmaddr, vmsize)) in [(0u64, 0x5d0_0000u64), (0x7ffc_0000, 0x1_4000), (0x8000_0000, 0x291_8000)]
            .iter()
            .enumerate()
        {
            let at = 32 + i * 72;
            img[at..at + 4].copy_from_slice(&0x19u32.to_le_bytes());
            img[at + 4..at + 8].copy_from_slice(&72u32.to_le_bytes());
            img[at + 24..at + 32].copy_from_slice(&vmaddr.to_le_bytes());
            img[at + 32..at + 40].copy_from_slice(&vmsize.to_le_bytes());
        }
        std::fs::write(&p, &img).unwrap();
        assert_eq!(framework_span(&p), Some(0x8291_8000));
        std::fs::write(&p, b"not a mach-o").unwrap();
        assert_eq!(framework_span(&p), None);
    }

    #[test]
    fn reserve_decision_follows_the_ceiling() {
        assert_eq!(reserve_decision(false, 0), ReserveWhen::Never);
        assert_eq!(
            reserve_decision(true, 6132 << 20),
            ReserveWhen::SkippedHighCeiling,
            "the 6132 MiB device run: the engine used sparse files"
        );
        assert_eq!(
            reserve_decision(true, 3364 << 20),
            ReserveWhen::AfterDlopen,
            "at 3364 MiB the block follows the dlopen (trap 25)"
        );
        assert_eq!(reserve_decision(true, 0), ReserveWhen::AfterDlopen);
    }

    #[test]
    fn reserve_takes_a_prot_none_block_and_tells_the_engine_where() {
        let d = TempDir::new("vmreserve");
        let p = d.join("profile.tsv");
        // a small profile so the test maps 640 MB of PROT_NONE address space (no memory is committed)
        write(&p, "mem_reserve\t0x40000000\nmem_alias\t0x30000000\n");
        let env = MapEnv::new();
        env.set("DM_AS_SIZE", "0x28000000");
        let lines = std::sync::Mutex::new(Vec::<String>::new());
        let say = |s: &str| lines.lock().unwrap().push(s.to_string());
        let (addr, size) = reserve_block(&p, &env, &say).unwrap();
        assert_eq!(size, 0x2800_0000);
        assert_eq!(env.get("DM_AS_AT").unwrap(), format!("{addr:#x}"));
        assert!(
            lines
                .lock()
                .unwrap()
                .iter()
                .any(|l| l.contains("took 0.62 GB") || l.contains("took 0.63 GB")),
            "{:?}",
            lines.lock().unwrap()
        );
        assert_eq!(early_block(), Some((addr, size)));
        // the block is address space only: it is released here so the test leaves the process as it found it
        // SAFETY: (addr, size) is the mapping reserve_block just made, unmapped exactly once.
        unsafe { libc::munmap(addr as *mut libc::c_void, size) };
    }
}

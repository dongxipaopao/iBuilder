//! What the exporter needs to know about a Mach-O file: is it one it must sign, and which entitlements does its
//! current signature carry.
use std::fs::{self, File};
use std::io::{self, Read};
use std::os::unix::fs::FileExt;
use std::path::Path;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    /// Not a Mach-O (or too short to be one).
    No,
    /// A thin 64-bit little-endian Mach-O (`MH_EXECUTE`, `MH_DYLIB`, `MH_BUNDLE`): what ibuilder-sign signs.
    Thin64 { filetype: u32 },
    /// A universal binary or a 32-bit image: the exporter refuses to ship one it cannot sign.
    Other,
}

pub fn kind(path: &Path) -> io::Result<Kind> {
    let mut f = File::open(path)?;
    let mut h = [0u8; 16];
    let n = f.read(&mut h)?;
    if n < 16 {
        return Ok(Kind::No);
    }
    let magic = u32::from_le_bytes(h[0..4].try_into().unwrap());
    Ok(match magic {
        0xFEED_FACF => {
            let ft = u32::from_le_bytes(h[12..16].try_into().unwrap());
            if matches!(ft, 2 | 6 | 8) {
                Kind::Thin64 { filetype: ft }
            } else {
                Kind::No
            }
        }
        0xBEBA_FECA | 0xCAFE_BABE | 0xFEED_FACE | 0xCEFA_EDFE | 0xBFBA_FECA | 0xCAFE_BABF => {
            Kind::Other
        }
        _ => Kind::No,
    })
}

/// `(offset, length)` of the arm64 slice of a universal (fat) Mach-O, or `None` when the file is not one, has no arm64 slice, or the slice
/// is not a thin 64-bit Mach-O. Big-endian header: `0xCAFEBABE`, the count, then 20 bytes per slice (cpu type, subtype, offset, size, align).
pub fn arm64_slice(path: &Path) -> Option<(u64, u64)> {
    const CPU_ARM64: u32 = 0x0100_000C;
    let f = File::open(path).ok()?;
    let md = f.metadata().ok()?;
    let mut h = [0u8; 8];
    f.read_exact_at(&mut h, 0).ok()?;
    if u32::from_be_bytes(h[0..4].try_into().ok()?) != 0xCAFE_BABE {
        return None;
    }
    let n = u32::from_be_bytes(h[4..8].try_into().ok()?) as usize;
    if n == 0 || n > 16 {
        return None;
    }
    for i in 0..n {
        let mut a = [0u8; 20];
        f.read_exact_at(&mut a, 8 + 20 * i as u64).ok()?;
        let be = |o: usize| u32::from_be_bytes(a[o..o + 4].try_into().unwrap());
        if be(0) == CPU_ARM64 {
            let (off, len) = (be(8) as u64, be(12) as u64);
            if off.checked_add(len)? > md.len() {
                return None;
            }
            let mut m = [0u8; 4];
            f.read_exact_at(&mut m, off).ok()?;
            return (u32::from_le_bytes(m) == 0xFEED_FACF).then_some((off, len));
        }
    }
    None
}

/// Frameworks the iOS-built shell, host and game framework link that tvOS does not ship (MessageUI and
/// WebKit for certain; the rest absent or partial there). A strong load command naming one of them makes
/// dyld refuse the whole image on the TV (`Library not loaded: .../MessageUI`), so the tvOS retarget
/// weakens those loads: dyld then skips a missing one and loads a present one exactly as before, which is
/// why the list may err on the wide side. Core frameworks tvOS does ship (Foundation, UIKit, SwiftUI,
/// Metal, GameController, ...) are never listed.
const TVOS_ABSENT_FRAMEWORKS: [&str; 10] = [
    "MessageUI",
    "PhotosUI",
    "_PhotosUI_SwiftUI",
    "AppIntents",
    "WebKit",
    "CoreHaptics",
    "Photos",
    "MetalFX",
    // The host links these two; tvOS ships neither in usable form (no motion sensors, no
    // screen recording), so a strong load would refuse the game framework when it is dlopened.
    "CoreMotion",
    "ReplayKit",
];

/// iOS-only C symbols the engine host uses unconditionally on its boot path, which tvOS
/// does not ship at all: a weak import binds them to zero there and the first use jumps to
/// address 0 (functions) or dereferences a null pointer (data). `_sigaltstack` is the host's
/// crash-handler setup (`crash_install`, called from `host_preload` at the very start of
/// `dm_host_probe_boot`; tvOS has no sigaltstack, which is why a tvOS-native host build
/// compiles that call out) -- the Everwarder Play crash of 0.3.19, dead at
/// `play-probe-boot-enter` before any guest line. `_os_proc_available_memory`
/// is the host's memory-pressure / prewarm watermark (iOS-only jetsam API).
/// `_kCFURLVolumeAvailableCapacityForImportantUsageKey` is a data symbol, not a function:
/// the host's `guest_file_free_important` (dm/host/hle_svc.c) passes it to
/// `CFURLCopyResourcePropertyForKey` unguarded, first from `guest_file_init` right after the
/// sparse guest files are mapped -- the Everwarder Play crash of 0.3.21 (SIGSEGV addr=0 in
/// `guest_file_free_important`, called from `mem_init_once` after `nnosInitialize`, footprint
/// 0.02 GB: the 3.88 GB reservation and the file mapping had both succeeded). tvOS does not
/// ship the important-usage key (the shell's own copy of this query already guards it,
/// `sys::free_bytes_important`); the shell stub is a CFString naming the plain
/// available-capacity key tvOS does answer, so the host reads the volume's free space and
/// its `f_bavail` fallbacks keep working. The host's other `k*` constant imports
/// (kCAAlignmentCenter, kCGColorSpaceSRGB, the kCV/kCM/kCF basics) all exist on tvOS.
///
/// The player shell defines forwarding stubs for exactly these names
/// (`app/gameapp_shim_rust.c`, exported with `-exported_symbol`): on iOS the stub forwards to
/// the real libSystem function, on tvOS it answers ENOSYS / a fixed headroom. Weakening alone
/// cannot reach the stub -- a two-level import only ever looks in its named library -- so the
/// retarget below rewrites these imports' library ordinal to
/// `BIND_SPECIAL_DYLIB_MAIN_EXECUTABLE` (-1, 0xFF in the 8-bit field), which makes dyld bind
/// them from the main executable: the shell's stub. This is the export-side equivalent of the
/// compile-time stub a tvOS-native engine build carries, until that build exists
/// (docs/tvos-native-engine.md). Keep this list and the shell's stubs in lockstep: a name
/// listed here without a shell stub binds to zero again (weak), a stub without a listing is
/// simply never bound from the host.
const TVOS_STUB_SYMBOLS: [&str; 3] = [
    "_sigaltstack",
    "_os_proc_available_memory",
    "_kCFURLVolumeAvailableCapacityForImportantUsageKey",
];

/// The NUL-terminated name at `off` in a symbol string pool, if it parses as UTF-8.
fn pool_name(pool: &[u8], off: usize) -> Option<&str> {
    let raw = pool.get(off..)?;
    let end = raw.iter().position(|&b| b == 0)?;
    std::str::from_utf8(&raw[..end]).ok()
}

/// Whether a dylib install name names one of `TVOS_ABSENT_FRAMEWORKS`, matched on the whole framework
/// name (`/<Name>.framework/` inside the path, or `/<Name>` at its end) so a same-prefix neighbour
/// (`Photos` vs `PhotosUI`, a hypothetical `MessageUIHelper`) is never caught by accident.
fn tvos_absent_framework(install_name: &str) -> bool {
    TVOS_ABSENT_FRAMEWORKS.iter().any(|name| {
        install_name == *name
            || install_name
                .strip_suffix(name)
                .is_some_and(|head| head.ends_with('/'))
            || install_name.contains(&format!("/{name}.framework/"))
    })
}

/// Whether an install name names a library the OS ships, as opposed to one bundled in the package
/// (`@rpath/...`, `@executable_path/...`). Only the OS libraries differ between iOS and tvOS, so
/// only their imports are weakened below; a bundled library is shipped exactly as built, and a
/// missing symbol there is a real defect that should keep failing loudly.
fn system_library(install_name: &str) -> bool {
    install_name.starts_with("/System/Library/") || install_name.starts_with("/usr/lib/")
}

/// Whether dyld library ordinal `ordinal` (1-based, in load-command order) names a system library.
/// The special ordinals (0 = self, negative = main executable / flat / weak lookup) never do.
fn ordinal_is_system(libraries: &[bool], ordinal: i64) -> bool {
    ordinal >= 1 && libraries.get(ordinal as usize - 1) == Some(&true)
}

/// Reads one ULEB128 at `*pos`, advancing it; `None` on truncation or overflow.
fn read_uleb(bytes: &[u8], pos: &mut usize) -> Option<u64> {
    let mut value: u64 = 0;
    let mut shift = 0;
    loop {
        let byte = *bytes.get(*pos)?;
        *pos += 1;
        if shift == 63 && byte > 1 {
            return None;
        }
        value |= ((byte & 0x7F) as u64) << shift;
        if byte & 0x80 == 0 {
            return Some(value);
        }
        shift += 7;
        if shift >= 64 {
            return None;
        }
    }
}

/// Reads one SLEB128 at `*pos`, advancing it; only its length matters here.
fn skip_sleb(bytes: &[u8], pos: &mut usize) -> Option<()> {
    loop {
        let byte = *bytes.get(*pos)?;
        *pos += 1;
        if byte & 0x80 == 0 {
            return Some(());
        }
    }
}

/// Weakens every system-library import in one dyld bind opcode stream (bind, lazy bind or weak
/// bind), in place: the `BIND_SYMBOL_FLAGS_WEAK_IMPORT` bit of each
/// `BIND_OPCODE_SET_SYMBOL_TRAILING_FLAGS_IMM` whose current library ordinal is a system library.
/// The stream is walked fully first and only patched when it parses end to end, so a malformed
/// stream is left byte-identical rather than half-patched.
fn weaken_bind_stream(bytes: &mut [u8], libraries: &[bool]) -> bool {
    const BIND_SYMBOL_FLAGS_WEAK_IMPORT: u8 = 0x1;
    let mut patch_at: Vec<usize> = Vec::new();
    let mut ordinal: i64 = 0;
    let mut pos = 0usize;
    while pos < bytes.len() {
        let at = pos;
        let byte = bytes[pos];
        pos += 1;
        let (opcode, imm) = (byte & 0xF0, byte & 0x0F);
        let ok = match opcode {
            0x00 => true, // DONE (also the zero padding after it)
            0x10 => {
                ordinal = imm as i64;
                true
            }
            0x20 => match read_uleb(bytes, &mut pos) {
                Some(v) => {
                    ordinal = v as i64;
                    true
                }
                None => false,
            },
            // SET_DYLIB_SPECIAL_IMM: the immediate is a sign-extended 4-bit special ordinal
            0x30 => {
                ordinal = if imm & 0x8 != 0 {
                    imm as i64 - 16
                } else {
                    imm as i64
                };
                true
            }
            0x40 => {
                // SET_SYMBOL_TRAILING_FLAGS_IMM, then the NUL-terminated symbol name
                if ordinal_is_system(libraries, ordinal) && imm & BIND_SYMBOL_FLAGS_WEAK_IMPORT == 0
                {
                    patch_at.push(at);
                }
                match bytes[pos..].iter().position(|&b| b == 0) {
                    Some(end) => {
                        pos += end + 1;
                        true
                    }
                    None => false,
                }
            }
            0x50 | 0x90 | 0xB0 => true, // SET_TYPE_IMM, DO_BIND, DO_BIND_ADD_ADDR_IMM_SCALED
            0x60 => skip_sleb(bytes, &mut pos).is_some(),
            0x70 | 0x80 | 0xA0 => read_uleb(bytes, &mut pos).is_some(),
            0xC0 => read_uleb(bytes, &mut pos).is_some() && read_uleb(bytes, &mut pos).is_some(),
            // THREADED: sub-opcode 0 carries a ULEB table size, sub-opcode 1 (apply) carries nothing
            0xD0 => imm != 0 || read_uleb(bytes, &mut pos).is_some(),
            _ => false,
        };
        if !ok {
            return false;
        }
    }
    let changed = !patch_at.is_empty();
    for at in patch_at {
        bytes[at] |= BIND_SYMBOL_FLAGS_WEAK_IMPORT;
    }
    changed
}

/// Retargets a staged thin 64-bit Mach-O copy to the tvOS platform, in place: the `platform` of its
/// `LC_BUILD_VERSION` goes from iOS (2) to tvOS (3); a binary that only carries the legacy
/// `LC_VERSION_MIN_IPHONEOS` gets that command renamed to `LC_VERSION_MIN_TVOS` (same 16 bytes, so the
/// rewrite is in place too). The minimum-OS value is left alone (an iOS 17.0 reads as tvOS 17.0, which
/// every supported Apple TV runs past). Strong load commands (`LC_LOAD_DYLIB`, and likewise
/// `LC_REEXPORT_DYLIB` / `LC_LOAD_UPWARD_DYLIB`, whose strong form fails the same way) naming a
/// framework tvOS does not ship become `LC_LOAD_WEAK_DYLIB`: a re-export of an absent framework cannot
/// be honoured on the TV either way, and weakening at least lets the image load.
///
/// Weakening the load is not enough on its own: frameworks tvOS does ship still lack individual
/// iOS-only symbols (Foundation's `URLResourceValues.volumeAvailableCapacityForImportantUsage`,
/// UIKit's `UIActivityViewController` / `UIDocumentPickerViewController` / `UIPasteboard` /
/// feedback generators, SwiftUI's `fileImporter` / `photosPicker`, ...), and one strong import of
/// such a symbol makes dyld refuse the whole image (`Symbol not found: ... Expected in:
/// .../Foundation`) even though the framework itself is present. Which symbols those are cannot be
/// enumerated reliably from the iOS side, so the invariant is uniform instead: every import whose
/// library is a system library becomes a weak import — in the chained-fixups import table, in the
/// dyld bind/lazy/weak opcode streams, and in the symbol table (`N_WEAK_REF`) — while imports from
/// bundled libraries (`@rpath/...`) stay strong. A weak import of a symbol tvOS does provide binds
/// exactly as before; a missing one binds to zero instead of aborting the load, so iOS-only code
/// paths fail only if actually taken on the TV, not at launch. The exception is
/// `TVOS_STUB_SYMBOLS`: iOS-only symbols the host uses unconditionally while booting, where a
/// zero bind is a jump to address 0 or a null dereference -- those imports are rebound to the
/// main executable, whose shell carries stubs for them. Returns whether any byte changed.
/// Anything that is not a well-formed thin 64-bit Mach-O — or whose load commands do not parse — is
/// left untouched: the exporter only stages thin arm64 images, and a malformed one fails at signing,
/// not here. A malformed import region (symbol table, opcode stream, chained fixups) is likewise
/// left alone without failing the rest of the retarget.
pub fn retarget_tvos(path: &Path) -> io::Result<bool> {
    const LC_BUILD_VERSION: u32 = 0x32;
    const LC_VERSION_MIN_IPHONEOS: u32 = 0x25;
    const LC_VERSION_MIN_TVOS: u32 = 0x2F;
    const LC_LOAD_DYLIB: u32 = 0xC;
    const LC_LOAD_WEAK_DYLIB: u32 = 0x8000_0018;
    const LC_REEXPORT_DYLIB: u32 = 0x8000_001F;
    const LC_LAZY_LOAD_DYLIB: u32 = 0x20;
    const LC_LOAD_UPWARD_DYLIB: u32 = 0x8000_0023;
    const LC_LOADFV_DYLIB: u32 = 0x8000_0026;
    const LC_SYMTAB: u32 = 0x2;
    const LC_DYLD_INFO: u32 = 0x22;
    const LC_DYLD_INFO_ONLY: u32 = 0x8000_0022;
    const LC_DYLD_CHAINED_FIXUPS: u32 = 0x8000_0034;
    const PLATFORM_IOS: u32 = 2;
    const PLATFORM_TVOS: u32 = 3;
    let f = fs::OpenOptions::new().read(true).write(true).open(path)?;
    let len = f.metadata()?.len();
    let mut h = [0u8; 32];
    if len < 32 || f.read_exact_at(&mut h, 0).is_err() {
        return Ok(false);
    }
    if u32::from_le_bytes(h[0..4].try_into().unwrap()) != 0xFEED_FACF {
        return Ok(false);
    }
    let ncmds = u32::from_le_bytes(h[16..20].try_into().unwrap()) as usize;
    let sizeofcmds = u32::from_le_bytes(h[20..24].try_into().unwrap()) as usize;
    if sizeofcmds == 0 || sizeofcmds > 8 << 20 || 32 + sizeofcmds as u64 > len {
        return Ok(false);
    }
    let mut cmds = vec![0u8; sizeofcmds];
    f.read_exact_at(&mut cmds, 32)?;
    let word = |b: &[u8], off: usize| -> Option<u32> {
        b.get(off..off + 4)
            .map(|s| u32::from_le_bytes(s.try_into().unwrap()))
    };
    let mut changed = false;
    let mut has_build_version = false;
    let mut min_iphoneos: Option<usize> = None;
    // one entry per dylib load command, in ordinal order: whether that library is a system one
    let mut libraries: Vec<bool> = Vec::new();
    let mut symtab: Option<(u32, u32, u32, u32)> = None; // (symoff, nsyms, stroff, strsize)
    let mut dyld_info: Option<[u32; 10]> = None;
    let mut chained: Option<(u32, u32)> = None; // (dataoff, datasize)
    let mut off = 0usize;
    for _ in 0..ncmds {
        let (Some(cmd), Some(size)) = (word(&cmds, off), word(&cmds, off + 4)) else {
            return Ok(false);
        };
        let size = size as usize;
        if size < 8 || off + size > sizeofcmds {
            return Ok(false);
        }
        match cmd {
            LC_BUILD_VERSION if size >= 24 => {
                has_build_version = true;
                if word(&cmds, off + 8) == Some(PLATFORM_IOS) {
                    cmds[off + 8..off + 12].copy_from_slice(&PLATFORM_TVOS.to_le_bytes());
                    changed = true;
                }
            }
            LC_VERSION_MIN_IPHONEOS if size >= 16 && min_iphoneos.is_none() => {
                min_iphoneos = Some(off);
            }
            LC_LOAD_DYLIB | LC_LOAD_WEAK_DYLIB | LC_REEXPORT_DYLIB | LC_LAZY_LOAD_DYLIB
            | LC_LOAD_UPWARD_DYLIB | LC_LOADFV_DYLIB
                if size >= 24 =>
            {
                // `dylib_command`: the install name sits at `name.offset` from the command's start,
                // NUL-terminated inside it. Every dylib load takes the next library ordinal,
                // whatever its flavour; a name that does not parse counts as non-system (its
                // imports stay strong) rather than failing the whole retarget.
                let name_at = word(&cmds, off + 8).map(|o| off + o as usize);
                let install_name = name_at.and_then(|at| {
                    let raw = cmds.get(at..off + size)?;
                    let end = raw.iter().position(|&b| b == 0)?;
                    std::str::from_utf8(&raw[..end]).ok()
                });
                libraries.push(install_name.is_some_and(system_library));
                if matches!(
                    cmd,
                    LC_LOAD_DYLIB | LC_REEXPORT_DYLIB | LC_LOAD_UPWARD_DYLIB
                ) && install_name.is_some_and(tvos_absent_framework)
                {
                    cmds[off..off + 4].copy_from_slice(&LC_LOAD_WEAK_DYLIB.to_le_bytes());
                    changed = true;
                }
            }
            LC_SYMTAB if size >= 24 => {
                if let (Some(symoff), Some(nsyms), Some(stroff), Some(strsize)) = (
                    word(&cmds, off + 8),
                    word(&cmds, off + 12),
                    word(&cmds, off + 16),
                    word(&cmds, off + 20),
                ) {
                    symtab = Some((symoff, nsyms, stroff, strsize));
                }
            }
            LC_DYLD_INFO | LC_DYLD_INFO_ONLY if size >= 48 => {
                let mut fields = [0u32; 10];
                let mut parsed = true;
                for (i, field) in fields.iter_mut().enumerate() {
                    match word(&cmds, off + 8 + 4 * i) {
                        Some(v) => *field = v,
                        None => parsed = false,
                    }
                }
                if parsed {
                    dyld_info = Some(fields);
                }
            }
            LC_DYLD_CHAINED_FIXUPS if size >= 16 => {
                if let (Some(dataoff), Some(datasize)) =
                    (word(&cmds, off + 8), word(&cmds, off + 12))
                {
                    chained = Some((dataoff, datasize));
                }
            }
            _ => {}
        }
        off += size;
    }
    if off != sizeofcmds {
        return Ok(false);
    }
    if !has_build_version && let Some(at) = min_iphoneos {
        cmds[at..at + 4].copy_from_slice(&LC_VERSION_MIN_TVOS.to_le_bytes());
        changed = true;
    }
    // Weaken the system-library imports themselves. Each region is patched in a buffer and only
    // written back when it parsed and actually changed; a region that does not parse is skipped.
    let read_region = |off: u64, size: u64| -> Option<Vec<u8>> {
        if size == 0 || size > 64 << 20 || off.checked_add(size)? > len {
            return None;
        }
        let mut buf = vec![0u8; size as usize];
        f.read_exact_at(&mut buf, off).ok()?;
        Some(buf)
    };
    let mut write_region = |off: u64, buf: &[u8]| -> io::Result<()> {
        f.write_all_at(buf, off)?;
        changed = true;
        Ok(())
    };
    // Chained fixups (what the shell and the host carry): the import table's weak-import bit.
    // `dyld_chained_import` (imports_format 1) is one word: lib ordinal in bits 0..8, the
    // weak-import flag in bit 8, the symbol-name offset above it. Other formats are left alone.
    if let Some((dataoff, datasize)) = chained
        && let Some(header) = read_region(dataoff as u64, 28.min(datasize as u64))
        && header.len() == 28
    {
        let field = |i: usize| word(&header, 4 * i).unwrap_or(0) as u64;
        let (imports_off, symbols_off, imports_count, imports_format) =
            (field(2), field(3), field(4), field(5));
        if imports_format == 1
            && imports_count > 0
            && imports_off
                .checked_add(imports_count * 4)
                .is_some_and(|end| end <= datasize as u64)
            && let Some(mut imports) = read_region(dataoff as u64 + imports_off, imports_count * 4)
        {
            // The import names, for the stub rebind below; a pool that does not parse
            // leaves every import to the plain weakening.
            let pool = if symbols_off < datasize as u64 {
                read_region(
                    dataoff as u64 + symbols_off,
                    datasize as u64 - symbols_off,
                )
            } else {
                None
            };
            let mut dirty = false;
            for entry in imports.as_chunks_mut::<4>().0 {
                let v = u32::from_le_bytes(*entry);
                let ordinal = (v & 0xFF) as i64;
                // A tvOS-absent boot-path symbol (`TVOS_STUB_SYMBOLS`): rebind it to the
                // main executable, where the shell's forwarding stub lives, instead of
                // weakening it to a zero bind in its (absent) system library. The name
                // offset above bit 9 is untouched; the weak bit stays set, so a shell
                // without the stub still loads and binds zero rather than refusing.
                let stub = pool.as_deref().is_some_and(|pool| {
                    pool_name(pool, (v >> 9) as usize)
                        .is_some_and(|name| TVOS_STUB_SYMBOLS.contains(&name))
                });
                if stub && ordinal_is_system(&libraries, ordinal) {
                    *entry = ((v & !0x1FF) | 0x100 | 0xFF).to_le_bytes();
                    dirty = true;
                } else if v & 0x100 == 0 && ordinal_is_system(&libraries, ordinal) {
                    *entry = (v | 0x100).to_le_bytes();
                    dirty = true;
                }
            }
            if dirty {
                write_region(dataoff as u64 + imports_off, &imports)?;
            }
        }
    }
    // Dyld bind opcode streams (what the bundled frameworks carry): bind, weak bind, lazy bind.
    if let Some(fields) = dyld_info {
        for (off, size) in [
            (fields[2], fields[3]),
            (fields[4], fields[5]),
            (fields[6], fields[7]),
        ] {
            if let Some(mut stream) = read_region(off as u64, size as u64)
                && weaken_bind_stream(&mut stream, &libraries)
            {
                write_region(off as u64, &stream)?;
            }
        }
    }
    // The symbol table: `N_WEAK_REF` on undefined externs from a system library, so lazy/stub
    // binding through the indirect symbol table agrees with the fixups above. A common symbol
    // (undefined with a nonzero value) is a tentative definition, not an import: left alone, as
    // are stab debug entries.
    if let Some((symoff, nsyms, stroff, strsize)) = symtab
        && let Some(mut table) = read_region(symoff as u64, nsyms as u64 * 16)
    {
        const N_STAB: u8 = 0xE0;
        const N_TYPE: u8 = 0x0E;
        const N_EXT: u8 = 0x01;
        const N_WEAK_REF: u16 = 0x0040;
        // The string table, for the stub rebind; absent, every entry keeps to weakening.
        let strings = read_region(stroff as u64, strsize as u64);
        let mut dirty = false;
        for entry in table.as_chunks_mut::<16>().0 {
            let n_type = entry[4];
            let n_desc = u16::from_le_bytes(entry[6..8].try_into().unwrap());
            let n_value = u64::from_le_bytes(entry[8..16].try_into().unwrap());
            if n_type & N_STAB != 0
                || n_type & N_TYPE != 0
                || n_type & N_EXT == 0
                || n_value != 0
                || !ordinal_is_system(&libraries, (n_desc >> 8) as i64)
            {
                continue;
            }
            // A tvOS-absent boot-path symbol: its ordinal becomes the main executable
            // (0xFF = -1 in the n_desc high byte), agreeing with the chained-fixups
            // rebind above, so lazy/stub binding finds the shell's stub too.
            let n_strx = u32::from_le_bytes(entry[0..4].try_into().unwrap()) as usize;
            let stub = strings.as_deref().is_some_and(|strings| {
                pool_name(strings, n_strx)
                    .is_some_and(|name| TVOS_STUB_SYMBOLS.contains(&name))
            });
            if stub {
                let rebound = (n_desc & 0x00FF) | N_WEAK_REF | 0xFF00;
                if rebound != n_desc {
                    entry[6..8].copy_from_slice(&rebound.to_le_bytes());
                    dirty = true;
                }
            } else if n_desc & N_WEAK_REF == 0 {
                entry[6..8].copy_from_slice(&(n_desc | N_WEAK_REF).to_le_bytes());
                dirty = true;
            }
        }
        if dirty {
            write_region(symoff as u64, &table)?;
        }
    }
    if changed {
        f.write_all_at(&cmds, 32)?;
    }
    Ok(changed)
}

/// The XML entitlements of the signature a thin Mach-O carries now (`None`: unsigned, or no entitlements blob).
pub fn entitlements_of(path: &Path) -> Option<Vec<u8>> {
    let f = File::open(path).ok()?;
    let mut h = [0u8; 32];
    f.read_exact_at(&mut h, 0).ok()?;
    if u32::from_le_bytes(h[0..4].try_into().ok()?) != 0xFEED_FACF {
        return None;
    }
    let ncmds = u32::from_le_bytes(h[16..20].try_into().ok()?) as usize;
    let sizeofcmds = u32::from_le_bytes(h[20..24].try_into().ok()?) as usize;
    if sizeofcmds > 8 << 20 {
        return None;
    }
    let mut cmds = vec![0u8; sizeofcmds];
    f.read_exact_at(&mut cmds, 32).ok()?;
    let mut off = 0usize;
    let (mut dataoff, mut datasize) = (0u64, 0u64);
    for _ in 0..ncmds {
        let cmd = u32::from_le_bytes(cmds.get(off..off + 4)?.try_into().ok()?);
        let size = u32::from_le_bytes(cmds.get(off + 4..off + 8)?.try_into().ok()?) as usize;
        if size < 8 {
            return None;
        }
        if cmd == 0x1D {
            dataoff = u32::from_le_bytes(cmds.get(off + 8..off + 12)?.try_into().ok()?) as u64;
            datasize = u32::from_le_bytes(cmds.get(off + 12..off + 16)?.try_into().ok()?) as u64;
        }
        off += size;
    }
    if !(20..=64 << 20).contains(&datasize) {
        return None;
    }
    let mut blob = vec![0u8; datasize as usize];
    f.read_exact_at(&mut blob, dataoff).ok()?;
    let be = |o: usize| {
        blob.get(o..o + 4)
            .map(|b| u32::from_be_bytes(b.try_into().unwrap()))
    };
    if be(0)? != 0xFADE_0CC0 {
        return None;
    }
    let count = be(8)? as usize;
    for i in 0..count.min(16) {
        if be(12 + 8 * i)? == 5 {
            let at = be(16 + 8 * i)? as usize;
            if be(at)? != 0xFADE_7171 {
                return None;
            }
            let len = be(at + 4)? as usize;
            return blob.get(at + 8..at + len).map(<[u8]>::to_vec);
        }
    }
    None
}

/// Post-retarget check, run on every staged Mach-O of a tvOS export before signing: the image
/// must claim the tvOS platform (`LC_BUILD_VERSION` platform 3, or the legacy
/// `LC_VERSION_MIN_TVOS`) and must not strongly load a framework tvOS does not ship. Anything
/// else is an export error with a reason, never a package that installs and then dies on the TV.
pub fn verify_tvos(path: &Path) -> io::Result<()> {
    const LC_BUILD_VERSION: u32 = 0x32;
    const LC_VERSION_MIN_TVOS: u32 = 0x2F;
    const LC_LOAD_DYLIB: u32 = 0xC;
    const LC_REEXPORT_DYLIB: u32 = 0x8000_001F;
    const LC_LOAD_UPWARD_DYLIB: u32 = 0x8000_0023;
    let bad = |why: &str| {
        Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("{}: {why}", path.display()),
        ))
    };
    let f = fs::File::open(path)?;
    let len = f.metadata()?.len();
    let mut h = [0u8; 32];
    if len < 32 || f.read_exact_at(&mut h, 0).is_err() {
        return bad("not a thin 64-bit Mach-O");
    }
    if u32::from_le_bytes(h[0..4].try_into().unwrap()) != 0xFEED_FACF {
        return bad("not a thin 64-bit Mach-O");
    }
    let ncmds = u32::from_le_bytes(h[16..20].try_into().unwrap()) as usize;
    let sizeofcmds = u32::from_le_bytes(h[20..24].try_into().unwrap()) as usize;
    if sizeofcmds == 0 || sizeofcmds > 8 << 20 || 32 + sizeofcmds as u64 > len {
        return bad("load commands do not parse");
    }
    let mut cmds = vec![0u8; sizeofcmds];
    f.read_exact_at(&mut cmds, 32)?;
    let word = |off: usize| -> Option<u32> {
        cmds.get(off..off + 4)
            .map(|b| u32::from_le_bytes(b.try_into().unwrap()))
    };
    let mut platform_tvos = false;
    let mut off = 0usize;
    for _ in 0..ncmds {
        let (Some(cmd), Some(size)) = (word(off), word(off + 4)) else {
            return bad("load commands do not parse");
        };
        let size = size as usize;
        if size < 8 || off + size > sizeofcmds {
            return bad("load commands do not parse");
        }
        match cmd {
            LC_BUILD_VERSION if size >= 24 => {
                if word(off + 8) == Some(3) {
                    platform_tvos = true;
                } else {
                    return bad("LC_BUILD_VERSION platform is not tvOS (3)");
                }
            }
            LC_VERSION_MIN_TVOS => platform_tvos = true,
            LC_LOAD_DYLIB | LC_REEXPORT_DYLIB | LC_LOAD_UPWARD_DYLIB if size >= 24 => {
                let name_at = word(off + 8).map(|o| off + o as usize);
                let install_name = name_at.and_then(|at| {
                    let raw = cmds.get(at..off + size)?;
                    let end = raw.iter().position(|&b| b == 0)?;
                    std::str::from_utf8(&raw[..end]).ok()
                });
                if install_name.is_some_and(tvos_absent_framework) {
                    return bad("strong load of a framework tvOS does not ship");
                }
            }
            _ => {}
        }
        off += size;
    }
    if !platform_tvos {
        return bad("no tvOS platform claim");
    }
    Ok(())
}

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
const TVOS_ABSENT_FRAMEWORKS: [&str; 8] = [
    "MessageUI",
    "PhotosUI",
    "_PhotosUI_SwiftUI",
    "AppIntents",
    "WebKit",
    "CoreHaptics",
    "Photos",
    "MetalFX",
];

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

/// Retargets a staged thin 64-bit Mach-O copy to the tvOS platform, in place: the `platform` of its
/// `LC_BUILD_VERSION` goes from iOS (2) to tvOS (3); a binary that only carries the legacy
/// `LC_VERSION_MIN_IPHONEOS` gets that command renamed to `LC_VERSION_MIN_TVOS` (same 16 bytes, so the
/// rewrite is in place too). The minimum-OS value is left alone (an iOS 17.0 reads as tvOS 17.0, which
/// every supported Apple TV runs past). Strong load commands (`LC_LOAD_DYLIB`, and likewise
/// `LC_REEXPORT_DYLIB` / `LC_LOAD_UPWARD_DYLIB`, whose strong form fails the same way) naming a
/// framework tvOS does not ship become `LC_LOAD_WEAK_DYLIB`: a re-export of an absent framework cannot
/// be honoured on the TV either way, and weakening at least lets the image load. Returns whether any
/// byte changed. Anything that is not a well-formed thin 64-bit Mach-O — or whose load commands do not
/// parse — is left untouched: the exporter only stages thin arm64 images, and a malformed one fails at
/// signing, not here.
pub fn retarget_tvos(path: &Path) -> io::Result<bool> {
    const LC_BUILD_VERSION: u32 = 0x32;
    const LC_VERSION_MIN_IPHONEOS: u32 = 0x25;
    const LC_VERSION_MIN_TVOS: u32 = 0x2F;
    const LC_LOAD_DYLIB: u32 = 0xC;
    const LC_LOAD_WEAK_DYLIB: u32 = 0x8000_0018;
    const LC_REEXPORT_DYLIB: u32 = 0x8000_001F;
    const LC_LOAD_UPWARD_DYLIB: u32 = 0x8000_0023;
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
            LC_LOAD_DYLIB | LC_REEXPORT_DYLIB | LC_LOAD_UPWARD_DYLIB if size >= 24 => {
                // `dylib_command`: the install name sits at `name.offset` from the command's start,
                // NUL-terminated inside it. A name that does not parse is left strong rather than
                // failing the whole retarget.
                let name_at = word(&cmds, off + 8).map(|o| off + o as usize);
                let install_name = name_at.and_then(|at| {
                    let raw = cmds.get(at..off + size)?;
                    let end = raw.iter().position(|&b| b == 0)?;
                    std::str::from_utf8(&raw[..end]).ok()
                });
                if install_name.is_some_and(tvos_absent_framework) {
                    cmds[off..off + 4].copy_from_slice(&LC_LOAD_WEAK_DYLIB.to_le_bytes());
                    changed = true;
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
    if changed {
        f.write_all_at(&cmds, 32)?;
    }
    Ok(changed)
}

/// Restores a staged main-executable copy that a container host converted to a dylib, in place:
/// `MH_DYLIB` (6) becomes `MH_EXECUTE` (2) again and `MH_PIE` is set, as Xcode builds every app
/// executable. LiveContainer loads a guest app by rewriting its main executable's filetype to
/// `MH_DYLIB` so it can `dlopen` it; when iBuilder itself runs inside LiveContainer, the bundle it
/// exports from carries that converted copy, and an IPA shipping it is refused by installd and by
/// the TV installers alike (`filetype != MH_EXECUTE`). The conversion leaves `LC_MAIN`, the
/// segments and `__PAGEZERO` in place (the host still needs the entry point), so the filetype word
/// — and the `MH_PIE` bit, in case the host cleared it — is all there is to put back. An
/// `LC_ID_DYLIB` the host inserted is left alone: dyld ignores it in a main executable, and
/// removing it would mean rewriting the load-command table. Only ever called on the app's own
/// executable (`Role::Main`): framework and loose dylibs keep their type. Returns whether any byte
/// changed; anything that is not a thin 64-bit Mach-O, or already an executable, is left untouched.
pub fn restore_main_executable(path: &Path) -> io::Result<bool> {
    const MH_EXECUTE: u32 = 2;
    const MH_DYLIB: u32 = 6;
    const MH_PIE: u32 = 0x0020_0000;
    let f = fs::OpenOptions::new().read(true).write(true).open(path)?;
    let mut h = [0u8; 32];
    if f.metadata()?.len() < 32 || f.read_exact_at(&mut h, 0).is_err() {
        return Ok(false);
    }
    if u32::from_le_bytes(h[0..4].try_into().unwrap()) != 0xFEED_FACF {
        return Ok(false);
    }
    if u32::from_le_bytes(h[12..16].try_into().unwrap()) != MH_DYLIB {
        return Ok(false);
    }
    h[12..16].copy_from_slice(&MH_EXECUTE.to_le_bytes());
    let flags = u32::from_le_bytes(h[24..28].try_into().unwrap()) | MH_PIE;
    h[24..28].copy_from_slice(&flags.to_le_bytes());
    f.write_all_at(&h[12..28], 12)?;
    Ok(true)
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

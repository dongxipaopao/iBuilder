//! The tvOS export (« pour Apple TV »): the player claims the TV platform, its framework agrees, the manifest says
//! `platform tvos` and the IPA is named `<Name>-tvOS.ipa` — a standard tvOS package. The default export stays iOS.
mod common;

use common::*;
use ibuilder_export::plist::Value;
use ibuilder_export::{Request, Romfs, Signing, export};

/// The host app's Info.plist with the iOS platform keys a real iPhone/iPad build carries (the shared fixture's has
/// none, so the transform would have nothing to replace and nothing to drop).
const HOST_INFO: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>HyperCore</string>
<key>CFBundleIdentifier</key><string>dev.ibuilder.app</string>
<key>CFBundleDisplayName</key><string>iBuilderNX</string>
<key>CFBundleName</key><string>iBuilderNX</string>
<key>CFBundleVersion</key><string>202611290000</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>MinimumOSVersion</key><string>17.0</string>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>UISupportedInterfaceOrientations</key><array><string>UIInterfaceOrientationPortrait</string></array>
<key>UISupportedInterfaceOrientations~ipad</key><array><string>UIInterfaceOrientationLandscapeLeft</string></array>
<key>UISupportedDevices</key><array><string>arm64</string></array>
</dict></plist>"#;

fn request(f: &Fixture, target_tvos: bool) -> Request<'_> {
    Request {
        app_bundle: &f.app,
        documents: &f.docs,
        out_dir: &f.out,
        title_id: TID,
        game_name: "Grizzy and the Lemmings - Crazy Party",
        shader_pack: &f.pack,
        romfs: Romfs::Reference,
        icons: vec![
            (
                "GameIcon60x60@2x.png".into(),
                vec![0x89, b'P', b'N', b'G', 1, 2, 3],
            ),
            (
                "GameIcon60x60@3x.png".into(),
                vec![0x89, b'P', b'N', b'G', 4, 5, 6],
            ),
            ("GameIconTV.png".into(), vec![0x89, b'P', b'N', b'G', 7]),
            ("GameIconTV@2x.png".into(), vec![0x89, b'P', b'N', b'G', 8]),
            ("TopShelf.png".into(), vec![0x89, b'P', b'N', b'G', 9]),
            ("TopShelfWide.png".into(), vec![0x89, b'P', b'N', b'G', 10]),
        ],
        keep_bridge: false,
        bundle_id: None,
        containers: vec!["games/Grizzy.nsp".into()],
        free_bytes: None,
        expected_framework_id: None,
        host_sha: None,
        host_label: None,
        include_shaders: true,
        include_romfs: true,
        entitlement_mask: None,
        aoc_full: Vec::new(),
        target_tvos,
    }
}

const APP: &str = "Payload/Grizzy and the Lemmings - Crazy Party.app/";

fn strings(v: &[&str]) -> Value {
    Value::Array(v.iter().map(|s| Value::String((*s).into())).collect())
}

#[test]
fn tvos_export_claims_the_tv_platform() {
    let f = fixture("tvos", "sparse");
    write(f.app.join("Info.plist"), HOST_INFO);
    // the host app localises its display name to « iBuilderNX »: it must not travel into a tvOS
    // export, or the TV home screen names the game iBuilderNX
    write(
        f.app.join("en.lproj/InfoPlist.strings"),
        "\"CFBundleDisplayName\" = \"iBuilderNX\";\n",
    );
    let rep = export(&request(&f, true), &Signing::Adhoc, &mut |_| {}, &|| false).unwrap();

    // the file is named for the TV; the .app inside keeps the game's name
    assert_eq!(
        rep.ipa,
        f.out.join("Grizzy and the Lemmings - Crazy Party-tvOS.ipa")
    );
    assert!(rep.ipa.is_file());
    let z = Zip::open(&rep.ipa);
    assert!(z.names().iter().any(|n| n.starts_with(APP)));

    // the player's Info.plist: the TV platform, the TV family, landscape only, no per-device lists
    let info = Value::parse(&z.read(&format!("{APP}Info.plist"))).unwrap();
    assert_eq!(
        info.get("CFBundleSupportedPlatforms"),
        Some(&strings(&["AppleTVOS"]))
    );
    assert_eq!(
        info.get("UIDeviceFamily"),
        Some(&Value::Array(vec![Value::Integer(3)]))
    );
    assert_eq!(
        info.get("UISupportedInterfaceOrientations"),
        Some(&strings(&[
            "UIInterfaceOrientationLandscapeLeft",
            "UIInterfaceOrientationLandscapeRight"
        ]))
    );
    // minimum OS aligns with the game framework's 26, and no iOS build stamps remain
    assert_eq!(
        info.get("MinimumOSVersion").and_then(Value::as_str),
        Some("26.0")
    );
    assert!(info.get("LSRequiresIPhoneOS").is_none());
    assert!(info.get("DTPlatformName").is_none());
    assert!(info.get("UISupportedInterfaceOrientations~ipad").is_none());
    assert!(info.get("UISupportedDevices").is_none());
    // and it is still this game's player
    assert_eq!(
        info.get("CFBundleIdentifier").unwrap().as_str(),
        Some("dev.ibuildernx.game.0100dfa027504000")
    );
    assert_eq!(info.get("IBExportedGame").unwrap().as_str(), Some(TID));

    // the framework's Info.plist claims the same platform as the player it travels in
    let fw = Value::parse(&z.read(&format!("{APP}Frameworks/DmGameProbe.framework/Info.plist")))
        .unwrap();
    assert_eq!(
        fw.get("CFBundleSupportedPlatforms"),
        Some(&strings(&["AppleTVOS"]))
    );
    assert_eq!(
        fw.get("UIDeviceFamily"),
        Some(&Value::Array(vec![Value::Integer(3)]))
    );

    // the name and icon the TV home screen reads: the game's, in the tvOS forms (the primary
    // icon is a string naming the 400x240 file, not the iOS dictionary)
    assert_eq!(
        info.get("CFBundleDisplayName").unwrap().as_str(),
        Some("Grizzy and the Lemmings - Crazy Party")
    );
    let icons = info.get("CFBundleIcons").unwrap();
    assert_eq!(
        icons.get("CFBundlePrimaryIcon").and_then(Value::as_str),
        Some("GameIconTV")
    );
    assert_eq!(
        info.get("TVTopShelfImage").and_then(Value::as_str),
        Some("TopShelf")
    );
    assert_eq!(
        info.get("TVTopShelfImageWide").and_then(Value::as_str),
        Some("TopShelfWide")
    );
    for f in [
        "GameIconTV.png",
        "GameIconTV@2x.png",
        "TopShelf.png",
        "TopShelfWide.png",
    ] {
        assert!(
            z.names().iter().any(|n| n == &format!("{APP}{f}")),
            "{f} missing from the tvOS export"
        );
    }
    assert!(
        !z.names()
            .iter()
            .any(|n| n.ends_with(".lproj/InfoPlist.strings")),
        "InfoPlist.strings travelled into the tvOS export"
    );

    // the manifest says which platform this package is
    let man = String::from_utf8(z.read(&format!("{APP}ExportedGame/manifest.tsv"))).unwrap();
    assert!(
        man.lines().any(|l| l == "platform\ttvos"),
        "manifest lacks platform\\ttvos:\n{man}"
    );
}

// ---- the Mach-O platform retarget (installd reads the binary, not the plist) --------------------------------

use ibuilder_export::macho::retarget_tvos;

const MINOS_17: u32 = 0x0011_0000;

fn p32(v: &mut Vec<u8>, x: u32) {
    v.extend_from_slice(&x.to_le_bytes());
}

/// A minimal thin arm64 Mach-O: the header and exactly the given load-command bytes.
fn thin_macho(cmds: &[u8], ncmds: u32) -> Vec<u8> {
    let mut f = Vec::new();
    p32(&mut f, 0xFEED_FACF);
    p32(&mut f, 0x0100_000C);
    p32(&mut f, 0);
    p32(&mut f, 2);
    p32(&mut f, ncmds);
    p32(&mut f, cmds.len() as u32);
    p32(&mut f, 0);
    p32(&mut f, 0);
    f.extend_from_slice(cmds);
    f
}

fn build_version(platform: u32) -> Vec<u8> {
    let mut c = Vec::new();
    for x in [0x32, 24, platform, MINOS_17, MINOS_17, 0] {
        p32(&mut c, x);
    }
    c
}

fn min_version(cmd: u32) -> Vec<u8> {
    let mut c = Vec::new();
    for x in [cmd, 16, MINOS_17, MINOS_17] {
        p32(&mut c, x);
    }
    c
}

fn retarget(name: &str, bytes: &[u8]) -> (bool, Vec<u8>) {
    let dir = tmp(name);
    let path = dir.join("bin");
    write(&path, bytes);
    let changed = retarget_tvos(&path).unwrap();
    (changed, std::fs::read(&path).unwrap())
}

#[test]
fn retarget_rewrites_build_version_platform() {
    let orig = thin_macho(&build_version(2), 1);
    let (changed, after) = retarget("retarget-bv", &orig);
    assert!(changed);
    // only the platform word (header 32 + cmd/cmdsize 8) moved; minos and everything else is intact
    let mut expect = orig.clone();
    expect[40..44].copy_from_slice(&3u32.to_le_bytes());
    assert_eq!(after, expect);
}

#[test]
fn retarget_converts_a_lone_min_iphoneos() {
    let orig = thin_macho(&min_version(0x25), 1);
    let (changed, after) = retarget("retarget-min", &orig);
    assert!(changed);
    let mut expect = orig.clone();
    expect[32..36].copy_from_slice(&0x2Fu32.to_le_bytes());
    assert_eq!(after, expect);
}

#[test]
fn retarget_prefers_build_version_over_min_version() {
    let mut cmds = build_version(2);
    cmds.extend_from_slice(&min_version(0x25));
    let orig = thin_macho(&cmds, 2);
    let (changed, after) = retarget("retarget-both", &orig);
    assert!(changed);
    // platform rewritten; the legacy command keeps its name when a build version exists
    let mut expect = orig.clone();
    expect[40..44].copy_from_slice(&3u32.to_le_bytes());
    assert_eq!(after, expect);
}

#[test]
fn retarget_leaves_everything_else_alone() {
    // already tvOS
    let orig = thin_macho(&build_version(3), 1);
    assert_eq!(retarget("retarget-already", &orig), (false, orig.clone()));
    // another platform entirely (macOS): not ours to rewrite
    let orig = thin_macho(&build_version(1), 1);
    assert_eq!(retarget("retarget-macos", &orig), (false, orig.clone()));
    // no platform command at all
    let mut uuid = Vec::new();
    for x in [0x1B, 24, 1, 2, 3, 4] {
        p32(&mut uuid, x);
    }
    let orig = thin_macho(&uuid, 1);
    assert_eq!(retarget("retarget-none", &orig), (false, orig.clone()));
    // not a Mach-O, and a truncated header: no panic, no change
    let orig = b"this is not a mach-o at all".to_vec();
    assert_eq!(retarget("retarget-junk", &orig), (false, orig.clone()));
    let orig = vec![0xCF, 0xFA];
    assert_eq!(retarget("retarget-short", &orig), (false, orig.clone()));
}

/// A `dylib_command` (`LC_LOAD_DYLIB` and kin) naming `install_name`, padded the way Xcode pads it.
fn load_dylib(cmd: u32, install_name: &str) -> Vec<u8> {
    let mut n = install_name.as_bytes().to_vec();
    n.push(0);
    while !n.len().is_multiple_of(8) {
        n.push(0);
    }
    let mut c = Vec::new();
    for x in [cmd, 24 + n.len() as u32, 24, 2, 0x10000, 0x10000] {
        p32(&mut c, x);
    }
    c.extend_from_slice(&n);
    c
}

/// The command words of a thin Mach-O, in order.
fn commands_of(bytes: &[u8]) -> Vec<u32> {
    let ncmds = u32::from_le_bytes(bytes[16..20].try_into().unwrap()) as usize;
    let mut off = 32usize;
    let mut out = Vec::new();
    for _ in 0..ncmds {
        out.push(u32::from_le_bytes(bytes[off..off + 4].try_into().unwrap()));
        off += u32::from_le_bytes(bytes[off + 4..off + 8].try_into().unwrap()) as usize;
    }
    out
}

const LC_LOAD_DYLIB: u32 = 0xC;
const LC_LOAD_WEAK_DYLIB: u32 = 0x8000_0018;

#[test]
fn retarget_weakens_frameworks_tvos_lacks() {
    // the shell's and the host's real offenders, plus the core frameworks that must stay strong
    let mut cmds = build_version(2);
    let mut ncmds = 1;
    for name in [
        "/System/Library/Frameworks/MessageUI.framework/MessageUI",
        "/System/Library/Frameworks/PhotosUI.framework/PhotosUI",
        "/System/Library/Frameworks/_PhotosUI_SwiftUI.framework/_PhotosUI_SwiftUI",
        "/System/Library/Frameworks/AppIntents.framework/AppIntents",
        "/System/Library/Frameworks/WebKit.framework/WebKit",
        "/System/Library/Frameworks/CoreHaptics.framework/CoreHaptics",
        "/System/Library/Frameworks/Photos.framework/Photos",
        "/System/Library/Frameworks/MetalFX.framework/MetalFX",
        "/System/Library/Frameworks/Foundation.framework/Foundation",
        "/System/Library/Frameworks/UIKit.framework/UIKit",
        "/System/Library/Frameworks/SwiftUI.framework/SwiftUI",
        "/System/Library/Frameworks/Metal.framework/Metal",
        // same-prefix neighbours of listed names are not the listed frameworks
        "/System/Library/Frameworks/MessageUIHelper.framework/MessageUIHelper",
        "@rpath/OpenSSL.framework/OpenSSL",
    ] {
        cmds.extend_from_slice(&load_dylib(LC_LOAD_DYLIB, name));
        ncmds += 1;
    }
    let orig = thin_macho(&cmds, ncmds);
    let (changed, after) = retarget("retarget-weak", &orig);
    assert!(changed);
    assert_eq!(platform_of(&after), Some(3));
    let want: Vec<u32> = std::iter::once(0x32)
        .chain(std::iter::repeat_n(LC_LOAD_WEAK_DYLIB, 8))
        .chain(std::iter::repeat_n(LC_LOAD_DYLIB, 6))
        .collect();
    assert_eq!(commands_of(&after), want);
}

#[test]
fn retarget_weakens_reexport_and_upward_loads_too() {
    let mut cmds = build_version(2);
    cmds.extend_from_slice(&load_dylib(
        0x8000_001F, // LC_REEXPORT_DYLIB
        "/System/Library/Frameworks/WebKit.framework/WebKit",
    ));
    cmds.extend_from_slice(&load_dylib(
        0x8000_0023, // LC_LOAD_UPWARD_DYLIB
        "/System/Library/Frameworks/MessageUI.framework/MessageUI",
    ));
    // an already-weak load and a lazy load are already safe on the TV: untouched
    cmds.extend_from_slice(&load_dylib(
        LC_LOAD_WEAK_DYLIB,
        "/System/Library/Frameworks/Photos.framework/Photos",
    ));
    cmds.extend_from_slice(&load_dylib(
        0x20, // LC_LAZY_LOAD_DYLIB
        "/System/Library/Frameworks/WebKit.framework/WebKit",
    ));
    let orig = thin_macho(&cmds, 5);
    let (changed, after) = retarget("retarget-weak-kin", &orig);
    assert!(changed);
    assert_eq!(
        commands_of(&after),
        vec![
            0x32,
            LC_LOAD_WEAK_DYLIB,
            LC_LOAD_WEAK_DYLIB,
            LC_LOAD_WEAK_DYLIB,
            0x20
        ]
    );
}

#[test]
fn retarget_weakening_alone_counts_as_a_change() {
    // already tvOS platform, but a strong MessageUI load still has to go weak (and be written back)
    let mut cmds = build_version(3);
    cmds.extend_from_slice(&load_dylib(
        LC_LOAD_DYLIB,
        "/System/Library/Frameworks/MessageUI.framework/MessageUI",
    ));
    let orig = thin_macho(&cmds, 2);
    let (changed, after) = retarget("retarget-weak-only", &orig);
    assert!(changed);
    assert_eq!(commands_of(&after), vec![0x32, LC_LOAD_WEAK_DYLIB]);
    // nothing to weaken and nothing to retarget: byte-identical, no write
    let mut cmds = build_version(3);
    cmds.extend_from_slice(&load_dylib(
        LC_LOAD_DYLIB,
        "/System/Library/Frameworks/Foundation.framework/Foundation",
    ));
    let orig = thin_macho(&cmds, 2);
    assert_eq!(retarget("retarget-weak-none", &orig), (false, orig.clone()));
}

/// A `linkedit_data_command` (`LC_DYLD_CHAINED_FIXUPS` and kin).
fn linkedit_data(cmd: u32, dataoff: u32, datasize: u32) -> Vec<u8> {
    let mut c = Vec::new();
    for x in [cmd, 16, dataoff, datasize] {
        p32(&mut c, x);
    }
    c
}

#[test]
fn retarget_weakens_system_imports_in_chained_fixups_and_symtab() {
    // two libraries: Foundation (system, ordinal 1) and a bundled OpenSSL (ordinal 2)
    let mut cmds = build_version(2);
    cmds.extend_from_slice(&load_dylib(
        LC_LOAD_DYLIB,
        "/System/Library/Frameworks/Foundation.framework/Foundation",
    ));
    cmds.extend_from_slice(&load_dylib(
        LC_LOAD_DYLIB,
        "@rpath/OpenSSL.framework/OpenSSL",
    ));
    // the chained-fixups blob and the symbol table sit right after the load commands; their
    // offsets are patched in once the command size is known
    let chained_at = 32 + cmds.len() + 16 + 24; // + the two commands appended below
    let imports: [u32; 4] = [
        1,         // Foundation, strong: must weaken
        2,         // bundled, strong: must stay
        253,       // weak lookup: already weak, untouched
        1 | 0x100, // Foundation, already weak: untouched
    ];
    let mut blob = Vec::new();
    for x in [0, 32, 28, 28 + 16, 4, 1, 0] {
        p32(&mut blob, x); // header: imports at +28, four of them, format 1
    }
    for x in imports {
        p32(&mut blob, x);
    }
    let symtab_at = chained_at + blob.len();
    let nlist = |n_type: u8, n_desc: u16, n_value: u64| {
        let mut e = Vec::new();
        p32(&mut e, 1);
        e.push(n_type);
        e.push(0);
        e.extend_from_slice(&n_desc.to_le_bytes());
        e.extend_from_slice(&n_value.to_le_bytes());
        e
    };
    let mut table = Vec::new();
    table.extend_from_slice(&nlist(0x01, 0x0100, 0)); // undef extern, Foundation: must weaken
    table.extend_from_slice(&nlist(0x01, 0x0200, 0)); // undef extern, bundled: must stay
    table.extend_from_slice(&nlist(0x01, 0x0140, 0)); // already N_WEAK_REF: untouched
    table.extend_from_slice(&nlist(0x01, 0x0100, 8)); // common symbol: a definition, untouched
    table.extend_from_slice(&nlist(0x0F, 0x0100, 0)); // defined extern: untouched
    cmds.extend_from_slice(&linkedit_data(
        0x8000_0034,
        chained_at as u32,
        blob.len() as u32,
    ));
    let mut symtab_cmd = Vec::new();
    for x in [0x2, 24, symtab_at as u32, 5, 0, 0] {
        p32(&mut symtab_cmd, x);
    }
    cmds.extend_from_slice(&symtab_cmd);
    let mut orig = thin_macho(&cmds, 5);
    orig.extend_from_slice(&blob);
    orig.extend_from_slice(&table);
    let (changed, after) = retarget("retarget-weak-imports", &orig);
    assert!(changed);
    assert_eq!(platform_of(&after), Some(3));
    let import_words: Vec<u32> = (0..4)
        .map(|i| {
            u32::from_le_bytes(
                after[chained_at + 28 + 4 * i..chained_at + 32 + 4 * i]
                    .try_into()
                    .unwrap(),
            )
        })
        .collect();
    assert_eq!(import_words, vec![1 | 0x100, 2, 253, 1 | 0x100]);
    let descs: Vec<u16> = (0..5)
        .map(|i| {
            u16::from_le_bytes(
                after[symtab_at + 16 * i + 6..symtab_at + 16 * i + 8]
                    .try_into()
                    .unwrap(),
            )
        })
        .collect();
    assert_eq!(descs, vec![0x0140, 0x0200, 0x0140, 0x0100, 0x0100]);
    // idempotent: a second pass changes nothing
    assert_eq!(retarget("retarget-weak-imports-2", &after), (false, after));
}

#[test]
fn retarget_rebinds_tvos_absent_boot_symbols_to_the_main_executable() {
    // System-library (ordinal 1) imports: the three tvOS-absent boot-path symbols the
    // shell stubs (`_sigaltstack`, `_os_proc_available_memory`, and the data symbol
    // `_kCFURLVolumeAvailableCapacityForImportantUsageKey`) and an ordinary one
    // (`_malloc`). The stubbed three must move to the main executable (ordinal 0xFF,
    // weak bit set) in both the chained-fixups imports and the symbol table;
    // `_malloc` only weakens.
    let mut cmds = build_version(2);
    cmds.extend_from_slice(&load_dylib(LC_LOAD_DYLIB, "/usr/lib/libSystem.B.dylib"));
    let chained_at = 32 + cmds.len() + 16 + 24; // + the two commands appended below
    let pool: &[u8] = b"\0_sigaltstack\0_os_proc_available_memory\0_kCFURLVolumeAvailableCapacityForImportantUsageKey\0_malloc\0";
    let off_sig = 1u32;
    let off_avail = off_sig + 13; // "_sigaltstack\0"
    let off_key = off_avail + 26; // "_os_proc_available_memory\0"
    let off_malloc = off_key + 51; // "_kCFURLVolumeAvailableCapacityForImportantUsageKey\0"
    let imports: [u32; 4] = [
        1 | (off_sig << 9),
        1 | (off_avail << 9),
        1 | (off_key << 9),
        1 | (off_malloc << 9),
    ];
    let mut blob = Vec::new();
    for x in [0, 32, 28, 28 + 16, 4, 1, 0] {
        p32(&mut blob, x); // header: imports at +28, symbols right after them
    }
    for x in imports {
        p32(&mut blob, x);
    }
    blob.extend_from_slice(pool);
    let symtab_at = chained_at + blob.len();
    let strings_at = symtab_at + 4 * 16;
    let nlist = |n_strx: u32| {
        let mut e = Vec::new();
        p32(&mut e, n_strx);
        e.push(0x01); // undefined extern
        e.push(0);
        e.extend_from_slice(&0x0100u16.to_le_bytes()); // ordinal 1
        e.extend_from_slice(&0u64.to_le_bytes());
        e
    };
    let mut table = Vec::new();
    table.extend_from_slice(&nlist(off_sig));
    table.extend_from_slice(&nlist(off_avail));
    table.extend_from_slice(&nlist(off_key));
    table.extend_from_slice(&nlist(off_malloc));
    cmds.extend_from_slice(&linkedit_data(
        0x8000_0034,
        chained_at as u32,
        blob.len() as u32,
    ));
    let mut symtab_cmd = Vec::new();
    for x in [
        0x2,
        24,
        symtab_at as u32,
        4,
        strings_at as u32,
        pool.len() as u32,
    ] {
        p32(&mut symtab_cmd, x);
    }
    cmds.extend_from_slice(&symtab_cmd);
    let mut orig = thin_macho(&cmds, 4);
    orig.extend_from_slice(&blob);
    orig.extend_from_slice(&table);
    orig.extend_from_slice(pool);
    let (changed, after) = retarget("retarget-stub-rebind", &orig);
    assert!(changed);
    let import_words: Vec<u32> = (0..4)
        .map(|i| {
            u32::from_le_bytes(
                after[chained_at + 28 + 4 * i..chained_at + 32 + 4 * i]
                    .try_into()
                    .unwrap(),
            )
        })
        .collect();
    assert_eq!(
        import_words,
        vec![
            0xFF | 0x100 | (off_sig << 9),
            0xFF | 0x100 | (off_avail << 9),
            0xFF | 0x100 | (off_key << 9),
            1 | 0x100 | (off_malloc << 9),
        ]
    );
    let descs: Vec<u16> = (0..4)
        .map(|i| {
            u16::from_le_bytes(
                after[symtab_at + 16 * i + 6..symtab_at + 16 * i + 8]
                    .try_into()
                    .unwrap(),
            )
        })
        .collect();
    assert_eq!(descs, vec![0xFF40, 0xFF40, 0xFF40, 0x0140]);
    // idempotent: a second pass changes nothing (0xFF is not a system ordinal)
    assert_eq!(retarget("retarget-stub-rebind-2", &after), (false, after));
}

#[test]
fn retarget_weakens_system_imports_in_bind_opcodes() {
    let mut cmds = build_version(2);
    cmds.extend_from_slice(&load_dylib(LC_LOAD_DYLIB, "/usr/lib/libSystem.B.dylib"));
    cmds.extend_from_slice(&load_dylib(
        LC_LOAD_DYLIB,
        "@rpath/OpenSSL.framework/OpenSSL",
    ));
    // bind stream: a system symbol, a bundled symbol, then a weak-lookup symbol
    let bind: &[u8] = &[
        0x11, // SET_DYLIB_ORDINAL_IMM 1 (system)
        0x40, b'_', b'a', 0, // SET_SYMBOL_TRAILING_FLAGS_IMM 0, "_a": must weaken
        0x51, 0x70, 0x00, 0x90, // type, segment+offset, DO_BIND
        0x12, // SET_DYLIB_ORDINAL_IMM 2 (bundled)
        0x40, b'_', b'b', 0, // "_b": must stay
        0x51, 0x70, 0x08, 0x90, //
        0x3D, // SET_DYLIB_SPECIAL_IMM -3 (weak lookup)
        0x40, b'_', b'c', 0, // "_c": already weak by lookup, untouched
        0x51, 0x70, 0x10, 0x90, //
        0x00, // DONE
    ];
    // lazy stream: ordinal set by ULEB, flags already carrying a non-weak bit that must survive
    let lazy: &[u8] = &[
        0x20, 0x01, // SET_DYLIB_ORDINAL_ULEB 1 (system)
        0x48, b'_', b'd', 0, // SET_SYMBOL_TRAILING_FLAGS_IMM 8, "_d": must gain the weak bit
        0x70, 0x00, 0x90, 0x00,
    ];
    let info_at = 32 + cmds.len() + 48;
    let mut info = Vec::new();
    for x in [
        0x8000_0022,
        48,
        0,
        0, // rebase
        info_at as u32,
        bind.len() as u32, // bind
        0,
        0, // weak bind
        (info_at + bind.len()) as u32,
        lazy.len() as u32, // lazy bind
        0,
        0, // export
    ] {
        p32(&mut info, x);
    }
    cmds.extend_from_slice(&info);
    let mut orig = thin_macho(&cmds, 4);
    orig.extend_from_slice(bind);
    orig.extend_from_slice(lazy);
    let (changed, after) = retarget("retarget-weak-bind", &orig);
    assert!(changed);
    let mut want = orig.clone();
    want[40..44].copy_from_slice(&3u32.to_le_bytes()); // platform
    want[info_at + 1] = 0x41; // "_a" gains BIND_SYMBOL_FLAGS_WEAK_IMPORT
    want[info_at + bind.len() + 2] = 0x49; // "_d" gains it, keeping its other flag bit
    assert_eq!(after, want);
}

#[test]
fn retarget_leaves_malformed_import_regions_alone() {
    // a chained-fixups header claiming an unknown imports format, a symbol table running past
    // the end of the file, and a bind stream that does not parse: none of them may fail or
    // corrupt the retarget, and the platform still moves
    let mut cmds = build_version(2);
    cmds.extend_from_slice(&load_dylib(
        LC_LOAD_DYLIB,
        "/System/Library/Frameworks/Foundation.framework/Foundation",
    ));
    let blob_at = 32 + cmds.len() + 16 + 24 + 48;
    let mut blob = Vec::new();
    for x in [0, 32, 28, 32, 1, 2, 0] {
        p32(&mut blob, x); // imports_format 2: not ours to patch
    }
    p32(&mut blob, 1);
    cmds.extend_from_slice(&linkedit_data(
        0x8000_0034,
        blob_at as u32,
        blob.len() as u32,
    ));
    let mut symtab_cmd = Vec::new();
    for x in [0x2, 24, blob_at as u32, 0xFFFF_FFFF, 0, 0] {
        p32(&mut symtab_cmd, x);
    }
    cmds.extend_from_slice(&symtab_cmd);
    let bind: &[u8] = &[0x11, 0x40, b'_', b'x']; // symbol name never NUL-terminated
    let mut info = Vec::new();
    for x in [
        0x8000_0022,
        48,
        0,
        0,
        (blob_at + blob.len()) as u32,
        bind.len() as u32,
        0,
        0,
        0,
        0,
        0,
        0,
    ] {
        p32(&mut info, x);
    }
    cmds.extend_from_slice(&info);
    let mut orig = thin_macho(&cmds, 5);
    orig.extend_from_slice(&blob);
    orig.extend_from_slice(bind);
    let (changed, after) = retarget("retarget-weak-malformed", &orig);
    assert!(changed); // the platform rewrite alone
    let mut want = orig.clone();
    want[40..44].copy_from_slice(&3u32.to_le_bytes());
    assert_eq!(after, want);
}

/// The platform a thin Mach-O's `LC_BUILD_VERSION` declares, if it carries one.
fn platform_of(bytes: &[u8]) -> Option<u32> {
    if bytes.len() < 32 || u32::from_le_bytes(bytes[0..4].try_into().unwrap()) != 0xFEED_FACF {
        return None;
    }
    let ncmds = u32::from_le_bytes(bytes[16..20].try_into().unwrap()) as usize;
    let mut off = 32usize;
    for _ in 0..ncmds {
        let cmd = u32::from_le_bytes(bytes[off..off + 4].try_into().unwrap());
        let size = u32::from_le_bytes(bytes[off + 4..off + 8].try_into().unwrap()) as usize;
        if cmd == 0x32 {
            return Some(u32::from_le_bytes(
                bytes[off + 8..off + 12].try_into().unwrap(),
            ));
        }
        off += size;
    }
    None
}

/// `common::macho` plus an `LC_BUILD_VERSION` for `platform`, in the layout the signer accepts: the
/// binaries as Xcode actually builds them, platform word included.
fn macho_bv(filetype: u32, id: Option<&str>, seed: u8, platform: u32) -> Vec<u8> {
    fn p64(v: &mut Vec<u8>, x: u64) {
        v.extend_from_slice(&x.to_le_bytes());
    }
    fn name16(s: &str) -> [u8; 16] {
        let mut b = [0u8; 16];
        b[..s.len()].copy_from_slice(s.as_bytes());
        b
    }
    let sect_off = 0x2000u32;
    let mut cmds: Vec<u8> = Vec::new();
    let mut ncmds = 0;
    for x in [0x32, 24, platform, MINOS_17, MINOS_17, 0] {
        p32(&mut cmds, x);
    }
    ncmds += 1;
    p32(&mut cmds, 0x19);
    p32(&mut cmds, 72 + 80);
    cmds.extend_from_slice(&name16("__TEXT"));
    for x in [0u64, 0x4000, 0, 0x2000] {
        p64(&mut cmds, x);
    }
    p32(&mut cmds, 5);
    p32(&mut cmds, 5);
    p32(&mut cmds, 1);
    p32(&mut cmds, 0);
    cmds.extend_from_slice(&name16("__text"));
    cmds.extend_from_slice(&name16("__TEXT"));
    p64(&mut cmds, 0x1000);
    p64(&mut cmds, 0x10);
    p32(&mut cmds, sect_off);
    for _ in 0..7 {
        p32(&mut cmds, 0);
    }
    ncmds += 1;
    p32(&mut cmds, 0x19);
    p32(&mut cmds, 72);
    cmds.extend_from_slice(&name16("__LINKEDIT"));
    for x in [0x4000u64, 0x4000, 0x2000, 0x100] {
        p64(&mut cmds, x);
    }
    for _ in 0..4 {
        p32(&mut cmds, 0);
    }
    ncmds += 1;
    if let Some(id) = id {
        let mut n = id.as_bytes().to_vec();
        n.push(0);
        while n.len() % 8 != 0 {
            n.push(0);
        }
        p32(&mut cmds, 0xD);
        p32(&mut cmds, 24 + n.len() as u32);
        p32(&mut cmds, 24);
        p32(&mut cmds, 0);
        p32(&mut cmds, 0x10000);
        p32(&mut cmds, 0x10000);
        cmds.extend_from_slice(&n);
        ncmds += 1;
    }
    let mut f = Vec::new();
    p32(&mut f, 0xFEED_FACF);
    p32(&mut f, 0x0100_000C);
    p32(&mut f, 0);
    p32(&mut f, filetype);
    p32(&mut f, ncmds);
    p32(&mut f, cmds.len() as u32);
    p32(&mut f, 0x0010_0085);
    p32(&mut f, 0);
    f.extend_from_slice(&cmds);
    f.resize(0x4100, 0);
    for (i, b) in f.iter_mut().enumerate().skip(sect_off as usize) {
        *b = (i * 7 + seed as usize) as u8;
    }
    f
}

/// The shell fixture, with every binary rebuilt the way Xcode builds it: iOS platform in the Mach-O.
fn platform_fixture(name: &str) -> Fixture {
    let f = fixture(name, "sparse");
    write(f.app.join("Info.plist"), HOST_INFO);
    write(f.app.join("HyperCore"), macho_bv(2, None, 1, 2));
    set_mode(f.app.join("HyperCore"), 0o755);
    write(
        f.app.join("host-prebuilt.dylib"),
        macho_bv(6, Some("host-prebuilt.dylib"), 2, 2),
    );
    write(
        f.app.join("Frameworks/OpenSSL.framework/OpenSSL"),
        macho_bv(6, Some("@rpath/OpenSSL.framework/OpenSSL"), 3, 2),
    );
    write(
        f.docs.join("DmGameProbe.framework/DmGameProbe"),
        macho_bv(6, Some("DmGameProbe"), 9, 2),
    );
    f
}

const BINARIES: [&str; 4] = [
    "HyperCore",
    "host-prebuilt.dylib",
    "Frameworks/OpenSSL.framework/OpenSSL",
    "Frameworks/DmGameProbe.framework/DmGameProbe",
];

#[test]
fn tvos_export_retargets_every_binary() {
    let f = platform_fixture("tvos-macho");
    let rep = export(&request(&f, true), &Signing::Adhoc, &mut |_| {}, &|| false).unwrap();
    let z = Zip::open(&rep.ipa);
    for name in BINARIES {
        let bytes = z.read(&format!("{APP}{name}"));
        assert_eq!(platform_of(&bytes), Some(3), "{name} still claims iOS");
    }
}

#[test]
fn ios_export_keeps_the_ios_platform() {
    let f = platform_fixture("tvos-macho-ios");
    let rep = export(&request(&f, false), &Signing::Adhoc, &mut |_| {}, &|| false).unwrap();
    let z = Zip::open(&rep.ipa);
    for name in BINARIES {
        let bytes = z.read(&format!("{APP}{name}"));
        assert_eq!(platform_of(&bytes), Some(2), "{name} was retargeted");
    }
}

#[test]
fn default_export_stays_ios() {
    let f = fixture("tvos-default", "sparse");
    write(f.app.join("Info.plist"), HOST_INFO);
    let rep = export(&request(&f, false), &Signing::Adhoc, &mut |_| {}, &|| false).unwrap();

    assert_eq!(
        rep.ipa,
        f.out.join("Grizzy and the Lemmings - Crazy Party.ipa")
    );
    let z = Zip::open(&rep.ipa);
    let info = Value::parse(&z.read(&format!("{APP}Info.plist"))).unwrap();
    assert_eq!(
        info.get("CFBundleSupportedPlatforms"),
        Some(&strings(&["iPhoneOS"]))
    );
    assert_eq!(
        info.get("UIDeviceFamily"),
        Some(&Value::Array(vec![Value::Integer(1), Value::Integer(2)]))
    );
    let fw = Value::parse(&z.read(&format!("{APP}Frameworks/DmGameProbe.framework/Info.plist")))
        .unwrap();
    assert_eq!(
        fw.get("CFBundleSupportedPlatforms"),
        Some(&strings(&["iPhoneOS"]))
    );
    let man = String::from_utf8(z.read(&format!("{APP}ExportedGame/manifest.tsv"))).unwrap();
    assert!(
        man.lines().any(|l| l == "platform\tios"),
        "manifest lacks platform\\tios:\n{man}"
    );
}

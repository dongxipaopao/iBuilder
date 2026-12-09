//! The IPA layout, both signing modes and the refusals, on a synthetic app and a synthetic built game.
mod common;

use common::*;
use ibuilder_export::plist::Value;
use ibuilder_export::{
    CodeSigner, Error, Request, Romfs, SignReport, SignTarget, Signing, export, macho, plan,
};
use sha2::{Digest, Sha256};
use std::cell::RefCell;
use std::fs;

fn request<'a>(f: &'a Fixture, romfs: Romfs) -> Request<'a> {
    Request {
        app_bundle: &f.app,
        documents: &f.docs,
        out_dir: &f.out,
        title_id: TID,
        game_name: "Grizzy and the Lemmings - Crazy Party",
        shader_pack: &f.pack,
        romfs,
        icons: vec![
            (
                "GameIcon60x60@2x.png".into(),
                vec![0x89, b'P', b'N', b'G', 1, 2, 3],
            ),
            (
                "GameIcon60x60@3x.png".into(),
                vec![0x89, b'P', b'N', b'G', 4, 5, 6],
            ),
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
        target_tvos: false,
    }
}

fn run(req: &Request<'_>, signing: &Signing<'_>) -> Result<ibuilder_export::Report, Error> {
    export(req, signing, &mut |_| {}, &|| false)
}

const APP: &str = "Payload/Grizzy and the Lemmings - Crazy Party.app/";

fn be32(d: &[u8], o: usize) -> u32 {
    u32::from_be_bytes(d[o..o + 4].try_into().unwrap())
}

/// (nSpecialSlots, identifier, the special slot hashes -1..-n as `[slot k] -> hash`) of an ad-hoc signed Mach-O
fn code_directory(macho: &[u8]) -> (u32, String, Vec<[u8; 32]>) {
    // LC_CODE_SIGNATURE
    let ncmds = u32::from_le_bytes(macho[16..20].try_into().unwrap());
    let mut off = 32usize;
    let (mut dataoff, mut _size) = (0usize, 0usize);
    for _ in 0..ncmds {
        let cmd = u32::from_le_bytes(macho[off..off + 4].try_into().unwrap());
        let sz = u32::from_le_bytes(macho[off + 4..off + 8].try_into().unwrap()) as usize;
        if cmd == 0x1D {
            dataoff = u32::from_le_bytes(macho[off + 8..off + 12].try_into().unwrap()) as usize;
            _size = u32::from_le_bytes(macho[off + 12..off + 16].try_into().unwrap()) as usize;
        }
        off += sz;
    }
    let blob = &macho[dataoff..];
    assert_eq!(be32(blob, 0), 0xFADE_0CC0);
    let n = be32(blob, 8) as usize;
    let cd_at = (0..n)
        .find(|i| be32(blob, 12 + 8 * i) == 0)
        .map(|i| be32(blob, 16 + 8 * i) as usize)
        .unwrap();
    let cd = &blob[cd_at..];
    assert_eq!(be32(cd, 0), 0xFADE_0C02);
    let n_special = be32(cd, 24);
    let ident_off = be32(cd, 20) as usize;
    let end = cd[ident_off..].iter().position(|&b| b == 0).unwrap();
    let ident = String::from_utf8(cd[ident_off..ident_off + end].to_vec()).unwrap();
    let hash_off = be32(cd, 16) as usize;
    let mut specials = vec![];
    for k in 1..=n_special as usize {
        let at = hash_off - k * 32;
        specials.push(cd[at..at + 32].try_into().unwrap());
    }
    (n_special, ident, specials)
}

#[test]
fn adhoc_reference_export_layout() {
    let f = fixture("adhoc-ref", "sparse");
    let rep = run(&request(&f, Romfs::Reference), &Signing::Adhoc).unwrap();
    assert_eq!(
        rep.ipa,
        f.out.join("Grizzy and the Lemmings - Crazy Party.ipa")
    );
    assert!(
        !f.out
            .join("Grizzy and the Lemmings - Crazy Party.ipa.part")
            .exists()
    );
    assert!(
        fs::read_dir(&f.out).unwrap().all(|e| !e
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(".export-")),
        "the scratch folder is gone"
    );
    let z = Zip::open(&rep.ipa);

    // Payload/ first, the .app folder next, the Info.plist before the rest of the app
    assert_eq!(z.names()[0], "Payload/");
    assert_eq!(z.names()[1], APP);
    assert_eq!(z.names()[2], format!("{APP}Info.plist"));
    for e in z.names() {
        assert!(e == "Payload/" || e.starts_with("Payload/"), "{e}");
    }

    // what must be there
    for n in [
        "Info.plist",
        "HyperCore",
        "host-prebuilt.dylib",
        "PkgInfo",
        "HyperBuild.plist",
        "dm/games/0100/game.tsv",
        "Frameworks/OpenSSL.framework/OpenSSL",
        "Frameworks/OpenSSL.framework/Info.plist",
        "Frameworks/DmGameProbe.framework/DmGameProbe",
        "Frameworks/DmGameProbe.framework/Info.plist",
        "GameIcon60x60@2x.png",
        "GameIcon60x60@3x.png",
        "_CodeSignature/CodeResources",
        "ExportedGame/manifest.tsv",
        "ExportedGame/documents/gameapp.framework",
        "ExportedGame/documents/profile.tsv",
        "ExportedGame/documents/profile-derived/0100DFA027504000/derived.tsv",
        "ExportedGame/documents/games/0100DFA027504000/name.txt",
        "ExportedGame/documents/games/0100DFA027504000/icon.jpg",
        "ExportedGame/extract/flat/main.patched.bin",
        "ExportedGame/extract/flat/sdk.fixups.tsv",
        "ExportedGame/extract/RomFS.img.sparse",
        "ExportedGame/extract/RomFS.img.src",
        "ExportedGame/pack/b-6c53446391cc.img",
    ] {
        assert!(z.entries.contains_key(&format!("{APP}{n}")), "missing {n}");
    }
    // what must not: the saves, the caches, the old seals and profile, the bridge (only a build needs it), the full image
    for n in [
        "ExportedGame/documents/games/0100DFA027504000/save/GameData.bin",
        "ExportedGame/documents/games/0100DFA027504000/rewrite-cache/x",
        "Frameworks/OpenSSL.framework/_CodeSignature/CodeResources",
        "embedded.mobileprovision",
        "Frameworks/RyujinxShaderBridge.framework/RyujinxShaderBridge",
        "ExportedGame/extract/RomFS.img",
    ] {
        assert!(
            !z.entries.contains_key(&format!("{APP}{n}")),
            "should not ship {n}"
        );
    }
    // the game does not travel in reference mode: a warning says where to put it
    assert!(
        rep.warnings
            .iter()
            .any(|w| w.contains("games/Grizzy.nsp") && w.contains("prod.keys")),
        "{:?}",
        rep.warnings
    );

    // the Info.plist
    let info = Value::parse(&z.read(&format!("{APP}Info.plist"))).unwrap();
    assert_eq!(
        info.get("CFBundleIdentifier").unwrap().as_str(),
        Some("dev.ibuildernx.game.0100dfa027504000")
    );
    assert_eq!(
        info.get("CFBundleDisplayName").unwrap().as_str(),
        Some("Grizzy and the Lemmings - Crazy Party")
    );
    assert_eq!(
        info.get("CFBundleName").unwrap().as_str(),
        Some("Grizzy and the")
    );
    assert_eq!(
        info.get("CFBundleExecutable").unwrap().as_str(),
        Some("HyperCore")
    );
    assert_eq!(info.get("IBExportedGame").unwrap().as_str(), Some(TID));
    assert_eq!(info.get("MinimumOSVersion").unwrap().as_str(), Some("17.0"));
    for gone in [
        "CFBundleDocumentTypes",
        "BGTaskSchedulerPermittedIdentifiers",
        "UIBackgroundModes",
    ] {
        assert!(info.get(gone).is_none(), "{gone} stays behind");
    }
    let icons = info
        .get("CFBundleIcons")
        .unwrap()
        .get("CFBundlePrimaryIcon")
        .unwrap()
        .get("CFBundleIconFiles")
        .unwrap();
    assert_eq!(
        icons,
        &Value::Array(vec![Value::String("GameIcon60x60".into())])
    );
    // the framework's Info.plist is complete and has its own id
    let fw = Value::parse(&z.read(&format!("{APP}Frameworks/DmGameProbe.framework/Info.plist")))
        .unwrap();
    assert_eq!(
        fw.get("CFBundleIdentifier").unwrap().as_str(),
        Some("dev.ibuildernx.game.0100dfa027504000.DmGameProbe")
    );
    assert_eq!(
        fw.get("CFBundlePackageType").unwrap().as_str(),
        Some("FMWK")
    );
    assert_eq!(fw.get("MinimumOSVersion").unwrap().as_str(), Some("17.0"));

    // the stamp: this app built it, and it is a player now
    let stamp =
        String::from_utf8(z.read(&format!("{APP}ExportedGame/documents/gameapp.framework")))
            .unwrap();
    assert!(
        stamp.contains("framework_id=ab12") && !stamp.contains("signature="),
        "{stamp}"
    );
    // the manifest
    let man = String::from_utf8(z.read(&format!("{APP}ExportedGame/manifest.tsv"))).unwrap();
    for line in [
        "format\t1",
        "title_id\t0100DFA027504000",
        "romfs\treference",
        "romfs_len\t1000240",
        "romfs_index_off\t1000000",
        "shader_pack\tshaders/classic_v1/0100DFA027504000",
        "framework_id\tab12",
    ] {
        assert!(
            man.lines().any(|l| l == line),
            "manifest lacks {line:?}:\n{man}"
        );
    }
    // the sparse piece: header then index, nothing of the hole
    let sparse = z.read(&format!("{APP}ExportedGame/extract/RomFS.img.sparse"));
    assert_eq!(sparse.len(), 32 + 240);
    assert_eq!(&sparse[..8], b"DMROMFS2");
    assert_eq!(&sparse[32..], &[9u8; 240][..]);

    // modes
    assert_eq!(z.entries[&format!("{APP}HyperCore")].mode & 0o777, 0o755);
    assert_eq!(
        z.entries[&format!("{APP}Info.plist")].mode & 0o170000,
        0o100000
    );
    assert_eq!(z.entries[APP].mode & 0o170000, 0o040000);
    // big files stored, small ones may be deflated; both read back
    assert_eq!(
        z.read(&format!("{APP}ExportedGame/pack/b-6c53446391cc.img")),
        vec![7u8; 70_000]
    );
    assert_eq!(
        z.read(&format!(
            "{APP}ExportedGame/documents/games/0100DFA027504000/name.txt"
        )),
        b"Grizzy and the Lemmings - Crazy Party\n"
    );
}

#[test]
fn exported_ipa_carries_control_nacp_when_present() {
    let f = fixture("control-nacp", "sparse");
    let mut nacp = vec![0u8; 0x4000];
    nacp[0x30b0..0x30b8].copy_from_slice(&0x0100_a3d0_08c5_c000u64.to_le_bytes());
    fs::write(f.docs.join("extract").join("control.nacp"), &nacp).unwrap();

    let rep = run(&request(&f, Romfs::Reference), &Signing::Adhoc).unwrap();
    let z = Zip::open(&rep.ipa);
    let key = format!("{APP}ExportedGame/extract/control.nacp");
    assert!(
        z.entries.contains_key(&key),
        "exported IPA must carry {key} for LDN LocalCommunicationId parity"
    );
    assert_eq!(z.read(&key), nacp);
}

#[test]
fn adhoc_signatures_are_valid_and_bound() {
    let f = fixture("adhoc-sig", "sparse");
    let rep = run(&request(&f, Romfs::Reference), &Signing::Adhoc).unwrap();
    let z = Zip::open(&rep.ipa);
    // four Mach-Os: HyperCore, the host, OpenSSL, DmGameProbe (the bridge is dropped)
    assert_eq!(rep.signed.len(), 4, "{:?}", rep.signed);
    for (name, _, mode) in &rep.signed {
        assert!(mode.starts_with("adhoc"), "{name}: {mode}");
        let bytes = z.read(name);
        let v = ibuilder_sign::verify_bytes(&bytes).unwrap();
        assert!(v.matches && v.flag_adhoc, "{name}: {v:?}");
    }
    // the executable: bundle id, entitlements, Info.plist and seal bound, main-binary flag
    let exe = z.read(&format!("{APP}HyperCore"));
    let (nspecial, ident, specials) = code_directory(&exe);
    assert_eq!(ident, "dev.ibuildernx.game.0100dfa027504000");
    assert_eq!(nspecial, 5);
    let info = z.read(&format!("{APP}Info.plist"));
    assert_eq!(
        specials[0][..],
        Sha256::digest(&info)[..],
        "slot -1 is the Info.plist"
    );
    let seal = z.read(&format!("{APP}_CodeSignature/CodeResources"));
    assert_eq!(
        specials[2][..],
        Sha256::digest(&seal)[..],
        "slot -3 is the CodeResources"
    );
    assert_eq!(specials[1], [0u8; 32], "no requirements");
    assert_eq!(specials[3], [0u8; 32]);
    // slot -5: the entitlements blob, reduced to the memory entitlement
    let tmpf = f.root.join("exe.bin");
    fs::write(&tmpf, &exe).unwrap();
    let ents = macho::entitlements_of(&tmpf).expect("entitlements in the signature");
    let ev = Value::parse(&ents).unwrap();
    assert_eq!(
        ev.get("com.apple.developer.kernel.increased-memory-limit"),
        Some(&Value::Bool(true))
    );
    let mut blob = 0xFADE_7171u32.to_be_bytes().to_vec();
    blob.extend_from_slice(&((8 + ents.len()) as u32).to_be_bytes());
    blob.extend_from_slice(&ents);
    assert_eq!(
        specials[4][..],
        Sha256::digest(&blob)[..],
        "slot -5 is the entitlements blob"
    );
    // exec segment fields: the main binary flag
    let cd_has_main_flag = {
        // find the CodeDirectory again and read execSegFlags (offset 80)
        let ncmds = u32::from_le_bytes(exe[16..20].try_into().unwrap());
        let mut off = 32usize;
        let mut dataoff = 0usize;
        for _ in 0..ncmds {
            let cmd = u32::from_le_bytes(exe[off..off + 4].try_into().unwrap());
            let sz = u32::from_le_bytes(exe[off + 4..off + 8].try_into().unwrap()) as usize;
            if cmd == 0x1D {
                dataoff = u32::from_le_bytes(exe[off + 8..off + 12].try_into().unwrap()) as usize;
            }
            off += sz;
        }
        let blob = &exe[dataoff..];
        let at = be32(blob, 16) as usize;
        u64::from_be_bytes(blob[at + 80..at + 88].try_into().unwrap())
    };
    assert_eq!(cd_has_main_flag, 1, "CS_EXECSEG_MAIN_BINARY");
    // a framework: its own identifier, nothing bound
    let fw = z.read(&format!(
        "{APP}Frameworks/DmGameProbe.framework/DmGameProbe"
    ));
    let (n, ident, _) = code_directory(&fw);
    assert_eq!(
        (n, ident.as_str()),
        (0, "dev.ibuildernx.game.0100dfa027504000.DmGameProbe")
    );
    let ossl = z.read(&format!("{APP}Frameworks/OpenSSL.framework/OpenSSL"));
    assert_eq!(code_directory(&ossl).1, "org.test.OpenSSL");

    // the seal lists every file (the game's data too), not Info.plist, and the signed frameworks as signed
    let seal = Value::parse(&seal).unwrap();
    let files = seal.get("files2").unwrap();
    for sealed in [
        "HyperBuild.plist",
        "Frameworks/OpenSSL.framework/OpenSSL",
        "Frameworks/DmGameProbe.framework/DmGameProbe",
        "host-prebuilt.dylib",
        "dm/games/0100/game.tsv",
        "ExportedGame/manifest.tsv",
        "ExportedGame/pack/b-6c53446391cc.img",
    ] {
        assert!(files.get(sealed).is_some(), "{sealed} is sealed");
    }
    for unsealed in ["Info.plist", "HyperCore", "PkgInfo"] {
        assert!(files.get(unsealed).is_none(), "{unsealed} is not sealed");
    }
    let want = Sha256::digest(z.read(&format!("{APP}Frameworks/OpenSSL.framework/OpenSSL")));
    match files
        .get("Frameworks/OpenSSL.framework/OpenSSL")
        .unwrap()
        .get("hash2")
    {
        Some(Value::Data(d)) => assert_eq!(d[..], want[..], "the seal hashes the SIGNED framework"),
        o => panic!("{o:?}"),
    }
}

#[test]
fn full_image_is_embedded_instead_of_the_index() {
    let f = fixture("full", "sparse");
    // the caller (the app) wrote a full image from the container
    let full = f.root.join("full.img");
    let mut v = b"DMROMFS1".to_vec();
    v.extend_from_slice(&[0u8; 24]);
    v.extend_from_slice(&[5u8; 9000]);
    fs::write(&full, &v).unwrap();
    let rep = run(&request(&f, Romfs::Full(full)), &Signing::Adhoc).unwrap();
    let z = Zip::open(&rep.ipa);
    assert_eq!(z.read(&format!("{APP}ExportedGame/extract/RomFS.img")), v);
    assert!(
        !z.entries
            .contains_key(&format!("{APP}ExportedGame/extract/RomFS.img.sparse"))
    );
    assert!(
        !z.entries
            .contains_key(&format!("{APP}ExportedGame/extract/RomFS.img.src")),
        "a full image needs no descriptor"
    );
    let man = String::from_utf8(z.read(&format!("{APP}ExportedGame/manifest.tsv"))).unwrap();
    assert!(man.lines().any(|l| l == "romfs\tfull"));
    assert!(rep.warnings.is_empty(), "{:?}", rep.warnings);
    assert_eq!(rep.sizes.romfs, v.len() as u64);
}

#[test]
fn an_image_already_full_is_shipped_whole_whatever_the_mode() {
    let f = fixture("fullondisk", "full");
    let rep = run(&request(&f, Romfs::Reference), &Signing::Adhoc).unwrap();
    let z = Zip::open(&rep.ipa);
    assert_eq!(
        z.entries[&format!("{APP}ExportedGame/extract/RomFS.img")].usize_,
        8 + 24 + 4000
    );
}

type SpyCall = (String, Option<String>, bool, bool);

struct Spy {
    calls: RefCell<Vec<SpyCall>>,
}
impl CodeSigner for Spy {
    fn mode(&self) -> &str {
        "identity(test double)"
    }
    fn sign(&self, t: &SignTarget<'_>) -> Result<SignReport, ibuilder_sign::Error> {
        let dir = t.framework.expect("a folder to seal");
        assert!(
            t.executable.starts_with(dir),
            "the executable is inside the folder it is sealed with"
        );
        self.calls.borrow_mut().push((
            t.executable
                .file_name()
                .unwrap()
                .to_string_lossy()
                .into_owned(),
            t.identifier.map(str::to_string),
            dir.join("Info.plist").is_file(),
            !fs::read(t.executable).unwrap().is_empty(),
        ));
        // sign it ad hoc so the archive holds a valid Mach-O (what the real signer returns is a signed one),
        // and write _CodeSignature/CodeResources for bundles (what codesign / zsign produce).
        if dir.join("Info.plist").is_file() {
            fs::create_dir_all(dir.join("_CodeSignature")).unwrap();
            fs::write(
                dir.join("_CodeSignature/CodeResources"),
                b"<?xml version=\"1.0\"?><plist><dict/></plist>",
            )
            .unwrap();
        }
        let info = ibuilder_sign::sign_file_with(
            t.executable,
            t.identifier,
            &ibuilder_sign::SignOptions {
                shrink_linkedit: true,
            },
        )?;
        Ok(SignReport {
            mode: "identity(test double)".into(),
            identifier: info.identifier.clone(),
            info: Some(info),
        })
    }
}

#[test]
fn identity_signer_is_called_once_per_macho_with_its_folder() {
    let f = fixture("identity", "sparse");
    let spy = Spy {
        calls: RefCell::new(vec![]),
    };
    let rep = run(&request(&f, Romfs::Reference), &Signing::Identity(&spy)).unwrap();
    let calls = spy.calls.borrow();
    assert_eq!(calls.len(), 4);
    // the main executable last, with its Info.plist beside it and the exported bundle id
    let last = calls.last().unwrap();
    assert_eq!(
        (last.0.as_str(), last.1.as_deref(), last.2),
        (
            "HyperCore",
            Some("dev.ibuildernx.game.0100dfa027504000"),
            true
        )
    );
    // frameworks: their Info.plist beside them
    for n in ["OpenSSL", "DmGameProbe"] {
        let c = calls.iter().find(|c| c.0 == n).unwrap();
        assert!(c.2, "{n} has its Info.plist beside it");
    }
    // the loose dylib has none, and an identifier made of ours (never the path it was linked at)
    let host = calls.iter().find(|c| c.0 == "host-prebuilt.dylib").unwrap();
    assert_eq!(
        (host.1.as_deref(), host.2),
        (
            Some("dev.ibuildernx.game.0100dfa027504000.host-prebuilt"),
            false
        )
    );
    assert!(rep.signed.iter().all(|s| s.2 == "identity(test double)"));
    // every Mach-O of the archive is the one the signer returned (signed)
    let z = Zip::open(&rep.ipa);
    for (name, _, _) in &rep.signed {
        assert!(
            ibuilder_sign::verify_bytes(&z.read(name)).unwrap().matches,
            "{name}"
        );
    }
}

#[test]
fn identity_signing_receives_rewritten_framework_plist_and_seals_whole_bundle() {
    let f = fixture("identity-plist-seal", "sparse");
    struct Capture {
        fw_plist: RefCell<Option<Vec<u8>>>,
        main_has_bundle: RefCell<bool>,
        main_had_prewritten_seal: RefCell<bool>,
        write_seal: Option<Vec<u8>>,
    }
    impl CodeSigner for Capture {
        fn mode(&self) -> &str {
            "identity(capture)"
        }
        fn sign(&self, t: &SignTarget<'_>) -> Result<SignReport, ibuilder_sign::Error> {
            let dir = t.framework.expect("dir");
            let name = t.executable.file_name().unwrap().to_string_lossy();
            if name == "DmGameProbe" {
                *self.fw_plist.borrow_mut() = Some(fs::read(dir.join("Info.plist")).unwrap());
            } else if name == "HyperCore" {
                // Full bundle must be staged for Role::Main without a redundant pre-built CodeResources.
                let has_manifest = dir.join("ExportedGame/manifest.tsv").is_file();
                let has_host = dir.join("host-prebuilt.dylib").is_file();
                let has_seal = dir.join("_CodeSignature/CodeResources").exists();
                *self.main_has_bundle.borrow_mut() = has_manifest && has_host;
                *self.main_had_prewritten_seal.borrow_mut() = has_seal;
                if let Some(seal) = &self.write_seal {
                    fs::create_dir_all(dir.join("_CodeSignature")).unwrap();
                    fs::write(dir.join("_CodeSignature/CodeResources"), seal).unwrap();
                }
            }
            let info = ibuilder_sign::sign_file_with(
                t.executable,
                t.identifier,
                &ibuilder_sign::SignOptions {
                    shrink_linkedit: true,
                },
            )?;
            Ok(SignReport {
                mode: self.mode().into(),
                identifier: info.identifier.clone(),
                info: Some(info),
            })
        }
    }
    // Case 1: signer writes its own CodeResources (like codesign / zsign) -> shipped verbatim without pre-sealing.
    let custom_seal =
        b"<?xml version=\"1.0\"?><plist><dict><key>signer</key><true/></dict></plist>".to_vec();
    let cap = Capture {
        fw_plist: RefCell::new(None),
        main_has_bundle: RefCell::new(false),
        main_had_prewritten_seal: RefCell::new(true),
        write_seal: Some(custom_seal.clone()),
    };
    let rep = run(&request(&f, Romfs::Reference), &Signing::Identity(&cap)).unwrap();
    let z = Zip::open(&rep.ipa);
    let shipped_fw_plist = z.read(
        z.names()
            .into_iter()
            .find(|n| n.ends_with("Frameworks/DmGameProbe.framework/Info.plist"))
            .expect("shipped framework Info.plist"),
    );
    assert_eq!(
        cap.fw_plist.borrow().as_deref(),
        Some(shipped_fw_plist.as_slice()),
        "DmGameProbe signer must receive the EXACT rewritten Info.plist bytes shipped in the IPA"
    );
    assert!(
        *cap.main_has_bundle.borrow(),
        "Role::Main signer must see the full staged bundle, not only exe + Info.plist"
    );
    assert!(
        !*cap.main_had_prewritten_seal.borrow(),
        "Role::Main must not pre-hash the bundle into CodeResources before the signer runs"
    );
    let seal_name = z
        .names()
        .into_iter()
        .find(|n| n.ends_with(".app/_CodeSignature/CodeResources"))
        .expect("app CodeResources")
        .to_string();
    assert_eq!(
        z.read(&seal_name),
        custom_seal,
        "signer-produced CodeResources must be kept verbatim without redundant build_seal"
    );

    // Case 2: signer omits CodeResources -> explicit Error::Sign (never ship an unbound post-hoc seal) and no IPA left behind.
    let f2 = fixture("identity-missing-seal", "sparse");
    let cap2 = Capture {
        fw_plist: RefCell::new(None),
        main_has_bundle: RefCell::new(false),
        main_had_prewritten_seal: RefCell::new(true),
        write_seal: None,
    };
    let err = run(&request(&f2, Romfs::Reference), &Signing::Identity(&cap2)).unwrap_err();
    assert!(matches!(&err, Error::Sign { .. }), "{err}");
    assert!(
        err.to_string().contains("CodeResources") && err.to_string().contains("sceau"),
        "missing seal must fail explicitly: {err}"
    );
    let left: Vec<_> = fs::read_dir(&f2.out).unwrap().collect();
    assert!(
        left.is_empty(),
        "no partial IPA must be left on missing seal"
    );
}

struct Refuse;
impl CodeSigner for Refuse {
    fn mode(&self) -> &str {
        "refuse"
    }
    fn sign(&self, _: &SignTarget<'_>) -> Result<SignReport, ibuilder_sign::Error> {
        Err(ibuilder_sign::Error::Format(
            "12: no certificate in this app's Keychain".into(),
        ))
    }
}

#[test]
fn a_refused_identity_fails_the_export_and_leaves_nothing_behind() {
    let f = fixture("refused", "sparse");
    let e = run(&request(&f, Romfs::Reference), &Signing::Identity(&Refuse)).unwrap_err();
    assert!(matches!(&e, Error::Sign { .. }), "{e}");
    assert!(e.to_string().contains("no certificate"), "{e}");
    let left: Vec<_> = fs::read_dir(&f.out)
        .unwrap()
        .map(|e| e.unwrap().file_name())
        .collect();
    assert!(left.is_empty(), "{left:?}");
}

#[test]
fn refusals() {
    // a framework built by another version of the app
    let f = fixture("stale", "sparse");
    fs::write(
        f.docs.join("gameapp.framework"),
        "app_build=OLD\nframework_id=zz99\ngame=g\n",
    )
    .unwrap();
    assert!(matches!(
        plan(&request(&f, Romfs::Reference)),
        Err(Error::Stale(_))
    ));
    // no shader library
    let f = fixture("noshaders", "sparse");
    fs::remove_dir_all(&f.pack).unwrap();
    assert!(matches!(
        plan(&request(&f, Romfs::Reference)),
        Err(Error::Missing(_))
    ));
    // no framework: build first
    let f = fixture("nofw", "sparse");
    fs::remove_dir_all(f.docs.join("DmGameProbe.framework")).unwrap();
    let e = plan(&request(&f, Romfs::Reference)).err().unwrap();
    assert!(e.to_string().contains("construisez le jeu"), "{e}");
    // a descriptor image without its sidecar
    let f = fixture("nosidecar", "sparse");
    fs::remove_file(f.docs.join("extract/RomFS.img.src")).unwrap();
    assert!(matches!(
        plan(&request(&f, Romfs::Reference)),
        Err(Error::Missing(_))
    ));
    // a truncated DirectArchive image: the index must end at the end of the file
    let f = fixture("truncated", "sparse");
    let img = fs::OpenOptions::new()
        .write(true)
        .open(f.docs.join("extract/RomFS.img"))
        .unwrap();
    img.set_len(1_000_100).unwrap();
    assert!(matches!(
        plan(&request(&f, Romfs::Reference)),
        Err(Error::Unsupported(_))
    ));
    // a shader pack outside Documents
    let f = fixture("outside", "sparse");
    let elsewhere = f.root.join("elsewhere");
    write(elsewhere.join("b.img"), "x");
    let mut r = request(&f, Romfs::Reference);
    r.shader_pack = &elsewhere;
    assert!(matches!(plan(&r), Err(Error::Unsupported(_))));
    // a universal binary in the app
    let f = fixture("fat", "sparse");
    write(
        f.app.join("Fat.dylib"),
        [0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0],
    );
    assert!(matches!(
        plan(&request(&f, Romfs::Reference)),
        Err(Error::Unsupported(_))
    ));
    // not enough room: nothing is written
    let f = fixture("space", "sparse");
    let mut r = request(&f, Romfs::Reference);
    r.free_bytes = Some(1000);
    assert!(matches!(run(&r, &Signing::Adhoc), Err(Error::Space { .. })));
    assert!(
        !f.out
            .join("Grizzy and the Lemmings - Crazy Party.ipa")
            .exists()
    );
}

#[test]
fn cancel_leaves_no_partial_archive() {
    let f = fixture("cancel", "sparse");
    let n = std::cell::Cell::new(0);
    let e = export(
        &request(&f, Romfs::Reference),
        &Signing::Adhoc,
        &mut |_| {},
        &|| {
            n.set(n.get() + 1);
            n.get() > 8
        },
    )
    .unwrap_err();
    assert!(matches!(e, Error::Cancelled), "{e}");
    let left: Vec<_> = fs::read_dir(&f.out)
        .unwrap()
        .map(|e| e.unwrap().file_name())
        .collect();
    assert!(left.is_empty(), "{left:?}");
}

/// « Annuler » during the archive stops the copy of a large file in the middle (the cancel used to be asked only between two entries, so a game's multi-GB
/// `RomFS.img` was copied to its end first), and leaves nothing behind.
#[test]
fn a_cancel_stops_a_large_file_in_the_middle_of_its_copy() {
    let f = fixture("cancel-big", "full");
    let big = f.pack.join("b-6c53446391cc.img");
    let size = ibuilder_export::zip::DEFLATE_LIMIT + (32 << 20);
    fs::write(&big, vec![0x11u8; size as usize]).unwrap();
    use std::cell::Cell;
    // the large file is the only one copied by 1 MiB steps: « Annuler » is pressed once two such steps went by, i.e. inside its copy
    let (archived, streak, pressed_at) = (Cell::new(0u64), Cell::new(0u32), Cell::new(None::<u64>));
    let e = export(
        &request(&f, Romfs::Reference),
        &Signing::Adhoc,
        &mut |p| {
            if p.phase != "archive" {
                return;
            }
            let step = p.done - archived.get();
            archived.set(p.done);
            streak.set(if step == 1 << 20 { streak.get() + 1 } else { 0 });
            if streak.get() >= 2 && pressed_at.get().is_none() {
                pressed_at.set(Some(p.done));
            }
        },
        &|| pressed_at.get().is_some(),
    )
    .unwrap_err();
    assert!(matches!(e, Error::Cancelled), "{e}");
    let pressed = pressed_at
        .get()
        .expect("the large file was copied by 1 MiB steps");
    assert!(
        archived.get() - pressed <= 2 << 20,
        "{} bytes archived after « Annuler »: the large file was copied to its end before the cancel was seen",
        archived.get() - pressed
    );
    let left: Vec<_> = fs::read_dir(&f.out)
        .unwrap()
        .map(|e| e.unwrap().file_name())
        .collect();
    assert!(left.is_empty(), "{left:?}");
}

#[test]
fn re_export_replaces_the_previous_ipa() {
    let f = fixture("again", "sparse");
    let a = run(&request(&f, Romfs::Reference), &Signing::Adhoc).unwrap();
    let b = run(&request(&f, Romfs::Reference), &Signing::Adhoc).unwrap();
    assert_eq!(a.ipa, b.ipa);
    assert_eq!(fs::read_dir(&f.out).unwrap().count(), 1);
}

/// A rename that fails (here: a folder where the `.ipa` goes) leaves no `.part` behind, and what was there is untouched.
#[test]
fn a_failed_final_rename_leaves_no_partial_archive() {
    let f = fixture("rename-fails", "sparse");
    let ipa = f.out.join("Grizzy and the Lemmings - Crazy Party.ipa");
    fs::create_dir_all(ipa.join("inside")).unwrap();
    let e = run(&request(&f, Romfs::Reference), &Signing::Adhoc).unwrap_err();
    assert!(matches!(e, Error::Io(..)), "{e}");
    assert!(ipa.join("inside").is_dir());
    let left: Vec<_> = fs::read_dir(&f.out)
        .unwrap()
        .map(|e| e.unwrap().file_name())
        .collect();
    assert_eq!(left.len(), 1, "{left:?}");
}

/// The simulator's OpenSSL.framework is a universal binary (arm64 + x86_64): only its arm64 slice is shipped, thin, and signed.
#[test]
fn a_universal_binary_is_thinned_to_its_arm64_slice() {
    let f = fixture("universal", "sparse");
    let arm = macho(6, Some("@rpath/OpenSSL.framework/OpenSSL"), 33);
    let x86 = vec![0xAAu8; 0x3000];
    let mut fat = Vec::new();
    let (off_x, off_a) = (0x4000u32, 0x8000u32);
    fat.extend_from_slice(&0xCAFE_BABEu32.to_be_bytes());
    fat.extend_from_slice(&2u32.to_be_bytes());
    for (cpu, off, len) in [
        (0x0100_0007u32, off_x, x86.len() as u32),
        (0x0100_000Cu32, off_a, arm.len() as u32),
    ] {
        for v in [cpu, 3, off, len, 14] {
            fat.extend_from_slice(&v.to_be_bytes());
        }
    }
    fat.resize(off_x as usize, 0);
    fat.extend_from_slice(&x86);
    fat.resize(off_a as usize, 0);
    fat.extend_from_slice(&arm);
    write(f.app.join("Frameworks/OpenSSL.framework/OpenSSL"), &fat);
    let rep = run(&request(&f, Romfs::Reference), &Signing::Adhoc).unwrap();
    let z = Zip::open(&rep.ipa);
    let shipped = z.read(&format!("{APP}Frameworks/OpenSSL.framework/OpenSSL"));
    assert_eq!(
        &shipped[..4],
        &0xFEED_FACFu32.to_le_bytes(),
        "a thin 64-bit Mach-O"
    );
    assert!(shipped.len() < fat.len());
    assert!(ibuilder_sign::verify_bytes(&shipped).unwrap().matches);
}

#[test]
fn keeping_the_bridge_is_an_option() {
    let f = fixture("bridge", "sparse");
    let mut r = request(&f, Romfs::Reference);
    r.keep_bridge = true;
    let rep = run(&r, &Signing::Adhoc).unwrap();
    assert_eq!(rep.signed.len(), 5);
    let z = Zip::open(&rep.ipa);
    assert!(z.entries.contains_key(&format!(
        "{APP}Frameworks/RyujinxShaderBridge.framework/RyujinxShaderBridge"
    )));
}

#[test]
fn a_symlink_in_the_app_is_kept_as_a_symlink() {
    let f = fixture("symlink", "sparse");
    std::os::unix::fs::symlink("HyperBuild.plist", f.app.join("link.plist")).unwrap();
    let rep = run(&request(&f, Romfs::Reference), &Signing::Adhoc).unwrap();
    let z = Zip::open(&rep.ipa);
    let e = &z.entries[&format!("{APP}link.plist")];
    assert_eq!(e.mode & 0o170000, 0o120000);
    assert_eq!(z.read(&format!("{APP}link.plist")), b"HyperBuild.plist");
}

/// The ZIP64 records with a low limit (a real 4 GiB archive is the ignored test below, and the real game's 4.6 GB IPA in the docs): sizes, offsets and
/// the end records are written in their ZIP64 form for entries and an archive of a few hundred bytes, then read by this crate's reader and by the
/// tools an installer uses (`unzip -t`, `bsdtar` = libarchive = what LiveContainer unpacks with, Python's `zipfile`) when they exist.
#[test]
fn zip64_records_with_a_low_limit_are_read_by_the_real_tools() {
    use ibuilder_export::zip::{Content, ZipWriter};
    let d = tmp("zip64-low");
    let out = d.join("z.zip");
    let mut z = ZipWriter::new(std::io::BufWriter::new(fs::File::create(&out).unwrap()))
        .with_zip64_limit(300);
    z.add("Payload/", 0o040755, 0, Content::Dir, &mut |_| {})
        .unwrap();
    z.add(
        "Payload/small.txt",
        0o100644,
        0,
        Content::Bytes(b"tiny"),
        &mut |_| {},
    )
    .unwrap();
    let big: Vec<u8> = (0..1000u32).map(|i| (i * 7) as u8).collect();
    z.add(
        "Payload/big.bin",
        0o100755,
        0,
        Content::Bytes(&big),
        &mut |_| {},
    )
    .unwrap(); // sizes over the limit: ZIP64 in the local header
    let mut r = std::io::Cursor::new(vec![9u8; 20_000_000]); // stored (over 16 MiB): the two-pass path
    z.add(
        "Payload/stored.bin",
        0o100644,
        0,
        Content::File {
            reader: &mut r,
            len: 20_000_000,
        },
        &mut |_| {},
    )
    .unwrap();
    z.add(
        "Payload/after.txt",
        0o100644,
        0,
        Content::Bytes(b"after the offset limit"),
        &mut |_| {},
    )
    .unwrap(); // offset over the limit: ZIP64 in the directory
    drop(z.finish().unwrap());
    let zr = Zip::open(&out);
    assert_eq!(zr.read("Payload/big.bin"), big);
    assert_eq!(zr.read("Payload/after.txt"), b"after the offset limit");
    assert_eq!(zr.read("Payload/stored.bin").len(), 20_000_000);
    let ran = |cmd: &mut std::process::Command| {
        cmd.output().ok().map(|o| {
            (
                o.status.success(),
                String::from_utf8_lossy(&o.stderr).into_owned()
                    + &String::from_utf8_lossy(&o.stdout),
            )
        })
    };
    if let Some((ok, t)) = ran(std::process::Command::new("unzip").arg("-tq").arg(&out)) {
        assert!(ok, "unzip -t: {t}");
    }
    if let Some((ok, t)) = ran(std::process::Command::new("bsdtar").arg("-tf").arg(&out)) {
        assert!(ok && t.contains("Payload/after.txt"), "bsdtar: {t}");
    }
    if let Some((ok, t)) = ran(std::process::Command::new("python3").args(["-I", "-c", "import sys,zipfile; z=zipfile.ZipFile(sys.argv[1]); assert z.testzip() is None; print(len(z.namelist()))"]).arg(&out)) {
        assert!(ok && t.trim() == "5", "python zipfile: {t}");
    }
    // and unzip extracts the executable with its mode
    let x = d.join("x");
    if let Some((ok, t)) = ran(std::process::Command::new("unzip")
        .arg("-q")
        .arg(&out)
        .arg("-d")
        .arg(&x))
    {
        assert!(ok, "unzip: {t}");
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            fs::metadata(x.join("Payload/big.bin"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o755
        );
        assert_eq!(fs::read(x.join("Payload/big.bin")).unwrap(), big);
    }
}

/// Entries over 4 GiB need ZIP64: a sparse 4.2 GB file is stored (not deflated), read back through the zip64 records
/// and tested by `unzip -t` when it exists. Slow (tens of seconds, 4 GB of zeros through the CRC): `--ignored`.
#[test]
#[ignore]
fn zip64_entry_over_4_gib() {
    use ibuilder_export::zip::{Content, ZipWriter};
    let d = tmp("zip64");
    let big = d.join("big.bin");
    let f = fs::File::create(&big).unwrap();
    f.set_len(4_400_000_000).unwrap();
    let out = d.join("z.zip");
    let mut z = ZipWriter::new(std::io::BufWriter::new(fs::File::create(&out).unwrap()));
    z.add("small.txt", 0o100644, 0, Content::Bytes(b"hello hello hello hello hello hello hello hello hello hello hello hello hello hello hello hello"), &mut |_| {}).unwrap();
    let mut r = fs::File::open(&big).unwrap();
    z.add(
        "big.bin",
        0o100644,
        0,
        Content::File {
            reader: &mut r,
            len: 4_400_000_000,
        },
        &mut |_| {},
    )
    .unwrap();
    z.add(
        "after.txt",
        0o100644,
        0,
        Content::Bytes(b"after"),
        &mut |_| {},
    )
    .unwrap();
    drop(z.finish().unwrap());
    if let Ok(o) = std::process::Command::new("unzip")
        .arg("-t")
        .arg(&out)
        .output()
    {
        let text = String::from_utf8_lossy(&o.stdout);
        assert!(o.status.success(), "unzip -t: {text}");
        assert!(text.contains("No errors detected"), "{text}");
    }
}

/// With an OTA engine host active the chain stamps the id with the host folded in: the export compares with THAT id (the app's
/// `FrameworkCheck.appIdentity`), carries it in the player's `HyperBuild.plist` (or the player would call its own game stale) and says which host in the manifest.
#[test]
fn an_ota_host_export_compares_with_the_active_id_and_the_player_carries_it() {
    let f = fixture("ota-host", "sparse");
    fs::write(
        f.docs.join("gameapp.framework"),
        "app_build=B1\nframework_id=fold99\ngame=g\nsignature=adhoc-export\n",
    )
    .unwrap();
    // the bundle's plain id no longer matches: the old behaviour
    assert!(matches!(
        plan(&request(&f, Romfs::Reference)),
        Err(Error::Stale(_))
    ));
    // the active id (host folded in) does
    let mut req = request(&f, Romfs::Reference);
    req.expected_framework_id = Some("fold99");
    req.host_sha = Some("0123abcd0123abcd");
    req.host_label = Some("Moteur de test");
    let rep = run(&req, &Signing::Adhoc).unwrap();
    let z = Zip::open(&rep.ipa);
    let hb = String::from_utf8(z.read(&format!("{APP}HyperBuild.plist"))).unwrap();
    assert!(
        hb.contains("fold99") && !hb.contains("ab12") && hb.contains("B1"),
        "{hb}"
    );
    let m = String::from_utf8(z.read(&format!("{APP}ExportedGame/manifest.tsv"))).unwrap();
    for row in [
        "framework_id\tfold99",
        "host\tota",
        "host_sha\t0123abcd0123abcd",
        "host_label\tMoteur de test",
        "signing\tadhoc",
        "app_version\t",
    ] {
        assert!(m.contains(row), "{row} in {m}");
    }
    // another id is still refused
    req.expected_framework_id = Some("other");
    assert!(matches!(plan(&req), Err(Error::Stale(_))));
    // no OTA host: the bundled one, the plain id, the plist as it is
    let f = fixture("bundled-host", "sparse");
    let rep = run(&request(&f, Romfs::Reference), &Signing::Adhoc).unwrap();
    let z = Zip::open(&rep.ipa);
    assert!(
        String::from_utf8(z.read(&format!("{APP}HyperBuild.plist")))
            .unwrap()
            .contains("ab12")
    );
    assert!(
        String::from_utf8(z.read(&format!("{APP}ExportedGame/manifest.tsv")))
            .unwrap()
            .contains("host\tbundled")
    );
}

/// A large file that changed without changing its size or its modification time (a patched byte, a restored mtime) is exported as it is NOW, never as the previous IPA held it. (An
/// incremental export, `export_incremental`, copied the previous archive's stored entry and its CRC by name, size and time: this test failed on it, and it is gone.)
#[test]
fn a_large_file_changed_in_place_is_exported_as_it_is_now() {
    let f = fixture("incr-stale", "full");
    // the shader library: a file of the pack, stored as it is
    let romfs = f.pack.join("b-6c53446391cc.img");
    // larger than DEFLATE_LIMIT: the size at which the previous IPA's bytes used to be copied by name, size and time
    let size = (ibuilder_export::zip::DEFLATE_LIMIT + (1 << 20)) as usize;
    fs::write(&romfs, vec![0x11u8; size]).unwrap();
    let rep1 = run(&request(&f, Romfs::Reference), &Signing::Adhoc).unwrap();
    let prev = f.out.join("prev.ipa");
    fs::rename(&rep1.ipa, &prev).unwrap();
    // one byte in the middle changes; size and mtime are put back
    let mtime = fs::metadata(&romfs).unwrap().modified().unwrap();
    let mut data = fs::read(&romfs).unwrap();
    data[size / 2] = 0x22;
    fs::write(&romfs, &data).unwrap();
    fs::OpenOptions::new()
        .write(true)
        .open(&romfs)
        .unwrap()
        .set_modified(mtime)
        .unwrap();
    let rep2 = run(&request(&f, Romfs::Reference), &Signing::Adhoc).unwrap();
    let z = Zip::open(&rep2.ipa);
    let name = z
        .entries
        .keys()
        .find(|n| n.ends_with("b-6c53446391cc.img"))
        .expect("the library is in the IPA")
        .clone();
    let got = z.read(&name);
    assert_eq!(got.len(), data.len());
    assert!(
        got == data,
        "the previous IPA's bytes were served for a file that changed"
    );
    // and the entry's CRC is the new content's, so the archive extracts without a checksum error
    assert_eq!(z.entries[&name].crc, crc32fast::hash(&data));
}

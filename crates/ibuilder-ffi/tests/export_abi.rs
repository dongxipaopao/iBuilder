//! `ibuilder_export_*` through the C ABI, on the synthetic app and game of `ibuilder-export`'s tests (shared as `common`):
//! the plan, the IPA in both signing modes (the identity one through a C signer callback), the refusals' messages, the log and
//! progress callbacks, the cancel, and `ibuilder_export_built_game`.
#[path = "../../ibuilder-export/tests/common/mod.rs"]
mod common;

use common::*;
use ibuilder_ffi::export::{
    EXPORT_IDENTITY, EXPORT_NO_ROMFS, ExportOptions, ibuilder_export_built_game,
    ibuilder_export_cancel, ibuilder_export_full_image, ibuilder_export_ipa,
    ibuilder_export_is_cancelled, ibuilder_export_plan, ibuilder_export_reset_cancel,
};
use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::sync::Mutex;

/// The cancel flag is the process's (one export at a time, like the chain): the tests that export take turns.
static SERIAL: Mutex<()> = Mutex::new(());

fn lock_serial() -> std::sync::MutexGuard<'static, ()> {
    let g = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    ibuilder_export_reset_cancel();
    g
}

fn cs(s: &str) -> CString {
    CString::new(s).unwrap()
}

struct Strings(Vec<CString>);
impl Strings {
    fn p(&mut self, s: &str) -> *const c_char {
        self.0.push(cs(s));
        self.0.last().unwrap().as_ptr()
    }
}

fn opts(f: &Fixture, keep: &mut Strings) -> ExportOptions {
    ExportOptions {
        struct_size: std::mem::size_of::<ExportOptions>() as u32,
        app_bundle: keep.p(f.app.to_str().unwrap()),
        documents_dir: keep.p(f.docs.to_str().unwrap()),
        out_dir: keep.p(f.out.to_str().unwrap()),
        title_id: keep.p(TID),
        game_name: keep.p("Grizzy and the Lemmings - Crazy Party"),
        shader_pack: keep.p(f.pack.to_str().unwrap()),
        full_image: std::ptr::null(),
        icon_2x: std::ptr::null(),
        icon_3x: std::ptr::null(),
        flags: 0,
        sign: None,
        sign_user: std::ptr::null_mut(),
        log: None,
        log_user: std::ptr::null_mut(),
        progress: None,
        progress_user: std::ptr::null_mut(),
        free_bytes: -1,
        expected_framework_id: std::ptr::null(),
        host_sha: std::ptr::null(),
        host_label: std::ptr::null(),
        icon_tv: std::ptr::null(),
        icon_tv_2x: std::ptr::null(),
        topshelf: std::ptr::null(),
        topshelf_wide: std::ptr::null(),
    }
}

fn text(buf: &[c_char]) -> String {
    unsafe { CStr::from_ptr(buf.as_ptr()) }
        .to_string_lossy()
        .into_owned()
}

unsafe extern "C" fn log_cb(user: *mut c_void, _s: c_int, line: *const c_char) {
    let v = unsafe { &*(user as *const Mutex<Vec<String>>) };
    v.lock().unwrap().push(
        unsafe { CStr::from_ptr(line) }
            .to_string_lossy()
            .into_owned(),
    );
}

unsafe extern "C" fn progress_cb(
    user: *mut c_void,
    _k: c_int,
    _n: c_int,
    t: *const c_char,
    f: f64,
) {
    let v = unsafe { &*(user as *const Mutex<Vec<(String, f64)>>) };
    v.lock().unwrap().push((
        unsafe { CStr::from_ptr(t) }.to_string_lossy().into_owned(),
        f,
    ));
}

fn put(buf: *mut c_char, cap: c_int, s: &str) {
    let n = s.len().min(cap as usize - 1);
    unsafe {
        std::ptr::copy_nonoverlapping(s.as_ptr(), buf as *mut u8, n);
        *buf.add(n) = 0;
    }
}

/// A signer like the app's: signs `<dir>/<exe>` (ad hoc here), reports its mode, identifier and failure.
unsafe extern "C" fn sign_ok(
    _u: *mut c_void,
    dir: *const c_char,
    exe: *const c_char,
    mode: *mut c_char,
    mcap: c_int,
    ident: *mut c_char,
    icap: c_int,
    _err: *mut c_char,
    _ecap: c_int,
) -> c_int {
    let dir_path = std::path::Path::new(unsafe { CStr::from_ptr(dir) }.to_str().unwrap());
    let path = dir_path.join(unsafe { CStr::from_ptr(exe) }.to_str().unwrap());
    assert!(
        path.is_file(),
        "the signer is given <folder>/<exe>: {}",
        path.display()
    );
    if dir_path.join("Info.plist").is_file() {
        std::fs::create_dir_all(dir_path.join("_CodeSignature")).unwrap();
        std::fs::write(
            dir_path.join("_CodeSignature/CodeResources"),
            b"<?xml version=\"1.0\"?><plist><dict/></plist>",
        )
        .unwrap();
    }
    let info = ibuilder_sign::sign_file_with(
        &path,
        Some("app.signer.id"),
        &ibuilder_sign::SignOptions {
            shrink_linkedit: true,
        },
    )
    .unwrap();
    put(mode, mcap, "device(zsign, in-memory .p12)");
    put(ident, icap, &info.identifier);
    0
}

unsafe extern "C" fn sign_no_cert(
    _u: *mut c_void,
    _d: *const c_char,
    _e: *const c_char,
    _m: *mut c_char,
    _mc: c_int,
    _i: *mut c_char,
    _ic: c_int,
    _err: *mut c_char,
    _ec: c_int,
) -> c_int {
    12
}

#[test]
fn built_game_reads_the_profile() {
    let f = sparse_fixture("ffi-built");
    let d = cs(f.docs.to_str().unwrap());
    let mut buf = [0 as c_char; 64];
    assert_eq!(
        unsafe { ibuilder_export_built_game(d.as_ptr(), buf.as_mut_ptr(), 64) },
        -4,
        "no title_id row yet"
    );
    std::fs::write(
        f.docs.join("profile.tsv"),
        "# x\ntitle_id\t0100dfa027504000\n",
    )
    .unwrap();
    assert_eq!(
        unsafe { ibuilder_export_built_game(d.as_ptr(), buf.as_mut_ptr(), 64) },
        0
    );
    assert_eq!(text(&buf), "0100DFA027504000");
}

#[test]
fn plan_then_adhoc_ipa_with_callbacks() {
    let _one_at_a_time = lock_serial();
    let f = fixture("ffi-adhoc", "sparse");
    // a real DMSRC002 descriptor: the plan reads it for the container it names
    let sc = ibuilder_nup::romfs_nca::Sidecar {
        flags: 0,
        title_id: 0x0100DFA027504000,
        logical_len: 1000,
        tables: (0, 100),
        tables_sha256: [0; 32],
        container: "games/Grizzy.nsp".into(),
        update_container: None,
        program: "p.nca".into(),
        update: None,
        segments: vec![ibuilder_nup::romfs_nca::Segment {
            img_off: 32,
            len: 1000,
            logical_off: 0,
        }],
    };
    std::fs::write(f.docs.join("extract/RomFS.img.src"), sc.encode().unwrap()).unwrap();
    let mut keep = Strings(vec![]);
    let log: Mutex<Vec<String>> = Mutex::new(vec![]);
    let prog: Mutex<Vec<(String, f64)>> = Mutex::new(vec![]);
    let mut o = opts(&f, &mut keep);
    o.log = Some(log_cb);
    o.log_user = &log as *const _ as *mut c_void;
    o.progress = Some(progress_cb);
    o.progress_user = &prog as *const _ as *mut c_void;
    o.free_bytes = 1 << 40;

    let mut buf = vec![0 as c_char; 8192];
    let n = unsafe { ibuilder_export_plan(&o, buf.as_mut_ptr(), 8192) };
    assert!(n > 0, "{}", text(&buf));
    let plan = text(&buf);
    for k in [
        "ipa=",
        "bundle_id=dev.ibuildernx.game.0100dfa027504000",
        "total=",
        "needed=",
        "romfs_kind=descriptor2",
        "romfs_image_len=1000240",
    ] {
        assert!(
            plan.lines().any(|l| l.starts_with(k)),
            "plan lacks {k}:\n{plan}"
        );
    }
    assert!(
        plan.lines().any(|l| l == "containers=games/Grizzy.nsp"),
        "{plan}"
    );
    assert!(
        plan.contains("warning: le jeu n'est pas dans l'IPA : placez games/Grizzy.nsp"),
        "{plan}"
    );
    assert!(
        !f.out
            .join("Grizzy and the Lemmings - Crazy Party.ipa")
            .exists(),
        "a plan writes nothing"
    );

    let rc = unsafe { ibuilder_export_ipa(&o, buf.as_mut_ptr(), 8192) };
    assert_eq!(rc, 0, "{}", text(&buf));
    let rep = text(&buf);
    assert!(
        rep.lines()
            .any(|l| l.starts_with("ipa=") && l.ends_with(".ipa")),
        "{rep}"
    );
    assert_eq!(
        rep.lines().filter(|l| l.starts_with("signed\t")).count(),
        4,
        "{rep}"
    );
    assert!(rep.contains("adhoc(ibuilder-sign"));
    assert!(
        f.out
            .join("Grizzy and the Lemmings - Crazy Party.ipa")
            .is_file()
    );
    let log = log.lock().unwrap();
    assert!(
        log.iter()
            .any(|l| l.contains("signé ad hoc, sans certificat")),
        "{log:?}"
    );
    assert!(log.iter().any(|l| l.contains("terminé")), "{log:?}");
    let prog = prog.lock().unwrap();
    assert!(
        prog.iter().any(|(p, _)| p == "signature")
            && prog.iter().any(|(p, f)| p == "archive" && *f > 0.99),
        "{prog:?}"
    );
}

#[test]
fn identity_mode_goes_through_the_c_signer() {
    let _one_at_a_time = lock_serial();
    let f = sparse_fixture("ffi-identity");
    let mut keep = Strings(vec![]);
    let mut o = opts(&f, &mut keep);
    o.flags = EXPORT_IDENTITY;
    o.sign = Some(sign_ok);
    let mut buf = vec![0 as c_char; 8192];
    assert_eq!(
        unsafe { ibuilder_export_ipa(&o, buf.as_mut_ptr(), 8192) },
        0,
        "{}",
        text(&buf)
    );
    let rep = text(&buf);
    assert_eq!(
        rep.lines()
            .filter(|l| l.starts_with("signed\t") && l.ends_with("device(zsign, in-memory .p12)"))
            .count(),
        4,
        "{rep}"
    );
    let z = Zip::open(&f.out.join("Grizzy and the Lemmings - Crazy Party.ipa"));
    for name in z
        .names()
        .into_iter()
        .filter(|n| n.ends_with("/HyperCore") || n.ends_with("DmGameProbe"))
    {
        assert!(
            ibuilder_sign::verify_bytes(&z.read(name)).unwrap().matches,
            "{name}"
        );
    }
}

#[test]
fn identity_without_a_certificate_fails_with_the_reason_and_leaves_nothing() {
    let _one_at_a_time = lock_serial();
    let f = sparse_fixture("ffi-nocert");
    let mut keep = Strings(vec![]);
    let mut o = opts(&f, &mut keep);
    o.flags = EXPORT_IDENTITY;
    o.sign = Some(sign_no_cert);
    let mut buf = vec![0 as c_char; 8192];
    assert_eq!(
        unsafe { ibuilder_export_ipa(&o, buf.as_mut_ptr(), 8192) },
        -4
    );
    let why = text(&buf);
    assert!(
        why.contains("aucun certificat dans le Keychain") && why.contains("Réglages › Certificat"),
        "{why}"
    );
    assert!(!f.out.exists() || std::fs::read_dir(&f.out).unwrap().count() == 0);
    // identity asked, no signer given
    o.sign = None;
    assert_eq!(
        unsafe { ibuilder_export_ipa(&o, buf.as_mut_ptr(), 8192) },
        -4
    );
    assert!(text(&buf).contains("signeur"), "{}", text(&buf));
}

#[test]
fn bad_arguments_and_room() {
    let _one_at_a_time = lock_serial();
    let f = sparse_fixture("ffi-args");
    let mut buf = vec![0 as c_char; 512];
    assert_eq!(
        unsafe { ibuilder_export_plan(std::ptr::null(), buf.as_mut_ptr(), 512) },
        -1
    );
    let mut keep = Strings(vec![]);
    let mut o = opts(&f, &mut keep);
    o.struct_size = 8;
    assert_eq!(
        unsafe { ibuilder_export_ipa(&o, buf.as_mut_ptr(), 512) },
        -1
    );
    o.struct_size = std::mem::size_of::<ExportOptions>() as u32;
    o.free_bytes = 1000;
    assert_eq!(
        unsafe { ibuilder_export_ipa(&o, buf.as_mut_ptr(), 512) },
        -4
    );
    assert!(text(&buf).contains("espace insuffisant"), "{}", text(&buf));
}

unsafe extern "C" fn cancel_on_signature(
    _u: *mut c_void,
    _k: c_int,
    _n: c_int,
    t: *const c_char,
    _f: f64,
) {
    if unsafe { CStr::from_ptr(t) }.to_str() == Ok("signature") {
        ibuilder_export_cancel();
    }
}

#[test]
fn cancel_from_a_callback_ends_the_export() {
    let _one_at_a_time = lock_serial();
    let f = sparse_fixture("ffi-cancel");
    let mut keep = Strings(vec![]);
    let mut o = opts(&f, &mut keep);
    o.progress = Some(cancel_on_signature);
    let mut buf = vec![0 as c_char; 512];
    assert_eq!(
        unsafe { ibuilder_export_ipa(&o, buf.as_mut_ptr(), 512) },
        -4
    );
    assert!(text(&buf).contains("annulé"), "{}", text(&buf));
    assert!(
        std::fs::read_dir(&f.out).unwrap().count() == 0,
        "nothing left behind"
    );
}

#[test]
fn cancel_persists_across_full_image_and_ipa_until_reset() {
    let _one_at_a_time = lock_serial();
    let f = sparse_fixture("ffi-cancel-persist");
    let mut keep = Strings(vec![]);
    let o = opts(&f, &mut keep);
    let d = cs(f.docs.to_str().unwrap());
    let img = cs(f.root.join("full.img").to_str().unwrap());
    let mut buf = vec![0 as c_char; 512];

    // Cancel raised before ibuilder_export_full_image must NOT be cleared at entry.
    ibuilder_export_cancel();
    let rc_full = unsafe {
        ibuilder_export_full_image(
            d.as_ptr(),
            img.as_ptr(),
            None,
            std::ptr::null_mut(),
            None,
            std::ptr::null_mut(),
            buf.as_mut_ptr(),
            512,
        )
    };
    assert_eq!(rc_full, -4);
    assert!(text(&buf).contains("annulé"), "{}", text(&buf));

    // And it must still be active when ibuilder_export_ipa is entered next.
    let rc_ipa = unsafe { ibuilder_export_ipa(&o, buf.as_mut_ptr(), 512) };
    assert_eq!(rc_ipa, -4);
    assert!(text(&buf).contains("annulé"), "{}", text(&buf));
    assert!(!f.out.exists() || std::fs::read_dir(&f.out).unwrap().count() == 0);

    // Explicit session reset allows the next export to succeed.
    ibuilder_export_reset_cancel();
    let mut big = vec![0 as c_char; 8192];
    assert_eq!(
        unsafe { ibuilder_export_ipa(&o, big.as_mut_ptr(), 8192) },
        0,
        "{}",
        text(&big)
    );
}

#[test]
fn full_image_reports_progress_callback() {
    let _one_at_a_time = lock_serial();
    let f = fixture("ffi-full-prog", "sparse");
    let keys = hc_vfs::testgen::keys();
    let rom = hc_vfs::testgen::romfs(&[("payload.bin", vec![0xABu8; 64 * 1024])], &[]);
    let nsp_bytes = hc_vfs::testgen::pfs0(&[(
        "00000000000000000000000000000000.nca",
        hc_vfs::testgen::program_nca(hc_vfs::testgen::exefs(b"NSO0_PROG"), &rom),
    )]);
    let games_dir = f.docs.join("games");
    std::fs::create_dir_all(&games_dir).unwrap();
    let container = games_dir.join("Demo.nsp");
    std::fs::write(&container, &nsp_bytes).unwrap();
    let keys_path = f.root.join("prod.keys");
    std::fs::write(&keys_path, hc_vfs::testgen::keys_text()).unwrap();
    let keys_c = cs(keys_path.to_str().unwrap());
    assert_eq!(
        unsafe { ibuilder_ffi::direct::ibuilder_direct_set_keys(keys_c.as_ptr()) },
        0
    );

    // Write a real DMSRC002 descriptor under docs/extract/RomFS.img(.src).
    let img_desc = f.docs.join("extract/RomFS.img");
    ibuilder_nup::romfs_nca::write_descriptor(
        &f.docs,
        &container,
        None,
        &keys,
        &img_desc,
        &ibuilder_nup::romfs_nca::DescriptorOptions::default(),
    )
    .unwrap();

    let out_full = f.root.join("full_out.img");
    let d = cs(f.docs.to_str().unwrap());
    let img = cs(out_full.to_str().unwrap());
    let prog: Mutex<Vec<(String, f64)>> = Mutex::new(vec![]);
    let mut buf = vec![0 as c_char; 1024];
    let rc = unsafe {
        ibuilder_export_full_image(
            d.as_ptr(),
            img.as_ptr(),
            None,
            std::ptr::null_mut(),
            Some(progress_cb),
            &prog as *const _ as *mut c_void,
            buf.as_mut_ptr(),
            1024,
        )
    };
    assert_eq!(rc, 0, "{}", text(&buf));
    let events = prog.lock().unwrap();
    assert!(
        events.iter().any(|(p, f)| p == "romfs" && *f <= 0.01),
        "expected initial romfs progress: {events:?}"
    );
    assert!(
        events.iter().any(|(p, f)| p == "romfs" && *f >= 0.99),
        "expected final romfs progress: {events:?}"
    );
}

#[test]
fn full_image_refuses_what_is_not_a_descriptor() {
    let _one_at_a_time = lock_serial();
    let f = fixture("ffi-full", "full");
    let d = cs(f.docs.to_str().unwrap());
    let img = cs(f.root.join("full.img").to_str().unwrap());
    let mut buf = vec![0 as c_char; 512];
    let rc = unsafe {
        ibuilder_export_full_image(
            d.as_ptr(),
            img.as_ptr(),
            None,
            std::ptr::null_mut(),
            None,
            std::ptr::null_mut(),
            buf.as_mut_ptr(),
            512,
        )
    };
    assert_eq!(rc, -4);
    assert!(text(&buf).contains("DirectArchive"), "{}", text(&buf));
}

/// The shared fixture's sparse game, with a real DMSRC002 descriptor: the export refuses a DMROMFS2 base whose descriptor it cannot read (the
/// exported app would not know where to read the game), and the shared fixture only writes a placeholder.
fn sparse_fixture(name: &str) -> Fixture {
    let f = fixture(name, "sparse");
    std::fs::write(
        f.docs.join("extract/RomFS.img.src"),
        sidecar2("games/Grizzy.nsp"),
    )
    .unwrap();
    f
}

fn sidecar2(container: &str) -> Vec<u8> {
    ibuilder_nup::romfs_nca::Sidecar {
        flags: 0,
        title_id: 0x0100DFA027504000,
        logical_len: 1000,
        tables: (0, 100),
        tables_sha256: [0; 32],
        container: container.into(),
        update_container: None,
        program: "p.nca".into(),
        update: None,
        segments: vec![ibuilder_nup::romfs_nca::Segment {
            img_off: 32,
            len: 1000,
            logical_off: 0,
        }],
    }
    .encode()
    .unwrap()
}

/// The `containers=` line of the plan is what the exported IPA's manifest says the app needs beside it, for the base game AND the add-ons: one computation
/// (`required_containers`) for the plan and the export, and only the add-ons the export packs sparse (a full add-on image is in the IPA, its container is not needed).
#[test]
fn the_plans_containers_are_the_manifests_with_add_ons() {
    let _one_at_a_time = lock_serial();
    for flags in [0, EXPORT_NO_ROMFS] {
        let f = fixture(&format!("ffi-aoc-{flags}"), "sparse");
        std::fs::write(
            f.docs.join("extract/RomFS.img.src"),
            sidecar2("games/Grizzy.nsp"),
        )
        .unwrap();
        let aoc = f.docs.join("games").join(TID).join("aoc");
        std::fs::create_dir_all(&aoc).unwrap();
        // a DirectArchive add-on (packed sparse): its container must be beside the app
        let (idx_off, idx) = (64u64, [9u8; 16]);
        let mut v = b"DMROMFS2".to_vec();
        v.extend_from_slice(&idx_off.to_le_bytes());
        v.extend_from_slice(&(idx.len() as u64).to_le_bytes());
        v.resize(idx_off as usize, 0);
        v.extend_from_slice(&idx);
        std::fs::write(aoc.join("d1.img"), v).unwrap();
        std::fs::write(aoc.join("d1.img.src"), sidecar2("games/DLC1.nsp")).unwrap();
        // a full add-on image (copied whole) whose descriptor still names a container: not needed
        std::fs::write(
            aoc.join("d2.img"),
            [b"DMROMFS1".as_slice(), &[0u8; 40]].concat(),
        )
        .unwrap();
        std::fs::write(aoc.join("d2.img.src"), sidecar2("games/DLC2.nsp")).unwrap();

        let mut keep = Strings(vec![]);
        let mut o = opts(&f, &mut keep);
        o.flags = flags;
        o.free_bytes = 1 << 40;
        let mut buf = vec![0 as c_char; 8192];
        let n = unsafe { ibuilder_export_plan(&o, buf.as_mut_ptr(), 8192) };
        assert!(n > 0, "{}", text(&buf));
        let plan = text(&buf);
        let planned = plan
            .lines()
            .find_map(|l| l.strip_prefix("containers="))
            .unwrap_or_else(|| panic!("{plan}"))
            .to_string();
        assert_eq!(
            planned, "games/Grizzy.nsp;games/DLC1.nsp",
            "flags {flags:#x}: {plan}"
        );

        let rc = unsafe { ibuilder_export_ipa(&o, buf.as_mut_ptr(), 8192) };
        assert_eq!(rc, 0, "{}", text(&buf));
        let ipa = Zip::open(&f.out.join("Grizzy and the Lemmings - Crazy Party.ipa"));
        let name = ipa
            .names()
            .into_iter()
            .find(|n| n.ends_with("/manifest.tsv"))
            .expect("a manifest")
            .to_string();
        let manifest = String::from_utf8(ipa.read(&name)).unwrap();
        let row = |k: &str| {
            manifest
                .lines()
                .find_map(|l| l.strip_prefix(&format!("{k}\t")))
                .map(str::to_string)
        };
        assert_eq!(
            row("containers").as_deref(),
            Some(planned.as_str()),
            "{manifest}"
        );
        let sparse = row("aoc_sparse").unwrap_or_default();
        assert!(
            sparse.contains("aoc/d1.img:") && !sparse.contains("d2.img"),
            "{manifest}"
        );
        assert!(
            ipa.names()
                .iter()
                .any(|n| n.ends_with(&format!("documents/games/{TID}/aoc/d2.img"))),
            "the full add-on image is in the IPA"
        );
    }
}

#[test]
fn cancel_during_c_signer_ends_export_as_cancelled() {
    unsafe extern "C" fn sign_and_cancel(
        _u: *mut c_void,
        _d: *const c_char,
        _e: *const c_char,
        _m: *mut c_char,
        _mc: c_int,
        _i: *mut c_char,
        _ic: c_int,
        err: *mut c_char,
        ecap: c_int,
    ) -> c_int {
        assert_eq!(ibuilder_export_is_cancelled(), 0);
        ibuilder_export_cancel();
        assert_eq!(
            ibuilder_export_is_cancelled(),
            1,
            "is_cancelled must report 1 while export is active and cancelled"
        );
        put(err, ecap, "signing cancelled");
        21
    }

    let _one_at_a_time = lock_serial();
    let f = sparse_fixture("ffi-sign-cancel");
    let mut keep = Strings(vec![]);
    let mut o = opts(&f, &mut keep);
    o.flags = EXPORT_IDENTITY;
    o.sign = Some(sign_and_cancel);
    let mut buf = vec![0 as c_char; 8192];
    let rc = unsafe { ibuilder_export_ipa(&o, buf.as_mut_ptr(), 8192) };
    assert_eq!(rc, -4);
    let why = text(&buf);
    assert!(
        why.contains("export annulé") && !why.contains("le signeur a refusé"),
        "expected clean cancel message, got: {why}"
    );
    assert!(
        std::fs::read_dir(&f.out).unwrap().next().is_none(),
        "no partial IPA left on cancel during signing"
    );
    // Once export exits, ibuilder_export_is_cancelled() must drop back to 0 so later non-export signings are unaffected.
    assert_eq!(ibuilder_export_is_cancelled(), 0);
}

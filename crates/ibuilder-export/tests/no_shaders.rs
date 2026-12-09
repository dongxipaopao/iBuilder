//! « Exporter sans les shaders »: the library (11 GB for Ocarina of Time) stays out of the IPA, its small tables travel, the manifest says so.
mod common;

use common::*;
use ibuilder_export::{Error, Request, Romfs, Signing, export, plan};
use std::fs;

const APP: &str = "Payload/Grizzy and the Lemmings - Crazy Party.app/";

fn request(f: &Fixture, include_shaders: bool) -> Request<'_> {
    Request {
        app_bundle: &f.app,
        documents: &f.docs,
        out_dir: &f.out,
        title_id: TID,
        game_name: "Grizzy and the Lemmings - Crazy Party",
        shader_pack: &f.pack,
        romfs: Romfs::Reference,
        icons: vec![],
        keep_bridge: false,
        bundle_id: None,
        containers: vec!["games/Grizzy.nsp".into()],
        free_bytes: None,
        expected_framework_id: None,
        host_sha: None,
        host_label: None,
        include_shaders,
        include_romfs: true,
        entitlement_mask: None,
        aoc_full: Vec::new(),
        target_tvos: false,
    }
}

fn run(r: &Request<'_>) -> Result<ibuilder_export::Report, Error> {
    export(r, &Signing::Adhoc, &mut |_| {}, &|| false)
}

fn manifest_of(z: &Zip) -> String {
    String::from_utf8(z.read(&format!("{APP}ExportedGame/manifest.tsv"))).unwrap()
}

/// the library's small tables beside its big image (what the pipeline's installed pack holds)
fn add_pack_tables(f: &Fixture) {
    write(
        f.pack.join("shader_map.tsv"),
        "package\tindex\tstage\tdm_ctl_sha16\tsource\na\t0\tv\tx\ty\na\t1\tf\tx\ty\n",
    );
    write(f.pack.join("pso_manifest.tsv"), "G\t1\n");
    write(f.pack.join("shader_seen.tsv"), "x\n");
    write(f.pack.join("pack.txt"), "game\tx\n");
    write(f.pack.join("b-6c53446391cc/sub/one.msl"), vec![1u8; 5000]);
    write(f.pack.join("huge-not-a-table.bin"), vec![2u8; 1000]);
}

/// the bytes of the pack's files that are not the small tables
fn library_bytes(f: &Fixture) -> u64 {
    fn walk(d: &std::path::Path, top: bool, out: &mut u64) {
        for e in fs::read_dir(d).unwrap().flatten() {
            let p = e.path();
            if p.is_dir() {
                walk(&p, false, out);
                continue;
            }
            let name = e.file_name().to_string_lossy().into_owned();
            let table = top
                && [
                    "shader_map.tsv",
                    "pso_manifest.tsv",
                    "shader_seen.tsv",
                    "pack.txt",
                ]
                .contains(&name.as_str());
            if !table {
                *out += e.metadata().unwrap().len();
            }
        }
    }
    let mut n = 0;
    walk(&f.pack, true, &mut n);
    n
}

#[test]
fn the_default_export_says_its_shaders_are_present() {
    let f = fixture("shaders-present", "sparse");
    add_pack_tables(&f);
    let rep = run(&request(&f, true)).unwrap();
    let z = Zip::open(&rep.ipa);
    let man = manifest_of(&z);
    assert!(man.lines().any(|l| l == "shaders\tpresent"), "{man}");
    assert!(!man.contains("shaders_omitted_bytes"));
    for n in ["pack/b-6c53446391cc.img", "pack/shader_map.tsv"] {
        assert!(
            z.entries.contains_key(&format!("{APP}ExportedGame/{n}")),
            "{n}"
        );
    }
    assert!(
        !z.names()
            .iter()
            .any(|n| n.contains("ExportedGame/shader-tables/")),
        "no side copy of the tables when the library travels"
    );
    assert_eq!(rep.sizes.shaders_omitted, 0);
}

#[test]
fn plan_without_romfs_omits_full_dmromfs1_image() {
    let f = fixture("no-romfs-full", "full");
    let mut r = request(&f, true);
    r.include_romfs = false;
    let rep = run(&r).unwrap();
    let z = Zip::open(&rep.ipa);
    let man = manifest_of(&z);
    assert!(man.lines().any(|l| l == "romfs\tabsent"), "{man}");
    assert_eq!(rep.sizes.romfs, 0);
    assert!(rep.sizes.romfs_omitted > 0);
    assert!(
        !z.entries
            .contains_key(&format!("{APP}ExportedGame/extract/RomFS.img"))
    );
}

#[test]
fn plan_without_romfs_preserves_directarchive_descriptor() {
    let f = fixture("no-romfs-sparse", "sparse");
    let mut r = request(&f, true);
    r.include_romfs = false;
    let rep = run(&r).unwrap();
    let z = Zip::open(&rep.ipa);
    let man = manifest_of(&z);
    assert!(man.lines().any(|l| l == "romfs\treference"), "{man}");
    assert!(rep.sizes.romfs > 0);
    assert_eq!(rep.sizes.romfs_omitted, 0);
    assert!(
        z.entries
            .contains_key(&format!("{APP}ExportedGame/extract/RomFS.img.sparse"))
    );
    assert!(
        z.entries
            .contains_key(&format!("{APP}ExportedGame/extract/RomFS.img.src"))
    );
}

/// « Sans RomFS.img » for a .nsp/.xci game: the full image is written beside the IPA (with the keys of the app that exports),
/// so the exported app asks only for that RomFS.img, never the container nor prod.keys.
#[test]
fn without_romfs_a_directarchive_game_with_a_full_image_needs_no_container() {
    let f = fixture("no-romfs-sparse-full", "sparse");
    let beside = f.out.join("RomFS-beside/RomFS.img");
    let mut img = b"DMROMFS1".to_vec();
    img.extend(vec![7u8; 4096]);
    write(&beside, &img);
    let mut r = request(&f, true);
    r.romfs = Romfs::Full(beside.clone());
    r.include_romfs = false;
    let rep = run(&r).unwrap();
    let z = Zip::open(&rep.ipa);
    let man = manifest_of(&z);
    assert!(man.lines().any(|l| l == "romfs\tabsent"), "{man}");
    assert!(
        man.lines()
            .any(|l| l == format!("romfs_omitted_bytes\t{}", img.len())),
        "{man}"
    );
    assert!(
        !man.lines().any(|l| l.starts_with("containers\t")),
        "no container to place: {man}"
    );
    assert_eq!(rep.sizes.romfs, 0);
    assert_eq!(rep.sizes.romfs_omitted, img.len() as u64);
    assert!(
        !z.names()
            .iter()
            .any(|n| n.contains("ExportedGame/extract/RomFS.img")),
        "neither image, index nor descriptor travels"
    );

    // a « full » image that is not one is refused, not shipped as absent
    write(&beside, b"DMROMFS2-not-a-full-image");
    assert!(run(&r).is_err());
}

#[test]
fn sparse_dmromfs2_aoc_image_is_packed_as_sparse_and_full_omits_containers() {
    let f = fixture("sparse-aoc-and-full", "full");
    let aoc = f.docs.join("games").join(TID).join("aoc");
    fs::create_dir_all(&aoc).unwrap();
    let aoc_img = aoc.join("1.img");
    {
        use std::io::{Seek, SeekFrom, Write};
        let total_len: u64 = 32 * 1024 * 1024;
        let idx = vec![0xA5u8; 128];
        let idx_off = total_len - idx.len() as u64;
        let mut head = [0u8; 32];
        head[..8].copy_from_slice(b"DMROMFS2");
        head[8..16].copy_from_slice(&idx_off.to_le_bytes());
        head[16..24].copy_from_slice(&(idx.len() as u64).to_le_bytes());
        let mut file = fs::File::create(&aoc_img).unwrap();
        file.set_len(total_len).unwrap();
        file.write_all(&head).unwrap();
        file.seek(SeekFrom::Start(idx_off)).unwrap();
        file.write_all(&idx).unwrap();
    }
    write(aoc.join("1.img.src"), b"DMSRC002");

    let mut r = request(&f, true);
    r.romfs = Romfs::Full(f.docs.join("extract/RomFS.img"));
    let rep = run(&r).unwrap();
    let z = Zip::open(&rep.ipa);
    let man = manifest_of(&z);
    assert!(z.entries.contains_key(&format!(
        "{APP}ExportedGame/aoc-sparse/games/{TID}/aoc/1.img.sparse"
    )));
    assert!(!z.entries.contains_key(&format!(
        "{APP}ExportedGame/documents/games/{TID}/aoc/1.img.sparse"
    )));
    assert!(!z.entries.contains_key(&format!(
        "{APP}ExportedGame/documents/games/{TID}/aoc/1.img"
    )));
    assert!(
        man.lines()
            .any(|l| l == format!("aoc_sparse\tgames/{TID}/aoc/1.img:33554432:33554304")),
        "{man}"
    );
    assert!(
        man.lines().any(|l| l == "containers\tgames/Grizzy.nsp"),
        "{man}"
    );

    // Also verify `absent` (no RomFS.img) with sparse AOC preserves aoc_sparse + containers
    let mut r_abs = request(&f, true);
    r_abs.romfs = Romfs::Full(f.docs.join("extract/RomFS.img"));
    r_abs.include_romfs = false;
    let rep_abs = run(&r_abs).unwrap();
    let z_abs = Zip::open(&rep_abs.ipa);
    let man_abs = manifest_of(&z_abs);
    assert!(man_abs.lines().any(|l| l == "romfs\tabsent"), "{man_abs}");
    assert!(
        man_abs
            .lines()
            .any(|l| l == format!("aoc_sparse\tgames/{TID}/aoc/1.img:33554432:33554304")),
        "{man_abs}"
    );
    assert!(
        man_abs.lines().any(|l| l == "containers\tgames/Grizzy.nsp"),
        "{man_abs}"
    );

    // The add-on written whole (`aoc_full`): the full image travels as the add-on, no sparse piece, no descriptor, no container to place
    let full_aoc = f.out.join(".aoc-test/aoc/1.img");
    let mut full_bytes = b"DMROMFS1".to_vec();
    full_bytes.extend(vec![9u8; 2048]);
    write(&full_aoc, &full_bytes);
    let mut r_full = request(&f, true);
    r_full.romfs = Romfs::Full(f.docs.join("extract/RomFS.img"));
    r_full.include_romfs = false;
    r_full.containers = vec![];
    r_full.aoc_full = vec![("aoc/1.img".into(), full_aoc.clone())];
    let rep_full = run(&r_full).unwrap();
    let z_full = Zip::open(&rep_full.ipa);
    let man_full = manifest_of(&z_full);
    assert_eq!(
        z_full.read(&format!(
            "{APP}ExportedGame/documents/games/{TID}/aoc/1.img"
        )),
        full_bytes
    );
    for n in [
        format!("{APP}ExportedGame/aoc-sparse/games/{TID}/aoc/1.img.sparse"),
        format!("{APP}ExportedGame/documents/games/{TID}/aoc/1.img.src"),
    ] {
        assert!(!z_full.entries.contains_key(&n), "{n}");
    }
    assert!(!man_full.contains("aoc_sparse"), "{man_full}");
    assert!(
        !man_full.lines().any(|l| l.starts_with("containers\t")),
        "{man_full}"
    );

    // Without AOC sparse and with Romfs::Full, containers must NOT be emitted
    fs::remove_dir_all(&aoc).unwrap();
    let rep2 = run(&r).unwrap();
    let z2 = Zip::open(&rep2.ipa);
    let man2 = manifest_of(&z2);
    assert!(
        !man2.lines().any(|l| l.starts_with("containers\t")),
        "{man2}"
    );
}

#[test]
fn an_export_without_shaders_leaves_the_library_out_and_keeps_its_small_tables() {
    let f = fixture("no-shaders", "sparse");
    add_pack_tables(&f);
    let lib = library_bytes(&f);
    assert_eq!(lib, 70_000 + 5_000 + 1_000);
    let p_with = plan(&request(&f, true)).unwrap();
    let p_without = plan(&request(&f, false)).unwrap();
    // the plan weighs both ways, whichever one it was asked for
    assert_eq!(p_with.sizes.shaders_omitted, 0);
    assert!(p_with.sizes.shaders >= lib);
    assert_eq!(p_without.sizes.shaders, 0);
    assert_eq!(p_without.sizes.shaders_omitted, lib);
    // the same two sizes either way, to the few manifest rows that differ
    let near = |a: u64, b: u64| a.abs_diff(b) < 200;
    assert!(near(
        p_with.total_with_shaders(),
        p_without.total_with_shaders()
    ));
    assert!(near(
        p_with.total_without_shaders(),
        p_without.total_without_shaders()
    ));
    assert_eq!(p_without.sizes.total, p_without.total_without_shaders());
    assert!(p_without.total_with_shaders() >= p_without.sizes.total + lib);

    let rep = run(&request(&f, false)).unwrap();
    let z = Zip::open(&rep.ipa);
    let names = z.names();
    assert!(
        !names.iter().any(|n| n.contains("ExportedGame/pack")),
        "no library entry at all: {names:?}"
    );
    for t in [
        "shader_map.tsv",
        "pso_manifest.tsv",
        "shader_seen.tsv",
        "pack.txt",
    ] {
        assert!(
            z.entries
                .contains_key(&format!("{APP}ExportedGame/shader-tables/{t}")),
            "missing {t}"
        );
    }
    assert!(!z.entries.contains_key(&format!(
        "{APP}ExportedGame/shader-tables/huge-not-a-table.bin"
    )));
    let man = manifest_of(&z);
    assert!(man.lines().any(|l| l == "shaders\tabsent"), "{man}");
    assert!(
        man.lines()
            .any(|l| l == format!("shaders_omitted_bytes\t{lib}")),
        "{man}"
    );
    assert!(man.lines().any(|l| l == "shader_map_rows\t2"), "{man}");
    assert!(
        man.lines()
            .any(|l| l == "shader_pack\tshaders/classic_v1/0100DFA027504000"),
        "the player still knows where its library goes: {man}"
    );
    assert!(
        rep.warnings.iter().any(|w| w.contains("shaders.tar")),
        "{:?}",
        rep.warnings
    );
    // the rest of the player is the same one
    for n in [
        "Frameworks/DmGameProbe.framework/DmGameProbe",
        "ExportedGame/extract/flat/main.patched.bin",
        "ExportedGame/extract/RomFS.img.sparse",
        "ExportedGame/documents/profile.tsv",
    ] {
        assert!(z.entries.contains_key(&format!("{APP}{n}")), "missing {n}");
    }
    assert!(rep.sizes.total + lib <= p_with.sizes.total + 200);
}

#[test]
fn an_export_without_shaders_does_not_need_a_library_on_disk() {
    let f = fixture("no-shaders-no-lib", "sparse");
    fs::remove_dir_all(&f.pack).unwrap();
    // with the library asked for, the missing folder still refuses
    assert!(matches!(run(&request(&f, true)), Err(Error::Missing(_))));
    let rep = run(&request(&f, false)).unwrap();
    let z = Zip::open(&rep.ipa);
    let man = manifest_of(&z);
    assert!(man.lines().any(|l| l == "shaders\tabsent"));
    assert!(
        man.lines().any(|l| l == "shaders_omitted_bytes\t0"),
        "{man}"
    );
    assert!(!man.contains("shader_map_rows"));
}

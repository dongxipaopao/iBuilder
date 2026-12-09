//! `ibuilder-export`: the exporter from a shell (the Mac harness; the app calls `ibuilder_export_ipa` instead).
//!
//!   ibuilder-export --app <HyperCore.app> --docs <Documents> --out <dir> --tid <ID> --name <Name> --pack <shader pack dir>
//!                   [--full <DMROMFS1 image>] [--icon-2x <png> --icon-3x <png>] [--keep-bridge] [--plan]
//!                   [--adhoc | --p12 <file> --p12-pass-env <VAR> [--entitlements <plist>]]
//!
//! `--p12` signs through the system's `codesign` with the `.p12` imported into a throwaway keychain (a stand-in for the app's
//! zsign signer); the passphrase is read from the named environment variable and never printed.
use ibuilder_export::{Request, Romfs, Signing, export, plan};
use std::path::PathBuf;

#[path = "../../tests/common/p12.rs"]
mod p12;

fn main() {
    let mut args = std::env::args().skip(1);
    let (mut app, mut docs, mut out, mut tid, mut name, mut pack) =
        (None, None, None, None, None, None);
    let (mut full, mut i2, mut i3, mut keep, mut only_plan) = (None, None, None, false, false);
    let mut no_shaders = false;
    let (mut p12f, mut pass_env, mut ents) = (None, None, None);
    while let Some(a) = args.next() {
        let mut val = || {
            args.next()
                .unwrap_or_else(|| die(&format!("{a} needs a value")))
        };
        match a.as_str() {
            "--app" => app = Some(PathBuf::from(val())),
            "--docs" => docs = Some(PathBuf::from(val())),
            "--out" => out = Some(PathBuf::from(val())),
            "--tid" => tid = Some(val()),
            "--name" => name = Some(val()),
            "--pack" => pack = Some(PathBuf::from(val())),
            "--full" => full = Some(PathBuf::from(val())),
            "--icon-2x" => i2 = Some(PathBuf::from(val())),
            "--icon-3x" => i3 = Some(PathBuf::from(val())),
            "--keep-bridge" => keep = true,
            "--no-shaders" => no_shaders = true,
            "--plan" => only_plan = true,
            "--adhoc" => {}
            "--p12" => p12f = Some(PathBuf::from(val())),
            "--p12-pass-env" => pass_env = Some(val()),
            "--entitlements" => ents = Some(PathBuf::from(val())),
            _ => die(&format!("unknown argument {a}")),
        }
    }
    let need = |o: Option<PathBuf>, n: &str| o.unwrap_or_else(|| die(&format!("{n} is required")));
    let (app, docs, out, pack) = (
        need(app, "--app"),
        need(docs, "--docs"),
        need(out, "--out"),
        need(pack, "--pack"),
    );
    let tid = tid.unwrap_or_else(|| die("--tid is required"));
    let name = name.unwrap_or_else(|| tid.clone());
    let mut icons = Vec::new();
    for (n, p) in [("GameIcon60x60@2x.png", i2), ("GameIcon60x60@3x.png", i3)] {
        if let Some(p) = p {
            icons.push((
                n.to_string(),
                std::fs::read(&p).unwrap_or_else(|e| die(&format!("{}: {e}", p.display()))),
            ));
        }
    }
    let req = Request {
        app_bundle: &app,
        documents: &docs,
        out_dir: &out,
        title_id: &tid,
        game_name: &name,
        shader_pack: &pack,
        romfs: full.map(Romfs::Full).unwrap_or(Romfs::Reference),
        icons,
        keep_bridge: keep,
        bundle_id: None,
        containers: vec![],
        free_bytes: None,
        expected_framework_id: None,
        host_sha: None,
        host_label: None,
        include_shaders: !no_shaders,
        include_romfs: true,
        entitlement_mask: None,
        aoc_full: Vec::new(),
        target_tvos: false,
    };
    if only_plan {
        let p = plan(&req).unwrap_or_else(|e| die(&e.to_string()));
        println!(
            "ipa={}\nbundle_id={}\napp={}\ngame={}\nshaders={}\nromfs={}\ntotal={}\nfiles={}",
            p.ipa.display(),
            p.bundle_id,
            p.sizes.app,
            p.sizes.game,
            p.sizes.shaders,
            p.sizes.romfs,
            p.sizes.total,
            p.sizes.files
        );
        for w in &p.warnings {
            println!("warning: {w}");
        }
        return;
    }
    let signer;
    let signing = match p12f {
        None => Signing::Adhoc,
        Some(f) => {
            let var = pass_env.unwrap_or_else(|| die("--p12 needs --p12-pass-env"));
            let pass = std::env::var(&var).unwrap_or_else(|_| die(&format!("{var} is not set")));
            signer = p12::CodesignP12::import(&out.join(".keychain"), &f, &pass, ents)
                .unwrap_or_else(|e| die(&e));
            Signing::Identity(&signer)
        }
    };
    let mut last = 0u64;
    let rep = export(
        &req,
        &signing,
        &mut |p| {
            let pct = (p.done * 100).checked_div(p.total).unwrap_or(100);
            if p.phase == "archive" && pct >= last + 10 {
                last = pct / 10 * 10;
                eprintln!("{} {}%", p.phase, pct);
            }
        },
        &|| false,
    )
    .unwrap_or_else(|e| die(&e.to_string()));
    println!(
        "ipa={}\nsize={}\nbundle_id={}\nentries={}",
        rep.ipa.display(),
        rep.size,
        rep.bundle_id,
        rep.entries
    );
    for (n, id, m) in &rep.signed {
        println!("signed\t{n}\t{id}\t{m}");
    }
    for w in &rep.warnings {
        println!("warning: {w}");
    }
}

fn die(m: &str) -> ! {
    eprintln!("ibuilder-export: {m}");
    std::process::exit(1)
}

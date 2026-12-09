//! Real tooling on a Mac: the ad-hoc bundle is accepted by `codesign --verify --strict --deep`, and the `.p12` mode signs through an
//! identity (a throwaway self-signed certificate generated here with `openssl`, imported into a throwaway keychain: never a real one,
//! never committed). Skipped, with a line saying why, where `cc`, `codesign`, `security` or `openssl` is missing.
#![cfg(target_os = "macos")]
mod common;
#[path = "common/p12.rs"]
mod p12;

use common::*;
use ibuilder_export::{Request, Romfs, Signing, export};
use std::fs;
use std::path::Path;
use std::process::Command;

fn have(tool: &str) -> bool {
    Command::new("/usr/bin/which")
        .arg(tool)
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false)
}

fn sh(cmd: &mut Command) -> String {
    let o = cmd
        .output()
        .unwrap_or_else(|e| panic!("{:?}: {e}", cmd.get_program()));
    let text = format!(
        "{}{}",
        String::from_utf8_lossy(&o.stdout),
        String::from_utf8_lossy(&o.stderr)
    );
    assert!(
        o.status.success(),
        "{:?} {:?} failed: {text}",
        cmd.get_program(),
        cmd.get_args().collect::<Vec<_>>()
    );
    text
}

/// Real arm64 Mach-Os in place of the synthetic ones (codesign refuses a hand-made header).
fn real_machos(f: &Fixture) {
    let src = f.root.join("t.c");
    fs::write(
        &src,
        "int main(void){return 0;}\nint dm_probe(void){return 7;}\n",
    )
    .unwrap();
    let exe = |out: &Path| {
        sh(Command::new("cc")
            .args(["-arch", "arm64", "-Wl,-headerpad,0x4000", "-o"])
            .arg(out)
            .arg(&src));
    };
    let dylib = |out: &Path, id: &str| {
        sh(Command::new("cc")
            .args([
                "-arch",
                "arm64",
                "-dynamiclib",
                "-Wl,-headerpad,0x4000",
                "-install_name",
                id,
                "-o",
            ])
            .arg(out)
            .arg(&src));
    };
    exe(&f.app.join("HyperCore"));
    dylib(
        &f.app.join("host-prebuilt.dylib"),
        "@rpath/host-prebuilt.dylib",
    );
    dylib(
        &f.app.join("Frameworks/OpenSSL.framework/OpenSSL"),
        "@rpath/OpenSSL.framework/OpenSSL",
    );
    dylib(
        &f.docs.join("DmGameProbe.framework/DmGameProbe"),
        "@rpath/DmGameProbe.framework/DmGameProbe",
    );
    // the Xcode linker signs what it writes (ad hoc, linker-signed): strip it as the Xcode product is not, so the exporter's own signature is what is checked
    // (the exporter must also cope with a previous signature, which `cc` leaves here)
}

fn request<'a>(f: &'a Fixture) -> Request<'a> {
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
        containers: vec![],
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

const APP: &str = "Grizzy and the Lemmings - Crazy Party.app";

fn extract(ipa: &Path, to: &Path) {
    sh(Command::new("unzip").arg("-q").arg(ipa).arg("-d").arg(to));
}

#[test]
fn adhoc_bundle_passes_codesign_verify() {
    if !(have("cc") && have("codesign")) {
        ibuilder_testkit::skip("adhoc_bundle_passes_codesign_verify: cc or codesign missing");
        return;
    }
    let f = fixture("mac-adhoc", "sparse");
    real_machos(&f);
    let rep = export(&request(&f), &Signing::Adhoc, &mut |_| {}, &|| false).unwrap();
    let out = f.root.join("unzipped");
    extract(&rep.ipa, &out);
    sh(Command::new("unzip").arg("-tq").arg(&rep.ipa));
    let app = out.join("Payload").join(APP);
    // every Mach-O: ad hoc, the right identifier
    let exe = sh(Command::new("codesign")
        .arg("-dv")
        .arg("--verbose=4")
        .arg(app.join("HyperCore")));
    assert!(
        exe.contains("Identifier=dev.ibuildernx.game.0100dfa027504000"),
        "{exe}"
    );
    assert!(exe.contains("flags=0x2(adhoc)"), "{exe}");
    assert!(exe.contains("Executable Segment flags=0x1"), "{exe}");
    assert!(exe.contains("Sealed Resources"), "{exe}");
    let ents = sh(Command::new("codesign")
        .args(["-d", "--entitlements", ":-"])
        .arg(app.join("HyperCore")));
    assert!(
        ents.contains("com.apple.developer.kernel.increased-memory-limit"),
        "{ents}"
    );
    let fw = sh(Command::new("codesign")
        .arg("-dv")
        .arg(app.join("Frameworks/DmGameProbe.framework/DmGameProbe")));
    assert!(
        fw.contains("Identifier=dev.ibuildernx.game.0100dfa027504000.DmGameProbe"),
        "{fw}"
    );
    // the whole bundle verifies, strictly, nested code included
    let v = Command::new("codesign")
        .args(["--verify", "--strict", "--deep", "--verbose=2"])
        .arg(&app)
        .output()
        .unwrap();
    let text = format!(
        "{}{}",
        String::from_utf8_lossy(&v.stdout),
        String::from_utf8_lossy(&v.stderr)
    );
    assert!(
        v.status.success(),
        "codesign --verify --strict --deep: {text}"
    );
}

#[test]
fn p12_mode_signs_through_the_identity() {
    if !(have("cc") && have("codesign") && have("security") && have("openssl")) {
        ibuilder_testkit::skip(
            "p12_mode_signs_through_the_identity: cc, codesign, security or openssl missing",
        );
        return;
    }
    let f = fixture("mac-p12", "sparse");
    real_machos(&f);
    // a throwaway code-signing certificate (self-signed), made here
    let k = f.root.join("keys");
    fs::create_dir_all(&k).unwrap();
    let ext = k.join("ext.cnf");
    fs::write(&ext, "[req]\ndistinguished_name=dn\nx509_extensions=v3\nprompt=no\n[dn]\nCN=iBuilderNX Export Test\n[v3]\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\nbasicConstraints=critical,CA:false\n").unwrap();
    sh(Command::new("openssl")
        .args([
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-config",
        ])
        .arg(&ext)
        .arg("-keyout")
        .arg(k.join("k.pem"))
        .arg("-out")
        .arg(k.join("c.pem")));
    sh(Command::new("openssl")
        .args([
            "pkcs12",
            "-export",
            "-certpbe",
            "PBE-SHA1-3DES",
            "-keypbe",
            "PBE-SHA1-3DES",
            "-macalg",
            "sha1",
            "-inkey",
        ])
        .arg(k.join("k.pem"))
        .arg("-in")
        .arg(k.join("c.pem"))
        .arg("-out")
        .arg(k.join("t.p12"))
        .args(["-passout", "pass:test-pass"]));
    let signer = match p12::CodesignP12::import(&k, &k.join("t.p12"), "test-pass", None) {
        Ok(s) => s,
        Err(e) => {
            ibuilder_testkit::skip(&format!("p12_mode_signs_through_the_identity: {e}"));
            return;
        }
    };
    // Include a relative symlink in the app bundle so identity signing + strict verification exercise symlink sealing end-to-end.
    std::os::unix::fs::symlink("HyperBuild.plist", f.app.join("link.plist")).unwrap();
    let rep = export(
        &request(&f),
        &Signing::Identity(&signer),
        &mut |_| {},
        &|| false,
    )
    .unwrap();
    let out = f.root.join("unzipped");
    extract(&rep.ipa, &out);
    let app = out.join("Payload").join(APP);
    let seal_xml = fs::read_to_string(app.join("_CodeSignature/CodeResources")).unwrap();
    assert!(
        seal_xml.contains("<key>symlink</key>")
            && seal_xml.contains("<string>HyperBuild.plist</string>"),
        "identity CodeResources must seal symlinks as symlink entries: {seal_xml}"
    );
    for rel in [
        "HyperCore",
        "host-prebuilt.dylib",
        "Frameworks/OpenSSL.framework/OpenSSL",
        "Frameworks/DmGameProbe.framework/DmGameProbe",
    ] {
        let t = sh(Command::new("codesign").arg("-dvv").arg(app.join(rel)));
        assert!(t.contains("Authority=iBuilderNX Export Test"), "{rel}: {t}");
        assert!(!t.contains("flags=0x2(adhoc)"), "{rel}: still ad hoc: {t}");
    }
    let main = sh(Command::new("codesign")
        .arg("-dvv")
        .arg(app.join("HyperCore")));
    assert!(
        main.contains("Identifier=dev.ibuildernx.game.0100dfa027504000"),
        "{main}"
    );
    assert!(
        main.contains("Sealed Resources"),
        "main executable must bind the bundle's CodeResources: {main}"
    );
    let fw_plist =
        fs::read_to_string(app.join("Frameworks/DmGameProbe.framework/Info.plist")).unwrap();
    assert!(
        fw_plist.contains("dev.ibuildernx.game.0100dfa027504000.DmGameProbe"),
        "rewritten framework Info.plist must be shipped and bound: {fw_plist}"
    );
    // the whole identity-signed bundle must verify strictly, nested frameworks and Info.plist included
    let v = Command::new("codesign")
        .args(["--verify", "--deep", "--strict", "--verbose=2"])
        .arg(&app)
        .output()
        .unwrap();
    let text = format!(
        "{}{}",
        String::from_utf8_lossy(&v.stdout),
        String::from_utf8_lossy(&v.stderr)
    );
    assert!(
        v.status.success(),
        "codesign --verify --deep --strict failed on identity-signed IPA: {text}"
    );
    // the passphrase never reached a log line or the report
    let all = format!("{:?}", rep);
    assert!(!all.contains("test-pass"));
    let _ = fs::remove_dir_all(&k);
}

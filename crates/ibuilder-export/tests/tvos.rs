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

    // the manifest says which platform this package is
    let man = String::from_utf8(z.read(&format!("{APP}ExportedGame/manifest.tsv"))).unwrap();
    assert!(
        man.lines().any(|l| l == "platform\ttvos"),
        "manifest lacks platform\\ttvos:\n{man}"
    );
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

//! A built game exported as an IPA: `<Name>.ipa` with `Payload/<Name>.app/`, importable by SideStore / AltStore and by
//! LiveContainer (docs/EXPORT-LIVECONTAINER.md).
//!
//! The game is not a program by itself: it is a dylib (`DmGameProbe.framework`, the engine host with the rewritten game
//! grafted on) that the iBuilderNX app loads and boots in its own process. The exported app is therefore a copy of
//! **this app's bundle** (the executable `HyperCore`, the host, the bundle data) made into a *player*:
//!
//! ```text
//! Payload/<Name>.app/
//!   Info.plist                       its own bundle id (dev.ibuildernx.game.<title id>), name, icon, IBExportedGame
//!   HyperCore, host-prebuilt.dylib, Frameworks/ (OpenSSL, [the shader bridge]), dm/, HyperBuild.plist ...
//!   Frameworks/DmGameProbe.framework the game, loaded from the bundle (every installer signs Frameworks/)
//!   GameIcon60x60@2x.png, @3x.png
//!   ExportedGame/manifest.tsv        what this export is and what it needs (KEY<TAB>value)
//!   ExportedGame/documents/...       small files seeded into Documents at the first launch (stamp, profile, game folder)
//!   ExportedGame/extract/flat/       the rewritten modules and their tables (the boot reads them)
//!   ExportedGame/extract/control.nacp  the game's control data, when extracted (save sizes, error codes, LDN LocalCommunicationId)
//!   ExportedGame/extract/RomFS.img   the game's files, when embedded (full image)
//!   ExportedGame/extract/RomFS.img.sparse + .src   the index and the DirectArchive descriptor, when only referenced
//!   ExportedGame/pack/               the game's shader library (the player clones it into Documents/shaders/<cache>/<id> at its first launch)
//!   ExportedGame/shader-tables/      INSTEAD of pack/, in an export « sans les shaders »: only the library's small tables (manifest: `shaders absent`)
//!   _CodeSignature/CodeResources     the resource seal (ad hoc mode)
//! ```
//!
//! Every Mach-O of the app is signed again: **ad hoc** (`ibuilder-sign`, entitlements reduced to the memory entitlements) or
//! through a [`CodeSigner`] that holds the user's identity (the app plugs the zsign shim in; this crate never sees a key).
//!
//! Nothing is staged in full: only the Mach-Os (signing rewrites them) are copied to a scratch folder; every other file
//! is streamed from where it is into the archive.
#![forbid(unsafe_code)]

pub mod macho;
pub mod plist;
pub mod seal;
pub mod zip;

use plist::Value;
use std::collections::BTreeSet;
use std::fmt;
use std::fs::{self, File};
use std::io::{self, BufWriter, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub use ibuilder_sign::{CodeSigner, Error as SignError, SignReport, SignTarget};

/// The folder of the player's game data inside the bundle.
pub const FOLDER: &str = "ExportedGame";
/// The bundle identifier prefix of an exported game (`<prefix>.<title id, lower case>`).
pub const BUNDLE_ID_PREFIX: &str = "dev.ibuildernx.game";
/// The only entitlements an ad-hoc export keeps (the memory ones the engine needs): everything else is the store's.
pub const KEPT_ENTITLEMENTS: [&str; 3] = [
    "com.apple.developer.kernel.increased-memory-limit",
    "com.apple.developer.kernel.extended-virtual-addressing",
    "com.apple.developer.kernel.increased-debugging-memory-limit",
];
pub const ENT_INCREASED_MEMORY: u32 = 1 << 0;
pub const ENT_EXTENDED_VA: u32 = 1 << 1;
pub const ENT_DEBUG_MEMORY: u32 = 1 << 2;

#[derive(Debug)]
pub enum Error {
    /// Something the export needs is not there: the sentence names it and says what to do.
    Missing(String),
    /// The framework was not built by this app version (it would run an older host).
    Stale(String),
    Unsupported(String),
    Io(String, io::Error),
    Plist(String),
    Sign {
        file: String,
        why: String,
    },
    Space {
        need: u64,
        free: u64,
    },
    Cancelled,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Missing(s) | Error::Stale(s) | Error::Unsupported(s) | Error::Plist(s) => {
                f.write_str(s)
            }
            Error::Io(what, e) => write!(f, "{what}: {e}"),
            Error::Sign { file, why } => write!(f, "signature de {file} : {why}"),
            Error::Space { need, free } => write!(
                f,
                "espace insuffisant : l'export demande environ {need} octets, {free} sont libres"
            ),
            Error::Cancelled => f.write_str("export annulé"),
        }
    }
}
impl std::error::Error for Error {}

pub type Result<T> = std::result::Result<T, Error>;

fn io_err(what: impl Into<String>) -> impl FnOnce(io::Error) -> Error {
    let w = what.into();
    move |e| Error::Io(w, e)
}

/// How the game's files travel.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Romfs {
    /// DirectArchive image: only its index and its descriptor are shipped; the container (`.nsp`, `.xci`, `.nup`) and, for
    /// `.nsp`/`.xci`, `prod.keys` must be put in the player's Documents. A full image on disk is shipped whole anyway.
    Reference,
    /// A full `DMROMFS1` image the caller prepared (the app writes it from the container with the keys it holds): key free,
    /// self-contained, as big as the game's files.
    Full(PathBuf),
}

pub struct Request<'a> {
    /// The running app's `.app` folder (the player's source).
    pub app_bundle: &'a Path,
    /// The app's Documents: where the build left the framework, `extract/`, `profile.tsv`, `games/<id>/`.
    pub documents: &'a Path,
    /// Where `<Name>.ipa` is written (`Documents/Exports`).
    pub out_dir: &'a Path,
    pub title_id: &'a str,
    pub game_name: &'a str,
    /// The folder holding the game's shader library (`Documents/shaders/<cache>/<id>`), inside Documents.
    pub shader_pack: &'a Path,
    pub romfs: Romfs,
    /// `(file name, PNG bytes)` of the home-screen icon (`GameIcon60x60@2x.png` 120 px, `@3x` 180 px). Empty: the app's own.
    pub icons: Vec<(String, Vec<u8>)>,
    /// Keep `RyujinxShaderBridge.framework` (the shader translator, ~35 MB, only a *build* needs it). Default: dropped.
    pub keep_bridge: bool,
    /// Override of the bundle identifier (default `dev.ibuildernx.game.<title id>`).
    pub bundle_id: Option<&'a str>,
    /// The containers (Documents-relative) a DirectArchive descriptor names, for the manifest. Informational.
    pub containers: Vec<String>,
    /// Free bytes on the volume of `out_dir`, when the caller knows: the export refuses to start without room.
    pub free_bytes: Option<u64>,
    /// The framework identity the running app expects NOW: `HyperBuild.plist`'s `framework_id` with the ACTIVE engine host folded in
    /// (`ibuilder_host_framework_id`; the app's `FrameworkCheck.appIdentity`). With an OTA host active the chain stamps the folded id, so
    /// comparing the stamp to the bundle's plain id would call every game stale. `None`: the bundle's own id (no OTA host).
    pub expected_framework_id: Option<&'a str>,
    /// The OTA engine host the game was assembled with (its sha and a label), or `None` for the bundled host: written to the manifest.
    pub host_sha: Option<&'a str>,
    pub host_label: Option<&'a str>,
    /// Ship the shader library (`ExportedGame/pack`). `false`: the export is « sans les shaders »: the library (11 GB for Ocarina of Time, which pushes the IPA past
    /// 4 GB) stays out, only its small tables travel under `ExportedGame/shader-tables/`, and the manifest says `shaders\tabsent`: the player must get the library
    /// from a `<id>.shaders.tar` the main app made (its Documents), it cannot translate the game's shaders by itself (no `ExeFS/main`, no translator in the IPA).
    pub include_shaders: bool,
    /// Ship `RomFS.img` (or its DirectArchive descriptor). `false`: « sans RomFS.img » omits `RomFS.img` from the IPA and sets `romfs\tabsent` in `manifest.tsv`.
    pub include_romfs: bool,
    /// Optional bitmask (`ENT_*`) overriding which memory entitlements are embedded in the ad-hoc signature (`None` keeps existing auto-filtering).
    pub entitlement_mask: Option<u32>,
    /// Add-on images that travel FULL instead of sparse: `(path relative to games/<id>/, e.g. "aoc/0.img", full DMROMFS1 image)`. A sparse add-on named here needs
    /// no container (nor prod.keys) at the other end. The plan may name the sparse image itself (same length as its full image): only its size is read.
    pub aoc_full: Vec<(String, PathBuf)>,
    /// Build the player for Apple TV rather than iPhone/iPad: its Info.plist claims the tvOS platform (`AppleTVOS`, device
    /// family 3, landscape only), the IPA is named `<Name>-tvOS.ipa` and the manifest says `platform tvos`. The package stays
    /// a standard tvOS app, sideloaded on the TV itself or loaded by TVContainer. Default: an iOS player.
    pub target_tvos: bool,
}

/// The files of a shader library that stay in an export without its shaders: the registered game's small input tables ([`SHADER_PACK_INPUT_TABLES`], what the
/// pipeline's `PACK_INPUT_TABLES` names), the shader map (how many shaders the library holds) and `pack.txt` (the stamps: split version, DLC signature). Top-level files only,
/// each under [`SHADER_TABLE_MAX_BYTES`].
pub const SHADER_PACK_INPUT_TABLES: [&str; 8] = [
    "bf_want.tsv",
    "dual_want.tsv",
    "geo_mesh.tsv",
    "shader_facts_manual.tsv",
    "pso_manifest.tsv",
    "pso_manifest.tsv.gz",
    "shader_seen.tsv",
    "bench.tsv",
];
pub const SHADER_TABLE_EXTRA: [&str; 2] = ["shader_map.tsv", "pack.txt"];
pub const SHADER_TABLE_MAX_BYTES: u64 = 32 << 20;
/// Where the small tables of a library travel when the library does not (inside `ExportedGame/`).
pub const SHADER_TABLES_DIR: &str = "shader-tables";

/// How the exported Mach-Os are signed.
pub enum Signing<'a> {
    /// `ibuilder-sign`, no certificate.
    Adhoc,
    /// The user's identity, through the app's signer (zsign + the Keychain `.p12`): called once per Mach-O.
    Identity(&'a dyn CodeSigner),
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Sizes {
    /// The player: the app's own files (executable, host, frameworks, bundle data).
    pub app: u64,
    /// The built game: framework, rewritten modules, profile, game folder.
    pub game: u64,
    /// The shader library bytes the IPA holds (0 for an export without shaders; its small tables count in `game`).
    pub shaders: u64,
    /// The library bytes an export without shaders leaves out (0 when the library travels).
    pub shaders_omitted: u64,
    /// The bytes of the library's small tables when the library travels whole (they are in `shaders`; an export without shaders keeps exactly these).
    pub shader_tables: u64,
    /// What travels of the game's files: the full image, or the index of a descriptor.
    pub romfs: u64,
    /// The `RomFS.img` bytes omitted when `include_romfs` is `false`.
    pub romfs_omitted: u64,
    /// The sum (what `unzip -l` will total, before deflate).
    pub total: u64,
    /// What a Full image adds over a Reference export (its logical size; 0 when already counted).
    pub files: usize,
}

#[derive(Debug)]
pub struct Report {
    pub ipa: PathBuf,
    pub size: u64,
    pub bundle_id: String,
    pub app_dir: String,
    pub entries: usize,
    pub sizes: Sizes,
    /// `(entry name, identifier, mode)` per signed Mach-O.
    pub signed: Vec<(String, String, String)>,
    pub warnings: Vec<String>,
}

#[derive(Clone, Copy, Debug)]
pub struct Progress<'a> {
    pub phase: &'a str,
    pub done: u64,
    pub total: u64,
}

// ---- plan -----------------------------------------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq, Eq)]
enum Role {
    /// The app's executable: signed with the bundle id, its Info.plist and seal bound, entitlements kept.
    Main,
    /// The executable of a framework: signed with that bundle's identifier.
    Framework(String),
    Loose,
}

enum Src {
    File(PathBuf),
    Bytes(Vec<u8>),
    Link(String),
    /// `thin`: the arm64 slice `(offset, length)` of a universal binary (the simulator's OpenSSL is arm64 + x86_64): only that slice is shipped
    Macho {
        orig: PathBuf,
        role: Role,
        thin: Option<(u64, u64)>,
    },
}

struct Entry {
    /// The zip name (`Payload/<App>.app/...`).
    name: String,
    mode: u32,
    mtime: i64,
    src: Src,
    size: u64,
}

pub struct Plan {
    entries: Vec<Entry>,
    pub app_dir: String,
    pub bundle_id: String,
    pub display_name: String,
    pub sizes: Sizes,
    pub warnings: Vec<String>,
    /// `<out_dir>/<file name>.ipa`
    pub ipa: PathBuf,
    app_prefix: String,
    info_plist: Vec<u8>,
    entitlements: Vec<u8>,
    main_exe: String,
    /// The package targets Apple TV: every staged Mach-O is retargeted to the tvOS platform before signing.
    target_tvos: bool,
}

impl Plan {
    /// The bytes the IPA will hold, plus what the signer stages (the Mach-Os, copied once).
    pub fn bytes_needed(&self) -> u64 {
        let staged: u64 = self
            .entries
            .iter()
            .filter(|e| matches!(e.src, Src::Macho { .. }))
            .map(|e| e.size)
            .sum();
        self.sizes.total + staged
    }

    /// The IPA's size WITH the shader library (what `total` is, or what it would be plus the library an export without shaders left out), before deflate.
    pub fn total_with_shaders(&self) -> u64 {
        self.sizes.total + self.sizes.shaders_omitted
    }

    /// The IPA's size WITHOUT the library (its small tables stay), before deflate.
    pub fn total_without_shaders(&self) -> u64 {
        self.sizes.total - self.sizes.shaders + self.sizes.shader_tables
    }
}

/// The title id of the game the build left in `docs` (the `title_id` row of `profile.tsv`): the one game an export can ship, since
/// the framework, `extract/` and the profile are those of the last build.
pub fn current_title_id(docs: &Path) -> Option<String> {
    let text = fs::read_to_string(docs.join("profile.tsv")).ok()?;
    let v = text
        .lines()
        .find_map(|l| l.strip_prefix("title_id\t"))?
        .trim()
        .to_uppercase();
    (!v.is_empty()).then_some(v)
}

/// A name that is safe as a file and as an `.app` folder: no separators, no control characters, bounded.
pub fn safe_name(name: &str, fallback: &str) -> String {
    let cleaned: String = name
        .chars()
        .map(|c| {
            if c.is_control()
                || matches!(
                    c,
                    '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|' | '\0'
                )
            {
                ' '
            } else {
                c
            }
        })
        .collect();
    let collapsed = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
    let trimmed: String = collapsed
        .trim_matches('.')
        .chars()
        .take(60)
        .collect::<String>()
        .trim()
        .to_string();
    if trimmed.is_empty() {
        fallback.to_string()
    } else {
        trimmed
    }
}

fn now_unix() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn iso_now() -> String {
    let t = now_unix();
    let (days, rem) = (t.div_euclid(86400), t.rem_euclid(86400));
    let (y, m, d) = plist::civil_from_days(days);
    format!(
        "{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z",
        rem / 3600,
        rem % 3600 / 60,
        rem % 60
    )
}

fn mtime_of(md: &fs::Metadata) -> i64 {
    md.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64)
        .unwrap_or_else(now_unix)
}

/// Whether a file of the game's folder (`games/<tid>/<rel>`) goes into the export: the player's own saves stay on their device, the caches are rebuilt, a link is never followed
fn game_file_exported(rel: &str, md: &fs::Metadata) -> bool {
    let first = rel.split('/').next().unwrap_or("");
    !(first.starts_with('.')
        || matches!(
            first,
            // save/save_device travel with the export (seeded only when absent on the
            // target, ExportedGame user-owned): the TV player showed no save at all.
            "saves"
                | "snapshots"
                | "captures"
                | "rewrite-cache"
                | "temp"
                | "sessions.json"
                // the engine's capacity records of the player's saves (hle_fs.c save_size_path, save_sync.c SIZE_FILES)
        )
        || rel == "env.txt.part"
        || md.file_type().is_symlink())
}

/// Whether the plan packs a file of the game's folder as a SPARSE add-on image (its bytes stay in the add-on's container, which must be placed beside the exported app): an
/// `aoc/...img` of at least 32 bytes that is a DirectArchive image (`DMROMFS2`) with its descriptor (`<name>.img.src`) beside it. Any other add-on file is copied whole.
fn is_sparse_aoc(rel: &str, path: &Path, md: &fs::Metadata) -> Result<bool> {
    Ok(rel.split('/').next() == Some("aoc")
        && rel.ends_with(".img")
        && md.len() >= 32
        && is_dmromfs2(path)?
        && path.with_extension("img.src").is_file())
}

/// The add-on images of `docs/games/<tid>` that [`plan`] packs sparse (see `is_sparse_aoc`), in the plan's order: what decides which add-on containers the exported app
/// needs beside it. Each one's descriptor is `<image>.img.src`. Empty when the game has no folder.
pub fn sparse_aoc_images(docs: &Path, tid: &str) -> Result<Vec<PathBuf>> {
    let game_dir = docs.join("games").join(tid);
    if !game_dir.is_dir() {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    for (rel, path, md) in walk(&game_dir)? {
        if game_file_exported(&rel, &md) && is_sparse_aoc(&rel, &path, &md)? {
            out.push(path);
        }
    }
    Ok(out)
}

fn walk(root: &Path) -> Result<Vec<(String, PathBuf, fs::Metadata)>> {
    fn rec(dir: &Path, rel: &str, out: &mut Vec<(String, PathBuf, fs::Metadata)>) -> Result<()> {
        let mut names: Vec<_> = fs::read_dir(dir)
            .map_err(io_err(format!("lecture de {}", dir.display())))?
            .filter_map(|e| e.ok())
            .map(|e| e.file_name())
            .collect();
        names.sort();
        for n in names {
            let p = dir.join(&n);
            let r = if rel.is_empty() {
                n.to_string_lossy().into_owned()
            } else {
                format!("{rel}/{}", n.to_string_lossy())
            };
            let md =
                fs::symlink_metadata(&p).map_err(io_err(format!("lecture de {}", p.display())))?;
            if md.is_dir() {
                rec(&p, &r, out)?;
            } else {
                out.push((r, p, md));
            }
        }
        Ok(())
    }
    let mut v = Vec::new();
    rec(root, "", &mut v)?;
    Ok(v)
}

fn read_plist(p: &Path) -> Result<Value> {
    let b = fs::read(p).map_err(io_err(format!("lecture de {}", p.display())))?;
    Value::parse(&b).map_err(|e| Error::Plist(format!("{}: {e}", p.display())))
}

/// A file of a shader library an export without shaders keeps: a small top-level table or stamp.
fn is_shader_table(rel: &str, md: &fs::Metadata) -> bool {
    !rel.contains('/')
        && (SHADER_PACK_INPUT_TABLES.contains(&rel) || SHADER_TABLE_EXTRA.contains(&rel))
        && md.is_file()
        && md.len() <= SHADER_TABLE_MAX_BYTES
}

/// `pack` relative to Documents (the manifest's `shader_pack`, where the player installs the library).
fn pack_relative(pack: &Path, docs: &Path) -> Result<String> {
    Ok(pack
        .strip_prefix(docs)
        .map_err(|_| {
            Error::Unsupported(format!(
                "la bibliothèque de shaders {} n'est pas dans Documents",
                pack.display()
            ))
        })?
        .to_string_lossy()
        .into_owned())
}

/// The Info.plist of the player: the app's, with its own identity. `target_tvos`: the player is a standard tvOS package
/// (sideloaded on the TV or loaded by TVContainer), so the platform keys are the TV's, not the phone's.
fn player_info_plist(
    src: &Value,
    id: &str,
    name: &str,
    tid: &str,
    icon_files: &[String],
    target_tvos: bool,
) -> Value {
    let mut d = src.clone();
    d.set("CFBundleIdentifier", Value::String(id.into()));
    d.set("CFBundleDisplayName", Value::String(name.into()));
    d.set(
        "CFBundleName",
        Value::String(
            name.chars()
                .take(15)
                .collect::<String>()
                .trim_end()
                .to_string(),
        ),
    );
    d.set("IBExportedGame", Value::String(tid.into()));
    // The player builds nothing and imports nothing: the app's document types and background build tasks stay behind.
    for k in [
        "CFBundleDocumentTypes",
        "CFBundleURLTypes",
        "LSApplicationQueriesSchemes",
        "UTExportedTypeDeclarations",
        "UTImportedTypeDeclarations",
        "BGTaskSchedulerPermittedIdentifiers",
        "UIBackgroundModes",
    ] {
        d.remove(k);
    }
    if target_tvos {
        // A standard tvOS package: the platform, the device family and the orientations of a TV app (landscape only, no
        // per-device lists). Exactly what an installer on the TV reads; the framework's plist copies these from here.
        d.set(
            "CFBundleSupportedPlatforms",
            Value::Array(vec![Value::String("AppleTVOS".into())]),
        );
        d.set("UIDeviceFamily", Value::Array(vec![Value::Integer(3)]));
        d.set(
            "UISupportedInterfaceOrientations",
            Value::Array(vec![
                Value::String("UIInterfaceOrientationLandscapeLeft".into()),
                Value::String("UIInterfaceOrientationLandscapeRight".into()),
            ]),
        );
        d.remove("UISupportedInterfaceOrientations~ipad");
        d.remove("UISupportedDevices");
        // The game framework's minimum OS is 26 (the host is linked for it): say so in the
        // plist too, instead of the shell's 17, which would install on a TV that then cannot
        // dlopen the game. The iOS build stamps go: this package claims AppleTVOS only.
        d.set("MinimumOSVersion", Value::String("26.0".into()));
        for k in [
            "LSRequiresIPhoneOS",
            "DTPlatformName",
            "DTPlatformVersion",
            "DTSDKName",
            "DTSDKBuild",
            "DTXcode",
            "DTXcodeBuild",
            "DTCompiler",
            "BuildMachineOSBuild",
        ] {
            d.remove(k);
        }
        // iOS-only declarations a TV app must not carry: the external-display scene role does
        // not exist on tvOS (the scene manifest naming it can refuse the launch), and there is
        // no Files sharing, status bar or Photos library to describe.
        for k in [
            "UIApplicationSceneManifest",
            "UIFileSharingEnabled",
            "LSSupportsOpeningDocumentsInPlace",
            "CADisableMinimumFrameDurationOnPhone",
            "UIStatusBarStyle",
            "NSPhotoLibraryAddUsageDescription",
            "CFBundleIcons~ipad",
        ] {
            d.remove(k);
        }
    }
    if target_tvos && icon_files.is_empty() {
        // No TV icon supplied at all: the source plist's iOS dictionary form is ignored on
        // tvOS and names an asset that does not travel; drop it rather than point at nothing.
        d.remove("CFBundleIcons");
        d.remove("CFBundleIconName");
    }
    if !icon_files.is_empty() {
        let has = |n: &str| icon_files.iter().any(|f| f == n);
        if target_tvos {
            // On tvOS `CFBundlePrimaryIcon` is a STRING naming the layered
            // image stack inside Assets.car ("App Icon - Small", the
            // brandassets actool compiles); a loose PNG is ignored by the
            // home screen, which then shows the white placeholder tile
            // while installers show the square icon. Without a catalog the
            // loose file is still named, for whatever reads it.
            if has("Assets.car") {
                let mut icons = Value::dict();
                icons.set(
                    "CFBundlePrimaryIcon",
                    Value::String("App Icon - Small".into()),
                );
                d.set("CFBundleIcons", icons);
                // Top Shelf banners live in the same catalog, named by the
                // dictionary actool writes, not by loose-file keys.
                let mut shelf = Value::dict();
                shelf.set(
                    "TVTopShelfPrimaryImage",
                    Value::String("Top Shelf Image".into()),
                );
                shelf.set(
                    "TVTopShelfPrimaryImageWide",
                    Value::String("Top Shelf Image Wide".into()),
                );
                d.set("TVTopShelfImage", shelf);
                d.remove("TVTopShelfImageWide");
            } else if has("GameIconTV.png") {
                let mut icons = Value::dict();
                icons.set("CFBundlePrimaryIcon", Value::String("GameIconTV".into()));
                d.set("CFBundleIcons", icons);
                if has("TopShelf.png") {
                    d.set("TVTopShelfImage", Value::String("TopShelf".into()));
                }
                if has("TopShelfWide.png") {
                    d.set("TVTopShelfImageWide", Value::String("TopShelfWide".into()));
                }
            } else {
                // no TV icon supplied: the source plist's iOS declaration names an asset that
                // does not travel, so it goes rather than pointing at nothing
                d.remove("CFBundleIcons");
            }
        } else {
            let mut primary = Value::dict();
            primary.set(
                "CFBundleIconFiles",
                Value::Array(vec![Value::String("GameIcon60x60".into())]),
            );
            let mut icons = Value::dict();
            icons.set("CFBundlePrimaryIcon", primary);
            d.set("CFBundleIcons", icons);
        }
        d.remove("CFBundleIcons~ipad");
        d.remove("CFBundleIconName");
    }
    d
}

/// The framework's Info.plist, complete: what the chain wrote is only what zsign reads; an installer also wants an
/// identifier of its own, a version and the platform.
fn framework_info_plist(original: Option<Value>, app: &Value, id: &str) -> Value {
    let mut d = original.unwrap_or_else(Value::dict);
    d.set("CFBundleExecutable", Value::String("DmGameProbe".into()));
    d.set(
        "CFBundleIdentifier",
        Value::String(format!("{id}.DmGameProbe")),
    );
    d.set("CFBundleName", Value::String("DmGameProbe".into()));
    d.set("CFBundlePackageType", Value::String("FMWK".into()));
    d.set("CFBundleInfoDictionaryVersion", Value::String("6.0".into()));
    d.set("CFBundleShortVersionString", Value::String("1.0".into()));
    d.set("CFBundleVersion", Value::String("1".into()));
    for k in [
        "MinimumOSVersion",
        "CFBundleSupportedPlatforms",
        "UIDeviceFamily",
    ] {
        if let Some(v) = app.get(k) {
            d.set(k, v.clone());
        }
    }
    d
}

fn text_kv(text: &str, key: &str) -> String {
    text.lines()
        .find_map(|l| l.strip_prefix(key).and_then(|r| r.strip_prefix('=')))
        .unwrap_or("")
        .trim()
        .to_string()
}

/// `framework_matches` of the pipeline: the framework was built by this app's host.
fn stamp_matches(stamp: &str, bundle: &Path, expected: Option<&str>) -> Result<()> {
    let bp = bundle.join("HyperBuild.plist");
    let Ok(raw) = fs::read(&bp) else {
        return Ok(());
    }; // a harness bundle without it: nothing to compare
    let info = Value::parse(&raw).map_err(|e| Error::Plist(format!("{}: {e}", bp.display())))?;
    let s = |k: &str| {
        info.get(k)
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string()
    };
    let (mut want_fw, want_build) = (s("framework_id"), s("app_build"));
    if let Some(e) = expected.filter(|e| !e.is_empty()) {
        want_fw = e.to_string();
    }
    let (have_fw, have_build) = (text_kv(stamp, "framework_id"), text_kv(stamp, "app_build"));
    let ok = if !want_fw.is_empty() && !have_fw.is_empty() {
        want_fw == have_fw
    } else {
        !want_build.is_empty() && want_build == have_build
    };
    if ok {
        Ok(())
    } else {
        let id = |fw: &str, build: &str| {
            if fw.is_empty() {
                format!("build {}", if build.is_empty() { "inconnu" } else { build })
            } else {
                format!("framework {fw}")
            }
        };
        Err(Error::Stale(format!(
            "le jeu a été construit par une autre version de l'app ({}, cette app : {}) : reconstruisez-le avant de l'exporter",
            id(&have_fw, &have_build),
            id(&want_fw, &want_build)
        )))
    }
}

fn filtered_entitlements(raw: Option<Vec<u8>>, mask: Option<u32>) -> Vec<u8> {
    if let Some(m) = mask {
        if m == 0 {
            return Vec::new();
        }
        let mut out = Value::dict();
        if m & ENT_INCREASED_MEMORY != 0 {
            out.set(KEPT_ENTITLEMENTS[0], Value::Bool(true));
        }
        if m & ENT_EXTENDED_VA != 0 {
            out.set(KEPT_ENTITLEMENTS[1], Value::Bool(true));
        }
        if m & ENT_DEBUG_MEMORY != 0 {
            out.set(KEPT_ENTITLEMENTS[2], Value::Bool(true));
        }
        return out.to_xml();
    }
    let mut out = Value::dict();
    if let Some(Ok(Value::Dict(items))) = raw.map(|r| Value::parse(&r)) {
        for (k, v) in items {
            if KEPT_ENTITLEMENTS.contains(&k.as_str()) {
                out.set(&k, v);
            }
        }
    }
    if matches!(&out, Value::Dict(d) if d.is_empty()) {
        out.set(KEPT_ENTITLEMENTS[0], Value::Bool(true));
    }
    out.to_xml()
}

/// The tvOS export audit (packaging audit, after Provenance's): the entries a tvOS player must
/// carry to show its icon and Top Shelf on the home screen and to load its game -- `Assets.car`
/// (the layered icon / Top Shelf catalog, which covers the three loose images) or the loose
/// `GameIconTV.png` / `TopShelf.png` / `TopShelfWide.png`, the game framework's executable and
/// the player's own `Info.plist` (a framework's plist does not count). Purely by entry name:
/// it never fails and never changes the export, it only names what is missing.
fn missing_tvos_entries(names: &[String]) -> Vec<&'static str> {
    let has_file = |file: &str| {
        names
            .iter()
            .any(|n| n == file || n.ends_with(&format!("/{file}")))
    };
    let mut missing = Vec::new();
    // Assets.car carries the layered icon and both Top Shelf images: it covers all three.
    if !has_file("Assets.car") {
        for file in ["GameIconTV.png", "TopShelf.png", "TopShelfWide.png"] {
            if !has_file(file) {
                missing.push(file);
            }
        }
    }
    if !names
        .iter()
        .any(|n| n.ends_with("Frameworks/DmGameProbe.framework/DmGameProbe"))
    {
        missing.push("Frameworks/DmGameProbe.framework/DmGameProbe");
    }
    if !names
        .iter()
        .any(|n| n == "Info.plist" || (n.ends_with("/Info.plist") && !n.contains(".framework/")))
    {
        missing.push("Info.plist");
    }
    missing
}

/// The audit as warnings, in the export's voice: one French warning per missing entry, never an
/// error -- the export goes on exactly as before, the person is only told what the TV will miss.
fn audit_tvos_export(names: &[String]) -> Vec<String> {
    missing_tvos_entries(names)
        .into_iter()
        .map(|file| {
            format!(
                "audit tvOS : {file} est absent de l'IPA exportée ; l'export continue, mais l'écran d'accueil de la TV peut ne pas montrer l'icône ou le Top Shelf du jeu"
            )
        })
        .collect()
}

pub fn plan(req: &Request<'_>) -> Result<Plan> {
    let docs = req.documents;
    let tid = req.title_id;
    let need = |p: PathBuf, what: &str| -> Result<PathBuf> {
        if p.exists() {
            Ok(p)
        } else {
            Err(Error::Missing(format!(
                "{what} est absent ({}) : construisez le jeu, puis exportez-le",
                p.display()
            )))
        }
    };
    let src_info_path = need(req.app_bundle.join("Info.plist"), "l'Info.plist de l'app")?;
    let src_info = read_plist(&src_info_path)?;
    let exe_name = src_info
        .get("CFBundleExecutable")
        .and_then(Value::as_str)
        .ok_or_else(|| Error::Plist("l'Info.plist de l'app n'a pas de CFBundleExecutable".into()))?
        .to_string();
    let name = safe_name(req.game_name, tid);
    let bundle_id = req
        .bundle_id
        .map(str::to_string)
        .unwrap_or_else(|| format!("{BUNDLE_ID_PREFIX}.{}", tid.to_ascii_lowercase()));
    // The player's Info.plist, computed once, here: the framework's plist copies its platform keys from THIS value (a tvOS
    // export's framework must claim the same platform as the player it travels in), and the archive's Info.plist is this
    // same value, written at the end.
    let player_info = player_info_plist(
        &src_info,
        &bundle_id,
        req.game_name,
        tid,
        &req.icons.iter().map(|(n, _)| n.clone()).collect::<Vec<_>>(),
        req.target_tvos,
    );
    let app_dir = format!("{name}.app");
    let prefix = format!("Payload/{app_dir}/");
    let mut warnings = Vec::new();
    let mut entries: Vec<Entry> = Vec::new();
    let mut sizes = Sizes::default();
    let now = now_unix();

    let add_bytes = |entries: &mut Vec<Entry>, name: String, bytes: Vec<u8>| {
        let size = bytes.len() as u64;
        entries.push(Entry {
            name,
            mode: 0o100644,
            mtime: now,
            src: Src::Bytes(bytes),
            size,
        });
    };

    // -- the player: the app's own files
    let skip_app = |rel: &str| -> bool {
        // The app's InfoPlist.strings localise CFBundleDisplayName/CFBundleName to « iBuilderNX »,
        // which overrides the game name this plist carries: on the TV home screen the game showed
        // as iBuilderNX while installers reading the plist showed the game. tvOS only; the usage
        // descriptions fall back to the plist's own.
        (req.target_tvos && rel.ends_with(".lproj/InfoPlist.strings"))
            || (req.target_tvos && rel.starts_with("Metadata.appintents/"))
            || rel == "Info.plist"
            || rel == "Assets.car"
            || rel == "TVIconTemplate.bin"
            || (rel.starts_with("AppIcon") && rel.ends_with(".png"))
            || rel == "embedded.mobileprovision"
            || rel.starts_with("_CodeSignature/")
            || rel.contains("/_CodeSignature/")
            || rel.starts_with(&format!("{FOLDER}/"))
            || rel.starts_with("SlotGames/")
            || rel.starts_with("Frameworks/DmGameProbe.framework/")
            || rel.ends_with(".DS_Store")
            || (!req.keep_bridge && rel.starts_with("Frameworks/RyujinxShaderBridge.framework/"))
    };
    for (rel, path, md) in walk(req.app_bundle)? {
        if skip_app(&rel) {
            continue;
        }
        let name = format!("{prefix}{rel}");
        if md.file_type().is_symlink() {
            let t = fs::read_link(&path).map_err(io_err(format!("lien {}", path.display())))?;
            entries.push(Entry {
                name,
                mode: 0o120755,
                mtime: mtime_of(&md),
                src: Src::Link(t.to_string_lossy().into_owned()),
                size: 0,
            });
            continue;
        }
        let kind = macho::kind(&path).map_err(io_err(format!("lecture de {}", path.display())))?;
        let mode = 0o100000 | (md.permissions_mode() & 0o777);
        let thin = if kind == macho::Kind::Other {
            macho::arm64_slice(&path)
        } else {
            None
        };
        let kind = if thin.is_some() {
            macho::Kind::Thin64 { filetype: 6 }
        } else {
            kind
        };
        match kind {
            macho::Kind::Other => {
                return Err(Error::Unsupported(format!(
                    "{rel} est un binaire 32 bits ou sans tranche arm64 : l'export ne sait pas le signer"
                )));
            }
            macho::Kind::Thin64 { .. } => {
                let role = if rel == exe_name {
                    Role::Main
                } else if let Some(fw) = rel
                    .strip_prefix("Frameworks/")
                    .and_then(|r| r.split_once(".framework/"))
                    .filter(|(n, last)| *last == *n)
                {
                    let plist = req
                        .app_bundle
                        .join("Frameworks")
                        .join(format!("{}.framework", fw.0))
                        .join("Info.plist");
                    let id = read_plist(&plist).ok().and_then(|v| {
                        v.get("CFBundleIdentifier")
                            .and_then(Value::as_str)
                            .map(str::to_string)
                    });
                    Role::Framework(id.unwrap_or_else(|| format!("{bundle_id}.{}", fw.0)))
                } else {
                    Role::Loose
                };
                entries.push(Entry {
                    name,
                    mode,
                    mtime: mtime_of(&md),
                    src: Src::Macho {
                        orig: path,
                        role,
                        thin,
                    },
                    size: thin.map_or(md.len(), |t| t.1),
                });
            }
            macho::Kind::No => entries.push(Entry {
                name,
                mode,
                mtime: mtime_of(&md),
                src: Src::File(path),
                size: md.len(),
            }),
        }
        sizes.app += entries.last().map_or(0, |e| e.size);
    }
    let main_exe = format!("{prefix}{exe_name}");
    if !entries.iter().any(|e| e.name == main_exe) {
        return Err(Error::Missing(format!(
            "l'exécutable {exe_name} n'est pas dans {}",
            req.app_bundle.display()
        )));
    }
    let main_path = req.app_bundle.join(&exe_name);
    let entitlements =
        filtered_entitlements(macho::entitlements_of(&main_path), req.entitlement_mask);

    // -- the game's framework (Frameworks/DmGameProbe.framework)
    let fw_src = need(docs.join("DmGameProbe.framework"), "le framework construit")?;
    let fw_exe = need(
        fw_src.join("DmGameProbe"),
        "l'exécutable DmGameProbe du framework",
    )?;
    let md = fs::metadata(&fw_exe).map_err(io_err("DmGameProbe"))?;
    match macho::kind(&fw_exe).map_err(io_err("DmGameProbe"))? {
        macho::Kind::Thin64 { .. } => {}
        _ => {
            return Err(Error::Unsupported(
                "DmGameProbe n'est pas un Mach-O arm64 64 bits".into(),
            ));
        }
    }
    let fw_name = format!("{prefix}Frameworks/DmGameProbe.framework/");
    entries.push(Entry {
        name: format!("{fw_name}DmGameProbe"),
        mode: 0o100755,
        mtime: mtime_of(&md),
        src: Src::Macho {
            orig: fw_exe,
            role: Role::Framework(format!("{bundle_id}.DmGameProbe")),
            thin: None,
        },
        size: md.len(),
    });
    sizes.game += md.len();
    let orig_fw_plist = read_plist(&fw_src.join("Info.plist")).ok();
    let fw_plist = framework_info_plist(orig_fw_plist, &player_info, &bundle_id).to_xml();
    sizes.game += fw_plist.len() as u64;
    add_bytes(&mut entries, format!("{fw_name}Info.plist"), fw_plist);
    for (rel, path, md) in walk(&fw_src)? {
        if rel == "DmGameProbe" || rel == "Info.plist" || rel.starts_with("_CodeSignature/") {
            continue;
        }
        sizes.game += md.len();
        // A nested Mach-O (helper dylib, second framework binary) gets the same treatment as
        // in the app bundle -- retargeted on tvOS and signed -- not shipped raw at mode 644,
        // where dyld would refuse its iOS platform at dlopen time.
        let nested_macho = !md.file_type().is_symlink()
            && matches!(macho::kind(&path), Ok(macho::Kind::Thin64 { .. }));
        if nested_macho {
            entries.push(Entry {
                name: format!("{fw_name}{rel}"),
                mode: 0o100755,
                mtime: mtime_of(&md),
                src: Src::Macho {
                    orig: path,
                    role: Role::Loose,
                    thin: None,
                },
                size: md.len(),
            });
        } else {
            entries.push(Entry {
                name: format!("{fw_name}{rel}"),
                mode: 0o100644,
                mtime: mtime_of(&md),
                src: Src::File(path),
                size: md.len(),
            });
        }
    }

    // -- the framework stamp: this app built it, and it is signed for a player (no more "export only")
    let stamp_path = need(
        docs.join("gameapp.framework"),
        "le tampon du framework (gameapp.framework)",
    )?;
    let stamp = fs::read_to_string(&stamp_path).map_err(io_err("gameapp.framework"))?;
    stamp_matches(&stamp, req.app_bundle, req.expected_framework_id)?;
    // The player compares its framework with the identity of its own bundle: that bundle must carry the one the game was assembled
    // under (the active OTA host folded in), or an exported game would be called stale by the very app that carries it.
    let stamp_fw = text_kv(&stamp, "framework_id");
    let mut shader_chain = String::new();
    if let Some(i) = entries
        .iter()
        .position(|e| e.name == format!("{prefix}HyperBuild.plist"))
        && let Ok(mut hb) = read_plist(&req.app_bundle.join("HyperBuild.plist"))
    {
        shader_chain = hb
            .get("shader_chain")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        if !stamp_fw.is_empty()
            && hb.get("framework_id").and_then(Value::as_str) != Some(stamp_fw.as_str())
        {
            hb.set("framework_id", Value::String(stamp_fw.clone()));
            let bytes = hb.to_xml();
            sizes.app = sizes.app - entries[i].size + bytes.len() as u64;
            entries[i] = Entry {
                name: entries[i].name.clone(),
                mode: 0o100644,
                mtime: now,
                src: Src::Bytes(bytes.clone()),
                size: bytes.len() as u64,
            };
        }
    }
    let kept: String = stamp
        .lines()
        .filter(|l| !l.starts_with("signature="))
        .map(|l| format!("{l}\n"))
        .collect();
    let g = format!("{prefix}{FOLDER}/");
    sizes.game += kept.len() as u64;
    add_bytes(
        &mut entries,
        format!("{g}documents/gameapp.framework"),
        kept.into_bytes(),
    );

    // -- small files seeded into Documents
    let profile = need(docs.join("profile.tsv"), "le profil du jeu (profile.tsv)")?;
    let md = fs::metadata(&profile).map_err(io_err("profile.tsv"))?;
    sizes.game += md.len();
    entries.push(Entry {
        name: format!("{g}documents/profile.tsv"),
        mode: 0o100644,
        mtime: mtime_of(&md),
        src: Src::File(profile),
        size: md.len(),
    });
    let derived = docs.join("profile-derived").join(tid);
    if derived.is_dir() {
        for (rel, path, md) in walk(&derived)? {
            sizes.game += md.len();
            entries.push(Entry {
                name: format!("{g}documents/profile-derived/{tid}/{rel}"),
                mode: 0o100644,
                mtime: mtime_of(&md),
                src: Src::File(path),
                size: md.len(),
            });
        }
    }
    let game_dir = docs.join("games").join(tid);
    let (mut have_name, mut have_icon) = (false, false);
    let mut aoc_sparse: Vec<String> = Vec::new();
    if game_dir.is_dir() {
        for (rel, path, md) in walk(&game_dir)? {
            if !game_file_exported(&rel, &md) {
                continue;
            }
            // a full add-on image needs no descriptor: the one beside its sparse image stays home
            if rel
                .strip_suffix(".src")
                .is_some_and(|img| req.aoc_full.iter().any(|(r, _)| r == img))
            {
                continue;
            }
            if is_sparse_aoc(&rel, &path, &md)? {
                if let Some((_, full)) = req.aoc_full.iter().find(|(r, _)| *r == rel) {
                    let fmd = fs::metadata(full).map_err(io_err(format!("{}", full.display())))?;
                    sizes.game += fmd.len();
                    entries.push(Entry {
                        name: format!("{g}documents/games/{tid}/{rel}"),
                        mode: 0o100644,
                        mtime: mtime_of(&fmd),
                        src: Src::File(full.clone()),
                        size: fmd.len(),
                    });
                    continue;
                }
                let (piece, total_len, idx_off) = pack_sparse_dmromfs2(&path, md.len())?;
                sizes.game += piece.len() as u64;
                add_bytes(
                    &mut entries,
                    format!("{g}aoc-sparse/games/{tid}/{rel}.sparse"),
                    piece,
                );
                aoc_sparse.push(format!("games/{tid}/{rel}:{total_len}:{idx_off}"));
                continue;
            }
            have_name |= rel == "name.txt";
            have_icon |= rel == "icon.jpg";
            sizes.game += md.len();
            entries.push(Entry {
                name: format!("{g}documents/games/{tid}/{rel}"),
                mode: 0o100644,
                mtime: mtime_of(&md),
                src: Src::File(path),
                size: md.len(),
            });
        }
    }
    // the player's library lists a game by its folder: a name, and the cover the build extracted when the folder has none
    if !have_name {
        let n = format!("{}\n", req.game_name);
        sizes.game += n.len() as u64;
        add_bytes(
            &mut entries,
            format!("{g}documents/games/{tid}/name.txt"),
            n.into_bytes(),
        );
    }
    let extracted_icon = docs.join("extract").join("icon.jpg");
    if !have_icon && extracted_icon.is_file() {
        let md = fs::metadata(&extracted_icon).map_err(io_err("extract/icon.jpg"))?;
        sizes.game += md.len();
        entries.push(Entry {
            name: format!("{g}documents/games/{tid}/icon.jpg"),
            mode: 0o100644,
            mtime: mtime_of(&md),
            src: Src::File(extracted_icon),
            size: md.len(),
        });
    }

    // -- the rewritten modules
    let flat = need(
        docs.join("extract").join("flat"),
        "les modules réécrits (extract/flat)",
    )?;
    for (rel, path, md) in walk(&flat)? {
        sizes.game += md.len();
        entries.push(Entry {
            name: format!("{g}extract/flat/{rel}"),
            mode: 0o100644,
            mtime: mtime_of(&md),
            src: Src::File(path),
            size: md.len(),
        });
    }
    let extracted_nacp = docs.join("extract").join("control.nacp");
    if extracted_nacp.is_file() {
        let md = fs::metadata(&extracted_nacp).map_err(io_err("extract/control.nacp"))?;
        sizes.game += md.len();
        entries.push(Entry {
            name: format!("{g}extract/control.nacp"),
            mode: 0o100644,
            mtime: mtime_of(&md),
            src: Src::File(extracted_nacp),
            size: md.len(),
        });
    }

    // -- the shader library
    let mut shader_rows: Option<usize> = None;
    let pack_rel;
    if req.include_shaders {
        let pack = need(
            req.shader_pack.to_path_buf(),
            "la bibliothèque de shaders du jeu",
        )?;
        pack_rel = pack_relative(&pack, docs)?;
        let mut pack_files = 0usize;
        for (rel, path, md) in walk(&pack)? {
            sizes.shaders += md.len();
            if is_shader_table(&rel, &md) {
                sizes.shader_tables += md.len();
            }
            pack_files += 1;
            entries.push(Entry {
                name: format!("{g}pack/{rel}"),
                mode: 0o100644,
                mtime: mtime_of(&md),
                src: Src::File(path),
                size: md.len(),
            });
        }
        if pack_files == 0 {
            return Err(Error::Missing(format!(
                "la bibliothèque de shaders {} est vide : construisez le jeu",
                pack.display()
            )));
        }
    } else {
        // « sans les shaders »: the library stays out, its small tables and the stamps go beside the manifest. A library that is not there is not an error
        // here: nothing is promised.
        let pack = req.shader_pack;
        pack_rel = pack_relative(pack, docs)?;
        if pack.is_dir() {
            for (rel, path, md) in walk(pack)? {
                if !is_shader_table(&rel, &md) {
                    sizes.shaders_omitted += md.len();
                    continue;
                }
                if rel == "shader_map.tsv" {
                    shader_rows = Some(
                        fs::read_to_string(&path)
                            .map(|t| {
                                t.lines()
                                    .filter(|l| !l.trim().is_empty() && !l.starts_with('#'))
                                    .count()
                                    .saturating_sub(1) // the header row
                            })
                            .unwrap_or(0),
                    );
                }
                sizes.game += md.len();
                entries.push(Entry {
                    name: format!("{g}{SHADER_TABLES_DIR}/{rel}"),
                    mode: 0o100644,
                    mtime: mtime_of(&md),
                    src: Src::File(path),
                    size: md.len(),
                });
            }
        }
        warnings.push("export sans les shaders : la bibliothèque de shaders n'est pas dans l'IPA ; l'app exportée a besoin du fichier <identifiant>.shaders.tar fait par iBuilderNX (Fichiers › Sur mon iPhone › cette app) avant de jouer".into());
    }

    // -- the game's files
    let img = need(
        docs.join("extract").join("RomFS.img"),
        "les fichiers du jeu (extract/RomFS.img)",
    )?;
    let img_md = fs::metadata(&img).map_err(io_err("RomFS.img"))?;
    let mut magic = [0u8; 8];
    {
        use std::io::Read;
        File::open(&img)
            .and_then(|mut f| f.read_exact(&mut magic))
            .map_err(io_err("RomFS.img"))?;
    }
    let mut romfs_kv: Vec<(String, String)> = Vec::new();
    // « sans RomFS.img » of a DirectArchive game: the caller wrote its full image beside the IPA (the one file the player imports), so nothing of the game travels
    // and neither the container nor prod.keys is asked for
    let omitted_full = match (&magic, &req.romfs) {
        (b"DMROMFS2", Romfs::Full(full)) if !req.include_romfs => {
            let mut m = [0u8; 8];
            {
                use std::io::Read;
                File::open(full)
                    .and_then(|mut f| f.read_exact(&mut m))
                    .map_err(io_err("image complète"))?;
            }
            if &m != b"DMROMFS1" {
                return Err(Error::Unsupported(format!(
                    "{} n'est pas une image DMROMFS1 complète",
                    full.display()
                )));
            }
            Some(
                fs::metadata(full)
                    .map_err(io_err(format!("image complète {}", full.display())))?
                    .len(),
            )
        }
        _ => None,
    };
    if !req.include_romfs && (&magic == b"DMROMFS1" || omitted_full.is_some()) {
        let omitted = omitted_full.unwrap_or(img_md.len());
        sizes.romfs = 0;
        sizes.romfs_omitted = omitted;
        romfs_kv.push(("romfs".into(), "absent".into()));
        romfs_kv.push(("romfs_omitted_bytes".into(), omitted.to_string()));
        warnings.push("export sans RomFS.img : les fichiers du jeu ne sont pas dans l'IPA ; placez RomFS.img dans Fichiers › Sur mon iPhone › cette app (ou extract/RomFS.img) avant de jouer".into());
    } else {
        let effective_romfs = if req.include_romfs {
            &req.romfs
        } else {
            &Romfs::Reference
        };
        match (&magic, effective_romfs) {
            (b"DMROMFS1", _) => {
                sizes.romfs = img_md.len();
                romfs_kv.push(("romfs".into(), "full".into()));
                entries.push(Entry {
                    name: format!("{g}extract/RomFS.img"),
                    mode: 0o100644,
                    mtime: mtime_of(&img_md),
                    src: Src::File(img),
                    size: img_md.len(),
                });
            }
            (b"DMROMFS2", Romfs::Full(full)) => {
                let fm = fs::metadata(full)
                    .map_err(io_err(format!("image complète {}", full.display())))?;
                let mut m = [0u8; 8];
                {
                    use std::io::Read;
                    File::open(full)
                        .and_then(|mut f| f.read_exact(&mut m))
                        .map_err(io_err("image complète"))?;
                }
                if &m != b"DMROMFS1" {
                    return Err(Error::Unsupported(format!(
                        "{} n'est pas une image DMROMFS1 complète",
                        full.display()
                    )));
                }
                sizes.romfs = fm.len();
                romfs_kv.push(("romfs".into(), "full".into()));
                entries.push(Entry {
                    name: format!("{g}extract/RomFS.img"),
                    mode: 0o100644,
                    mtime: mtime_of(&fm),
                    src: Src::File(full.clone()),
                    size: fm.len(),
                });
            }
            (b"DMROMFS2", Romfs::Reference) => {
                let sidecar = need(
                    docs.join("extract").join("RomFS.img.src"),
                    "le descripteur DirectArchive (RomFS.img.src)",
                )?;
                let (piece, total_len, idx_off) = pack_sparse_dmromfs2(&img, img_md.len())?;
                sizes.romfs = piece.len() as u64;
                romfs_kv.push(("romfs".into(), "reference".into()));
                romfs_kv.push(("romfs_len".into(), total_len.to_string()));
                romfs_kv.push(("romfs_index_off".into(), idx_off.to_string()));
                let smd = fs::metadata(&sidecar).map_err(io_err("RomFS.img.src"))?;
                sizes.romfs += smd.len();
                add_bytes(&mut entries, format!("{g}extract/RomFS.img.sparse"), piece);
                entries.push(Entry {
                    name: format!("{g}extract/RomFS.img.src"),
                    mode: 0o100644,
                    mtime: mtime_of(&smd),
                    src: Src::File(sidecar),
                    size: smd.len(),
                });
                if !req.containers.is_empty() {
                    warnings.push(format!(
                        "le jeu n'est pas dans l'IPA : placez {} dans les Documents de l'app exportée{}",
                        req.containers.join(", "),
                        if req.containers.iter().any(|c| !c.to_ascii_lowercase().ends_with(".nup")) { " (et prod.keys)" } else { "" }
                    ));
                } else {
                    warnings.push("le jeu n'est pas dans l'IPA : placez son conteneur (et prod.keys pour un .nsp/.xci) dans les Documents de l'app exportée".into());
                }
            }
            _ => {
                return Err(Error::Unsupported(
                    "extract/RomFS.img n'est ni DMROMFS1 ni DMROMFS2".into(),
                ));
            }
        }
    }

    // -- icons
    for (n, b) in &req.icons {
        let n = safe_name(n, "icon.png").replace(' ', "");
        sizes.app += b.len() as u64;
        add_bytes(&mut entries, format!("{prefix}{n}"), b.clone());
    }

    // -- the tvOS export audit (tvOS only): warn about a missing icon / Top Shelf / framework /
    // Info.plist, and say so in the manifest. It never refuses or changes the export. The
    // player's Info.plist is appended after the manifest below, so its planned name is audited
    // here too, or every export would warn about it.
    let audit_missing: Vec<&'static str> = if req.target_tvos {
        let mut names: Vec<String> = entries.iter().map(|e| e.name.clone()).collect();
        names.push(format!("{prefix}Info.plist"));
        warnings.extend(audit_tvos_export(&names));
        missing_tvos_entries(&names)
    } else {
        Vec::new()
    };

    // -- the manifest
    let mut manifest = String::new();
    let mut kv = |k: &str, v: &str| manifest.push_str(&format!("{k}\t{v}\n"));
    kv("format", "1");
    kv("title_id", tid);
    kv("name", req.game_name);
    kv("bundle_id", &bundle_id);
    kv("platform", if req.target_tvos { "tvos" } else { "ios" });
    if req.target_tvos {
        if audit_missing.is_empty() {
            kv("audit_tvos", "ok");
        } else {
            kv("audit_tvos", &format!("warn:{}", audit_missing.join(",")));
        }
    }
    kv("exported", &iso_now());
    kv("app_build", &text_kv(&stamp, "app_build"));
    kv("framework_id", &text_kv(&stamp, "framework_id"));
    kv("game", &text_kv(&stamp, "game"));
    kv("shader_pack", &pack_rel);
    if req.include_shaders {
        kv("shaders", "present");
    } else {
        // the player reads these rows to tell the person what is missing and how much (`ExportedGame.shadersAbsent`)
        kv("shaders", "absent");
        kv("shaders_omitted_bytes", &sizes.shaders_omitted.to_string());
        if let Some(n) = shader_rows {
            kv("shader_map_rows", &n.to_string());
        }
    }
    kv("shader_chain", &shader_chain);
    kv(
        "app_version",
        src_info
            .get("CFBundleShortVersionString")
            .and_then(Value::as_str)
            .unwrap_or(""),
    );
    match req.host_sha.filter(|h| !h.is_empty()) {
        Some(sha) => {
            kv("host", "ota");
            kv("host_sha", sha);
            kv("host_label", req.host_label.unwrap_or(""));
        }
        None => kv("host", "bundled"),
    }
    let is_reference = romfs_kv
        .iter()
        .any(|(k, v)| k == "romfs" && v == "reference");
    for (k, v) in &romfs_kv {
        kv(k, v);
    }
    if !aoc_sparse.is_empty() {
        kv("aoc_sparse", &aoc_sparse.join(";"));
    }
    if !req.containers.is_empty() && (is_reference || !aoc_sparse.is_empty()) {
        kv("containers", &req.containers.join(";"));
    }
    add_bytes(
        &mut entries,
        format!("{g}manifest.tsv"),
        manifest.into_bytes(),
    );

    // -- the Info.plist, last (the value itself was computed with the plan, above)
    let info = player_info.to_xml();
    entries.push(Entry {
        name: format!("{prefix}Info.plist"),
        mode: 0o100644,
        mtime: now,
        src: Src::Bytes(info.clone()),
        size: info.len() as u64,
    });
    sizes.app += info.len() as u64;

    sizes.files = entries.len();
    sizes.total = entries.iter().map(|e| e.size).sum();
    let ipa = req.out_dir.join(if req.target_tvos {
        format!("{name}-tvOS.ipa")
    } else {
        format!("{name}.ipa")
    });
    Ok(Plan {
        entries,
        app_dir,
        bundle_id,
        display_name: req.game_name.to_string(),
        sizes,
        warnings,
        ipa,
        app_prefix: prefix,
        info_plist: info,
        entitlements,
        main_exe,
        target_tvos: req.target_tvos,
    })
}

// ---- export ---------------------------------------------------------------------------------------------------------

struct Scratch(PathBuf);
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

trait ModeExt {
    fn permissions_mode(&self) -> u32;
}
impl ModeExt for fs::Metadata {
    fn permissions_mode(&self) -> u32 {
        use std::os::unix::fs::PermissionsExt;
        self.permissions().mode()
    }
}

type SignedOutputs = (
    Vec<(usize, PathBuf, String, String)>,
    Option<Vec<u8>>,
    Vec<(String, Vec<u8>)>,
);

/// Signs every Mach-O of the plan on a copy in `scratch`; returns the staged path per entry index.
fn sign_all(
    plan: &Plan,
    signing: &Signing<'_>,
    scratch: &Path,
    progress: &mut dyn FnMut(Progress<'_>),
    cancelled: &dyn Fn() -> bool,
) -> Result<SignedOutputs> {
    let machos: Vec<usize> = plan
        .entries
        .iter()
        .enumerate()
        .filter(|(_, e)| matches!(e.src, Src::Macho { .. }))
        .map(|(i, _)| i)
        .collect();
    let total = machos.len() as u64;
    let mut out = Vec::new();
    let mut seal_file: Option<Vec<u8>> = None;
    let mut extra_seals: Vec<(String, Vec<u8>)> = Vec::new();
    // the main executable last: its signature binds the seal, which hashes the others as signed
    let mut order: Vec<usize> = machos
        .iter()
        .copied()
        .filter(|&i| plan.entries[i].name != plan.main_exe)
        .collect();
    order.extend(
        machos
            .iter()
            .copied()
            .filter(|&i| plan.entries[i].name == plan.main_exe),
    );
    // the staged copies come first: the seal of the app hashes the signed ones
    let mut staged: Vec<(usize, PathBuf, PathBuf)> = Vec::new(); // (entry, staged exe, its stage dir)
    for &i in &order {
        let e = &plan.entries[i];
        let Src::Macho {
            orig, role, thin, ..
        } = &e.src
        else {
            unreachable!()
        };
        let dir_name = match role {
            Role::Main => format!("m{i}.app"),
            Role::Framework(_) => format!("m{i}.framework"),
            Role::Loose => format!("m{i}"),
        };
        let dir = scratch.join(dir_name);
        fs::create_dir_all(&dir).map_err(io_err("scratch"))?;
        let file_name = Path::new(&e.name)
            .file_name()
            .map(|n| n.to_os_string())
            .unwrap_or_default();
        let dst = dir.join(&file_name);
        let what = format!("copie de {} pour la signature", orig.display());
        match thin {
            None => {
                fs::copy(orig, &dst).map_err(io_err(what))?;
            }
            Some((off, len)) => {
                // the arm64 slice of a universal binary, as a thin file
                use std::io::{Read, Seek, SeekFrom};
                let mut src = File::open(orig).map_err(io_err(what.clone()))?;
                src.seek(SeekFrom::Start(*off))
                    .map_err(io_err(what.clone()))?;
                let mut out = File::create(&dst).map_err(io_err(what.clone()))?;
                io::copy(&mut src.take(*len), &mut out).map_err(io_err(what))?;
            }
        }
        // a tvOS package: the binaries themselves must claim the TV platform (installd and the TV
        // installers read the Mach-O, not the plist) — retarget the staged copy, before anything signs it
        if plan.target_tvos {
            macho::retarget_tvos(&dst)
                .map_err(io_err(format!("retouche tvOS de {}", orig.display())))?;
            // Export success must mean retargeted: a binary still claiming iOS, or still
            // strongly loading a framework tvOS does not ship, fails the export here with a
            // reason instead of failing silently on the TV.
            macho::verify_tvos(&dst)
                .map_err(io_err(format!("vérification tvOS de {}", orig.display())))?;
        }
        staged.push((i, dst, dir));
    }
    // nothing hashes the main executable's staged copy until it is signed; the others are signed first
    let mut seal_cache: Option<Vec<u8>> = None;
    let signed_paths: std::collections::HashMap<usize, PathBuf> =
        staged.iter().map(|(i, p, _)| (*i, p.clone())).collect();
    for (done, (i, path, dir)) in staged.iter().enumerate() {
        if cancelled() {
            return Err(Error::Cancelled);
        }
        let e = &plan.entries[*i];
        let Src::Macho { role, .. } = &e.src else {
            unreachable!()
        };
        let (ident, mode) = sign_one(
            plan,
            signing,
            e,
            role,
            path,
            dir,
            &mut seal_cache,
            &mut extra_seals,
            &signed_paths,
            cancelled,
        )?;
        if *role == Role::Main {
            seal_file = seal_cache.clone();
        }
        out.push((*i, path.clone(), ident, mode));
        progress(Progress {
            phase: "signature",
            done: (done + 1) as u64,
            total,
        });
    }
    Ok((out, seal_file, extra_seals))
}

fn link_or_copy(src: &Path, dst: &Path) -> io::Result<()> {
    if let Some(p) = dst.parent() {
        fs::create_dir_all(p)?;
    }
    if dst.exists() {
        let _ = fs::remove_file(dst);
    }
    if fs::hard_link(src, dst).is_ok() {
        return Ok(());
    }
    fs::copy(src, dst).map(|_| ())
}

fn stage_plan_entry(
    dst: &Path,
    idx: usize,
    e: &Entry,
    staged: &std::collections::HashMap<usize, PathBuf>,
) -> Result<()> {
    if let Some(p) = dst.parent() {
        fs::create_dir_all(p).map_err(io_err("préparation du bundle pour signature"))?;
    }
    match &e.src {
        Src::Bytes(b) => fs::write(dst, b).map_err(io_err("écriture du bundle pour signature"))?,
        Src::File(p) => link_or_copy(p, dst).map_err(io_err("copie du bundle pour signature"))?,
        Src::Link(target) => {
            if dst.symlink_metadata().is_ok() {
                let _ = fs::remove_file(dst);
            }
            #[cfg(unix)]
            std::os::unix::fs::symlink(target, dst)
                .map_err(io_err("lien symbolique du bundle pour signature"))?;
            #[cfg(not(unix))]
            fs::write(dst, target.as_bytes())
                .map_err(io_err("lien symbolique du bundle pour signature"))?;
        }
        Src::Macho { .. } => {
            if let Some(p) = staged.get(&idx) {
                link_or_copy(p, dst).map_err(io_err("binaire signé pour signature"))?;
            }
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn sign_one(
    plan: &Plan,
    signing: &Signing<'_>,
    e: &Entry,
    role: &Role,
    path: &Path,
    dir: &Path,
    seal_cache: &mut Option<Vec<u8>>,
    extra_seals: &mut Vec<(String, Vec<u8>)>,
    staged: &std::collections::HashMap<usize, PathBuf>,
    cancelled: &dyn Fn() -> bool,
) -> Result<(String, String)> {
    let ident: Option<String> = match role {
        Role::Main => Some(plan.bundle_id.clone()),
        Role::Framework(id) => Some(id.clone()),
        // a loose dylib: the bundle id and its name (its own install name can be the path it was built at)
        Role::Loose => Path::new(&e.name)
            .file_stem()
            .map(|n| format!("{}.{}", plan.bundle_id, n.to_string_lossy())),
    };
    let fail = |why: String| Error::Sign {
        file: e.name.clone(),
        why,
    };
    match signing {
        Signing::Adhoc => {
            let opts = ibuilder_sign::SignOptions {
                shrink_linkedit: true,
            };
            let mut bind = ibuilder_sign::Binding::default();
            let resources;
            if *role == Role::Main {
                bind.main_binary = true;
                bind.entitlements = if plan.entitlements.is_empty() {
                    None
                } else {
                    Some(&plan.entitlements)
                };
                bind.info_plist = Some(&plan.info_plist);
                resources = build_seal(plan, staged, extra_seals, cancelled)?;
                bind.code_resources = Some(&resources);
                *seal_cache = Some(resources.clone());
                let info = ibuilder_sign::sign_file_bound(path, ident.as_deref(), &opts, &bind)
                    .map_err(|er| fail(er.to_string()))?;
                return Ok((
                    info.identifier,
                    "adhoc(ibuilder-sign, no certificate)".into(),
                ));
            }
            let info = ibuilder_sign::sign_file_bound(path, ident.as_deref(), &opts, &bind)
                .map_err(|er| fail(er.to_string()))?;
            Ok((
                info.identifier,
                "adhoc(ibuilder-sign, no certificate)".into(),
            ))
        }
        Signing::Identity(signer) => {
            if *role == Role::Main {
                // Stage every bundle entry (via hard links for large files) so identity signers (codesign / zsign) generate and bind the bundle's CodeResources in a single pass, without hashing the multi-GB bundle twice.
                for (idx, entry) in plan.entries.iter().enumerate() {
                    if cancelled() {
                        return Err(Error::Cancelled);
                    }
                    let Some(rel) = entry.name.strip_prefix(&plan.app_prefix) else {
                        continue;
                    };
                    if entry.name == plan.main_exe || rel.starts_with("_CodeSignature/") {
                        continue;
                    }
                    stage_plan_entry(&dir.join(rel), idx, entry, staged)?;
                }
                for (seal_name, seal_bytes) in extra_seals.iter() {
                    if cancelled() {
                        return Err(Error::Cancelled);
                    }
                    if let Some(rel) = seal_name.strip_prefix(&plan.app_prefix) {
                        let dst = dir.join(rel);
                        if let Some(p) = dst.parent() {
                            fs::create_dir_all(p).map_err(io_err("sceau de framework"))?;
                        }
                        fs::write(&dst, seal_bytes).map_err(io_err("sceau de framework"))?;
                    }
                }
                if cancelled() {
                    return Err(Error::Cancelled);
                }
                let rep = signer
                    .sign(&SignTarget {
                        framework: Some(dir),
                        executable: path,
                        identifier: ident.as_deref(),
                    })
                    .map_err(|er| {
                        if cancelled() {
                            Error::Cancelled
                        } else {
                            fail(er.to_string())
                        }
                    })?;
                // The signer must have written _CodeSignature/CodeResources over the staged bundle and bound it into the main executable's signature; never synthesize a post-hoc seal the signature does not cover.
                let seal_path = dir.join("_CodeSignature").join("CodeResources");
                let final_seal = match fs::read(&seal_path) {
                    Ok(bytes) if !bytes.is_empty() => bytes,
                    _ => {
                        return Err(fail(
                            "le signeur n'a pas écrit de sceau _CodeSignature/CodeResources".into(),
                        ));
                    }
                };
                *seal_cache = Some(final_seal);
                return Ok((rep.identifier, rep.mode));
            } else if let Role::Framework(_) = role {
                // Stage the framework's exact plan entries (notably the rewritten Info.plist bytes from plan()) into dir so the framework signature binds the exact plist shipped in the IPA.
                let fw_prefix = e
                    .name
                    .rsplit_once('/')
                    .map(|(p, _)| format!("{p}/"))
                    .unwrap_or_default();
                let mut wrote_plist = false;
                for (idx, entry) in plan.entries.iter().enumerate() {
                    if entry.name == e.name || !entry.name.starts_with(&fw_prefix) {
                        continue;
                    }
                    let rel = &entry.name[fw_prefix.len()..];
                    if rel.is_empty() || rel.starts_with("_CodeSignature/") {
                        continue;
                    }
                    if rel == "Info.plist" {
                        wrote_plist = true;
                    }
                    stage_plan_entry(&dir.join(rel), idx, entry, staged)?;
                }
                if !wrote_plist {
                    let src_dir = match &e.src {
                        Src::Macho { orig, .. } => orig.parent().map(Path::to_path_buf),
                        _ => None,
                    };
                    if let Some(p) = src_dir
                        .map(|d| d.join("Info.plist"))
                        .filter(|p| p.is_file())
                    {
                        fs::copy(p, dir.join("Info.plist"))
                            .map_err(io_err("Info.plist du framework"))?;
                    }
                }
                let rep = signer
                    .sign(&SignTarget {
                        framework: Some(dir),
                        executable: path,
                        identifier: ident.as_deref(),
                    })
                    .map_err(|er| {
                        if cancelled() {
                            Error::Cancelled
                        } else {
                            fail(er.to_string())
                        }
                    })?;
                if !fw_prefix.is_empty()
                    && let Ok(b) = fs::read(dir.join("_CodeSignature").join("CodeResources"))
                {
                    extra_seals.push((format!("{fw_prefix}_CodeSignature/CodeResources"), b));
                }
                return Ok((rep.identifier, rep.mode));
            }
            let rep = signer
                .sign(&SignTarget {
                    framework: Some(dir),
                    executable: path,
                    identifier: ident.as_deref(),
                })
                .map_err(|er| {
                    if cancelled() {
                        Error::Cancelled
                    } else {
                        fail(er.to_string())
                    }
                })?;
            Ok((rep.identifier, rep.mode))
        }
    }
}

/// What one archived entry's copy came to: a copy stopped by « Annuler » (`ZipWriter::with_cancel` returns `ErrorKind::Interrupted`) is the cancel; any
/// other error is the write's own, named, even when « Annuler » was pressed in the same instant (a full disk stays a full disk).
fn copy_outcome<T>(res: io::Result<T>, cancelled: &dyn Fn() -> bool, name: &str) -> Result<T> {
    match res {
        Err(e) if e.kind() == io::ErrorKind::Interrupted && cancelled() => Err(Error::Cancelled),
        r => r.map_err(io_err(format!("écriture de {name}"))),
    }
}

fn build_seal(
    plan: &Plan,
    staged: &std::collections::HashMap<usize, PathBuf>,
    extra_seals: &[(String, Vec<u8>)],
    cancelled: &dyn Fn() -> bool,
) -> Result<Vec<u8>> {
    let mut files: Vec<seal::Sealed<'_>> = Vec::new();
    for (i, e) in plan.entries.iter().enumerate() {
        let Some(rel) = e.name.strip_prefix(&plan.app_prefix) else {
            continue;
        };
        if e.name == plan.main_exe || rel.starts_with("_CodeSignature/") {
            continue;
        }
        let content = match &e.src {
            Src::File(p) => seal::SealSource::File(p),
            Src::Bytes(b) => seal::SealSource::Bytes(b),
            Src::Link(t) => seal::SealSource::Symlink(t.clone()),
            Src::Macho { .. } => match staged.get(&i) {
                Some(p) => seal::SealSource::File(p),
                None => continue,
            },
        };
        files.push(seal::Sealed {
            path: rel.to_string(),
            content,
        });
    }
    for (seal_name, seal_bytes) in extra_seals {
        if let Some(rel) = seal_name.strip_prefix(&plan.app_prefix)
            && !rel.starts_with("_CodeSignature/")
        {
            files.push(seal::Sealed {
                path: rel.to_string(),
                content: seal::SealSource::Bytes(seal_bytes),
            });
        }
    }
    // the seal hashes the game's data too (gigabytes): « Annuler » stops it, not only the steps around it
    seal::code_resources_until(files, &[], cancelled).map_err(|e| {
        if e.kind() == io::ErrorKind::Interrupted && cancelled() {
            Error::Cancelled
        } else {
            io_err("sceau des ressources")(e)
        }
    })
}

/// Exports the app: the `.ipa` (and its report). Every byte of every file is read from where it is NOW and hashed as it is written; an earlier `.ipa` is never trusted for a file's bytes
/// (an incremental re-export that copied a large stored entry of the previous archive by name, size and modification time served stale bytes for a file changed in place, with the old CRC).
pub fn export(
    req: &Request<'_>,
    signing: &Signing<'_>,
    progress: &mut dyn FnMut(Progress<'_>),
    cancelled: &dyn Fn() -> bool,
) -> Result<Report> {
    let mut plan = plan(req)?;
    fs::create_dir_all(req.out_dir)
        .map_err(io_err(format!("création de {}", req.out_dir.display())))?;
    if let Some(free) = req.free_bytes {
        let need = plan.bytes_needed() + (64 << 20);
        if free < need {
            return Err(Error::Space { need, free });
        }
    }
    let scratch = Scratch(req.out_dir.join(format!(
        ".export-{}-{}",
        std::process::id(),
        req.title_id
    )));
    let _ = fs::remove_dir_all(&scratch.0);
    fs::create_dir_all(&scratch.0).map_err(io_err("scratch"))?;

    // what signs it, said in the manifest (the app's "Apps exportées" reads it back)
    {
        let mode = match signing {
            Signing::Adhoc => "adhoc",
            Signing::Identity(_) => "identity",
        };
        let name = format!("{}{FOLDER}/manifest.tsv", plan.app_prefix);
        if let Some(e) = plan.entries.iter_mut().find(|e| e.name == name)
            && let Src::Bytes(b) = &mut e.src
        {
            b.extend_from_slice(format!("signing\t{mode}\n").as_bytes());
            e.size = b.len() as u64;
        }
    }
    let (signed, seal_file, extra_seals) =
        sign_all(&plan, signing, &scratch.0, progress, cancelled)?;
    let mut signed_report = Vec::new();
    for (i, staged_path, ident, mode) in &signed {
        let md = fs::metadata(staged_path).map_err(io_err("binaire signé"))?;
        let e = &mut plan.entries[*i];
        e.size = md.len();
        signed_report.push((e.name.clone(), ident.clone(), mode.clone()));
    }
    let staged_by_entry: std::collections::HashMap<usize, PathBuf> =
        signed.iter().map(|(i, p, _, _)| (*i, p.clone())).collect();

    for (seal_name, seal_bytes) in extra_seals {
        plan.entries.push(Entry {
            name: seal_name,
            mode: 0o100644,
            mtime: now_unix(),
            size: seal_bytes.len() as u64,
            src: Src::Bytes(seal_bytes),
        });
    }

    // the resource seal travels with the bundle (it is what the main executable's signature binds)
    if let Some(seal_bytes) = seal_file {
        plan.entries.push(Entry {
            name: format!("{}_CodeSignature/CodeResources", plan.app_prefix),
            mode: 0o100644,
            mtime: now_unix(),
            size: seal_bytes.len() as u64,
            src: Src::Bytes(seal_bytes),
        });
    }

    let total: u64 = plan.entries.iter().map(|e| e.size).sum();
    let part = PathBuf::from(format!("{}.part", plan.ipa.display()));
    let file = File::create(&part).map_err(io_err(format!("création de {}", part.display())))?;
    let result = (|| -> Result<u64> {
        let mut z =
            zip::ZipWriter::new(BufWriter::with_capacity(1 << 20, file)).with_cancel(cancelled);
        let mut dirs: BTreeSet<String> = BTreeSet::new();
        let mut done = 0u64;
        let now = now_unix();
        // Payload/ and the .app folder first, then every folder as it is first needed
        let mut ensure_dirs =
            |z: &mut zip::ZipWriter<'_, BufWriter<File>>, name: &str| -> io::Result<()> {
                let mut acc = String::new();
                let parts: Vec<&str> = name.split('/').collect();
                for p in &parts[..parts.len().saturating_sub(1)] {
                    acc.push_str(p);
                    acc.push('/');
                    if dirs.insert(acc.clone()) {
                        z.add(&acc, 0o040755, now, zip::Content::Dir, &mut |_| {})?;
                    }
                }
                Ok(())
            };
        let mut idx = 0usize;
        // Info.plist first inside the app (an importer that sniffs the archive finds it early)
        let mut order: Vec<usize> = (0..plan.entries.len()).collect();
        order.sort_by_key(|&i| {
            (
                plan.entries[i].name != format!("{}Info.plist", plan.app_prefix),
                i,
            )
        });
        for i in order {
            if cancelled() {
                return Err(Error::Cancelled);
            }
            let e = &plan.entries[i];
            ensure_dirs(&mut z, &e.name).map_err(io_err("écriture de l'IPA"))?;
            let mut tick = |n: u64| {
                done += n;
                progress(Progress {
                    phase: "archive",
                    done,
                    total,
                });
            };
            let res = match &e.src {
                Src::Bytes(b) => {
                    let r = z.add(
                        &e.name,
                        e.mode,
                        e.mtime,
                        zip::Content::Bytes(b),
                        &mut |_| {},
                    );
                    tick(b.len() as u64);
                    r
                }
                Src::Link(t) => z.add(
                    &e.name,
                    e.mode,
                    e.mtime,
                    zip::Content::Bytes(t.as_bytes()),
                    &mut |_| {},
                ),
                Src::File(p) => {
                    let mut f = File::open(p)?;
                    let len = f.metadata()?.len();
                    z.add_seekable(
                        &e.name,
                        e.mode,
                        e.mtime,
                        zip::Content::File {
                            reader: &mut f,
                            len,
                        },
                        &mut tick,
                    )
                }
                Src::Macho { .. } => {
                    let p = staged_by_entry.get(&i).expect("every Mach-O was staged");
                    let mut f = File::open(p)?;
                    let len = f.metadata()?.len();
                    z.add_seekable(
                        &e.name,
                        e.mode,
                        e.mtime,
                        zip::Content::File {
                            reader: &mut f,
                            len,
                        },
                        &mut tick,
                    )
                }
            };
            copy_outcome(res, cancelled, &e.name)?;
            idx += 1;
        }
        let _ = idx;
        let mut w = z.finish().map_err(io_err("fin de l'IPA"))?;
        w.flush().map_err(io_err("fin de l'IPA"))?;
        let f = w
            .into_inner()
            .map_err(|e| Error::Io("fin de l'IPA".into(), e.into_error()))?;
        f.sync_all().ok();
        Ok(fs::metadata(&part).map(|m| m.len()).unwrap_or(0))
    })();
    match result {
        Ok(size) => {
            // `rename` replaces an earlier `.ipa` atomically (no remove first: a failure then left neither); a failed rename takes the `.part` with it
            if let Err(e) = fs::rename(&part, &plan.ipa) {
                let _ = fs::remove_file(&part);
                return Err(Error::Io("renommage de l'IPA".into(), e));
            }
            Ok(Report {
                ipa: plan.ipa.clone(),
                size,
                bundle_id: plan.bundle_id.clone(),
                app_dir: plan.app_dir.clone(),
                entries: plan.entries.len(),
                sizes: plan.sizes.clone(),
                signed: signed_report,
                warnings: plan.warnings.clone(),
            })
        }
        Err(e) => {
            let _ = fs::remove_file(&part);
            Err(e)
        }
    }
}

impl From<io::Error> for Error {
    fn from(e: io::Error) -> Self {
        Error::Io("entrée/sortie".into(), e)
    }
}

fn is_dmromfs2(path: &Path) -> Result<bool> {
    use std::io::Read;
    let mut magic = [0u8; 8];
    File::open(path)
        .and_then(|mut f| f.read_exact(&mut magic))
        .map_err(io_err(path.display().to_string()))?;
    Ok(&magic == b"DMROMFS2")
}

fn pack_sparse_dmromfs2(img: &Path, img_len: u64) -> Result<(Vec<u8>, u64, u64)> {
    use std::io::{Read, Seek, SeekFrom};
    let name = img
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "RomFS.img".into());
    let mut head = [0u8; 32];
    File::open(img)
        .and_then(|mut f| f.read_exact(&mut head))
        .map_err(io_err(&name))?;
    let idx_off = u64::from_le_bytes(head[8..16].try_into().unwrap());
    let idx_len = u64::from_le_bytes(head[16..24].try_into().unwrap());
    if idx_off.checked_add(idx_len) != Some(img_len) || idx_len > 1 << 30 {
        return Err(Error::Unsupported(format!(
            "l'index de {name} ({idx_off}+{idx_len}) ne finit pas à la fin du fichier ({img_len} octets) : image coupée"
        )));
    }
    let mut piece = head.to_vec();
    let mut f = File::open(img).map_err(io_err(&name))?;
    f.seek(SeekFrom::Start(idx_off)).map_err(io_err(&name))?;
    f.take(idx_len)
        .read_to_end(&mut piece)
        .map_err(io_err(&name))?;
    Ok((piece, img_len, idx_off))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A real write error that coincides with « Annuler » is still reported as itself, not as a cancel; only the copy's own stop is one.
    #[test]
    fn a_write_error_is_not_turned_into_a_cancel() {
        let full = || Err::<(), _>(io::Error::from_raw_os_error(28)); // ENOSPC
        let e = copy_outcome(full(), &|| true, "a.img").unwrap_err();
        assert!(matches!(e, Error::Io(..)), "{e}");
        assert!(e.to_string().contains("a.img"), "{e}");
        let stopped = || Err::<(), _>(seal::cancelled_error());
        assert!(matches!(
            copy_outcome(stopped(), &|| true, "a.img"),
            Err(Error::Cancelled)
        ));
        // an Interrupted that no « Annuler » asked for stays an error of the write
        assert!(matches!(
            copy_outcome(stopped(), &|| false, "a.img"),
            Err(Error::Io(..))
        ));
        assert!(copy_outcome(Ok(()), &|| true, "a.img").is_ok());
    }

    #[test]
    fn safe_names() {
        assert_eq!(
            safe_name("Grizzy and the Lemmings - Crazy Party", "x"),
            "Grizzy and the Lemmings - Crazy Party"
        );
        assert_eq!(safe_name("a/b:c*d?", "x"), "a b c d");
        assert_eq!(safe_name("..", "0100"), "0100");
        assert_eq!(safe_name("   ", "0100"), "0100");
        assert!(safe_name(&"é".repeat(200), "x").chars().count() <= 60);
    }

    #[test]
    fn entitlements_are_reduced_to_the_memory_ones() {
        let src = br#"<?xml version="1.0"?><plist version="1.0"><dict>
<key>application-identifier</key><string>TEAM.dev.x</string>
<key>com.apple.developer.kernel.increased-memory-limit</key><true/>
<key>get-task-allow</key><true/></dict></plist>"#;
        let out = filtered_entitlements(Some(src.to_vec()), None);
        let v = Value::parse(&out).unwrap();
        assert_eq!(
            v.get("com.apple.developer.kernel.increased-memory-limit"),
            Some(&Value::Bool(true))
        );
        assert!(v.get("application-identifier").is_none());
        assert!(v.get("get-task-allow").is_none());
        // no entitlements at all: the engine's one
        let d = Value::parse(&filtered_entitlements(None, None)).unwrap();
        assert_eq!(d.get(KEPT_ENTITLEMENTS[0]), Some(&Value::Bool(true)));
        // custom mask = 0 yields empty entitlements
        assert!(filtered_entitlements(Some(src.to_vec()), Some(0)).is_empty());
        // custom mask selects exact bits
        let custom = Value::parse(&filtered_entitlements(
            None,
            Some(ENT_INCREASED_MEMORY | ENT_EXTENDED_VA),
        ))
        .unwrap();
        assert_eq!(custom.get(KEPT_ENTITLEMENTS[0]), Some(&Value::Bool(true)));
        assert_eq!(custom.get(KEPT_ENTITLEMENTS[1]), Some(&Value::Bool(true)));
        assert!(custom.get(KEPT_ENTITLEMENTS[2]).is_none());
        let all = Value::parse(&filtered_entitlements(
            None,
            Some(ENT_INCREASED_MEMORY | ENT_EXTENDED_VA | ENT_DEBUG_MEMORY),
        ))
        .unwrap();
        assert_eq!(all.get(KEPT_ENTITLEMENTS[2]), Some(&Value::Bool(true)));
    }

    #[test]
    fn stamp_comparison() {
        assert_eq!(
            text_kv("app_build=1\nframework_id=ab\ngame=g\n", "framework_id"),
            "ab"
        );
        assert_eq!(text_kv("app_build=1\n", "framework_id"), "");
    }

    #[test]
    fn game_file_exported_excludes_save_device() {
        let dir = std::env::temp_dir().join(format!("ibuilder-export-g115-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let f = dir.join("dummy");
        fs::write(&f, b"x").unwrap();
        let md = fs::symlink_metadata(&f).unwrap();
        assert!(!game_file_exported("save_device/main.sav", &md));
        assert!(!game_file_exported("save/slot0", &md));
        assert!(!game_file_exported(".save_sync_state", &md));
        assert!(!game_file_exported(".save_sync_tmp/cloud.zip", &md));
        assert!(!game_file_exported("captures/shot01.png", &md));
        assert!(!game_file_exported("sessions.json", &md));
        assert!(!game_file_exported("save.size", &md));
        assert!(!game_file_exported("save_device.size", &md));
        assert!(game_file_exported("settings.tsv", &md));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn player_info_plist_strips_url_schemes_and_queries() {
        let mut src = Value::dict();
        src.set(
            "CFBundleIdentifier",
            Value::String("dev.ibuilder.app".into()),
        );
        src.set(
            "CFBundleURLTypes",
            Value::Array(vec![Value::String("ibuildernx".into())]),
        );
        src.set(
            "LSApplicationQueriesSchemes",
            Value::Array(vec![Value::String("sidestore".into())]),
        );
        let out = player_info_plist(&src, "dev.ibuildernx.game.0100", "Game", "0100", &[], false);
        assert!(out.get("CFBundleURLTypes").is_none());
        assert!(out.get("LSApplicationQueriesSchemes").is_none());
    }

    #[test]
    fn player_info_plist_tvos_icon_is_a_string() {
        // tvOS reads CFBundlePrimaryIcon as a string naming the 400x240 file; the iOS dictionary
        // form is ignored there (placeholder tile on the home screen).
        let src = Value::dict();
        let files = vec![
            "GameIconTV.png".to_string(),
            "GameIconTV@2x.png".to_string(),
            "TopShelf.png".to_string(),
            "TopShelfWide.png".to_string(),
        ];
        let out = player_info_plist(
            &src,
            "dev.ibuildernx.game.0100",
            "Game",
            "0100",
            &files,
            true,
        );
        let icons = out.get("CFBundleIcons").unwrap();
        assert_eq!(
            icons.get("CFBundlePrimaryIcon").and_then(Value::as_str),
            Some("GameIconTV")
        );
        assert_eq!(
            out.get("TVTopShelfImage").and_then(Value::as_str),
            Some("TopShelf")
        );
        assert_eq!(
            out.get("TVTopShelfImageWide").and_then(Value::as_str),
            Some("TopShelfWide")
        );
        assert_eq!(
            out.get("CFBundleDisplayName").and_then(Value::as_str),
            Some("Game")
        );
    }

    #[test]
    fn player_info_plist_tvos_catalog_names_the_layered_stack() {
        // With Assets.car the home screen reads the brandassets stack by
        // name; the Top Shelf keys are the dictionary actool writes.
        let src = Value::dict();
        let files = vec![
            "Assets.car".to_string(),
            "GameIconTV@2x.png".to_string(),
            "TopShelf.png".to_string(),
            "TopShelfWide.png".to_string(),
        ];
        let out = player_info_plist(
            &src,
            "dev.ibuildernx.game.0100",
            "Game",
            "0100",
            &files,
            true,
        );
        let icons = out.get("CFBundleIcons").unwrap();
        assert_eq!(
            icons.get("CFBundlePrimaryIcon").and_then(Value::as_str),
            Some("App Icon - Small")
        );
        let shelf = out.get("TVTopShelfImage").unwrap();
        assert_eq!(
            shelf.get("TVTopShelfPrimaryImage").and_then(Value::as_str),
            Some("Top Shelf Image")
        );
        assert_eq!(
            shelf
                .get("TVTopShelfPrimaryImageWide")
                .and_then(Value::as_str),
            Some("Top Shelf Image Wide")
        );
        assert!(out.get("TVTopShelfImageWide").is_none());
    }

    #[test]
    fn audit_tvos_export_complete_entries_warn_about_nothing() {
        // Loose images, framework and the player's Info.plist: nothing missing.
        let names: Vec<String> = [
            "Payload/Game.app/GameIconTV.png",
            "Payload/Game.app/TopShelf.png",
            "Payload/Game.app/TopShelfWide.png",
            "Payload/Game.app/Frameworks/DmGameProbe.framework/DmGameProbe",
            "Payload/Game.app/Info.plist",
        ]
        .iter()
        .map(|n| n.to_string())
        .collect();
        assert!(audit_tvos_export(&names).is_empty());
        assert!(missing_tvos_entries(&names).is_empty());
        // Assets.car covers the icon and both Top Shelf images on its own.
        let catalog: Vec<String> = [
            "Payload/Game.app/Assets.car",
            "Payload/Game.app/Frameworks/DmGameProbe.framework/DmGameProbe",
            "Payload/Game.app/Info.plist",
        ]
        .iter()
        .map(|n| n.to_string())
        .collect();
        assert!(audit_tvos_export(&catalog).is_empty());
    }

    #[test]
    fn audit_tvos_export_warns_about_a_missing_top_shelf_wide() {
        // The audit only ever warns (it returns strings, never an error): a missing
        // TopShelfWide.png is named, the export itself is untouched.
        let names: Vec<String> = [
            "Payload/Game.app/GameIconTV.png",
            "Payload/Game.app/TopShelf.png",
            "Payload/Game.app/Frameworks/DmGameProbe.framework/DmGameProbe",
            "Payload/Game.app/Frameworks/DmGameProbe.framework/Info.plist",
        ]
        .iter()
        .map(|n| n.to_string())
        .collect();
        let warnings = audit_tvos_export(&names);
        assert_eq!(warnings.len(), 2, "{warnings:?}");
        assert!(warnings[0].contains("TopShelfWide.png"), "{warnings:?}");
        // The framework's Info.plist does not stand in for the player's own.
        assert!(warnings[1].contains("Info.plist"), "{warnings:?}");
        assert_eq!(
            missing_tvos_entries(&names),
            vec!["TopShelfWide.png", "Info.plist"]
        );
    }
}

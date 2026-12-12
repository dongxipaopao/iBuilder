//! `ibuilder_export_*`: a built game as an IPA (docs/EXPORT-LIVECONTAINER.md). Additive: nothing here changes an existing entry point.
//!
//! * `ibuilder_export_plan`: what an export would hold and weigh (sizes, the way the game's files travel, the warnings), nothing written.
//! * `ibuilder_export_full_image`: writes the game's files as a full `DMROMFS1` image from the container (the keys of
//!   `ibuilder_direct_set_keys`), for an export that must not depend on `prod.keys` and the container being at the other end.
//! * `ibuilder_export_ipa`: writes `<out_dir>/<Name>.ipa`. Ad hoc by default; with `IBUILDER_EXPORT_IDENTITY` every Mach-O is signed by
//!   the callback `sign` (the app's zsign + Keychain `.p12`: this library never sees a certificate or a passphrase).
//! * `ibuilder_export_cancel`: ends the running full image or export at its next step.
use crate::{
    E_BAD_ARG, E_IO, E_PANIC, LogFn, ProgressFn, SignCFn, UserPtr, c_string, cstr, fill, guard,
    set_error, with_c_line,
};
use ibuilder_export::{CodeSigner, Request, Romfs, SignError, SignReport, SignTarget, Signing};
use ibuilder_nup::romfs_nca::{self, ImageOptions};
use std::ffi::{CStr, c_char, c_int, c_void};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

pub const EXPORT_IDENTITY: u32 = 0x1;
pub const EXPORT_KEEP_BRIDGE: u32 = 0x2;
/// « Sans les shaders »: the library stays out of the IPA (its small tables travel); the player gets it from a `<id>.shaders.tar`.
pub const EXPORT_NO_SHADERS: u32 = 0x4;
pub const EXPORT_CUSTOM_ENTITLEMENTS: u32 = 0x8;
pub const EXPORT_ENT_INCREASED_MEM: u32 = 0x10;
pub const EXPORT_ENT_EXTENDED_VA: u32 = 0x20;
pub const EXPORT_ENT_DEBUG_MEM: u32 = 0x40;
pub const EXPORT_NO_ROMFS: u32 = 0x80;
pub const EXPORT_TARGET_TVOS: u32 = 0x100;

static CANCEL: AtomicBool = AtomicBool::new(false);
static EXPORT_ACTIVE: AtomicBool = AtomicBool::new(false);

/// Whether the running export session was cancelled (`ibuilder_export_cancel`): the shader pack written beside the IPA stops on it too.
pub(crate) fn export_cancelled() -> bool {
    CANCEL.load(Ordering::SeqCst)
}

struct ExportActiveGuard;
impl ExportActiveGuard {
    fn enter() -> Self {
        EXPORT_ACTIVE.store(true, Ordering::SeqCst);
        ExportActiveGuard
    }
}
impl Drop for ExportActiveGuard {
    fn drop(&mut self) {
        EXPORT_ACTIVE.store(false, Ordering::SeqCst);
    }
}

#[repr(C)]
pub struct ExportOptions {
    pub struct_size: u32,
    pub app_bundle: *const c_char,
    pub documents_dir: *const c_char,
    pub out_dir: *const c_char,
    pub title_id: *const c_char,
    pub game_name: *const c_char,
    pub shader_pack: *const c_char,
    /// A full DMROMFS1 image written by `ibuilder_export_full_image`; NULL: the game's files are referenced (a descriptor) or already a full image
    pub full_image: *const c_char,
    /// 120 and 180 pixel PNG files of the game's cover (NULL: the app's own icon)
    pub icon_2x: *const c_char,
    pub icon_3x: *const c_char,
    pub flags: u32,
    pub sign: Option<SignCFn>,
    pub sign_user: *mut c_void,
    pub log: LogFn,
    pub log_user: *mut c_void,
    pub progress: ProgressFn,
    pub progress_user: *mut c_void,
    /// free bytes on the volume of out_dir, or < 0 when unknown
    pub free_bytes: i64,
    /// the framework identity the app expects now (the active OTA host folded in), or NULL: the bundle's own
    pub expected_framework_id: *const c_char,
    /// the OTA engine host the game was assembled with (sha, label), or NULL: the bundled host
    pub host_sha: *const c_char,
    pub host_label: *const c_char,
    /// tvOS brand images of the game's cover (NULL: none): the 400x240 home-screen icon, its
    /// 800x480 @2x, and the 1920x720 / 2320x720 Top Shelf banners. Read only for a tvOS export.
    pub icon_tv: *const c_char,
    pub icon_tv_2x: *const c_char,
    pub topshelf: *const c_char,
    pub topshelf_wide: *const c_char,
}

/// The app's signer behind the `CodeSigner` seam: `gameapp_sign(user, framework_dir, exe, ...)` signs `<framework_dir>/<exe>` and reports the mode and identifier it used.
struct CSigner {
    f: SignCFn,
    user: UserPtr,
}

/// What a signer's return code means (the shim's: docs of `ibuilder_sign_fn`).
pub fn sign_failure(rc: c_int, err: &str) -> String {
    match rc {
        10 => "ce bundle n'a pas de embedded.mobileprovision (installation sans profil, ou simulateur)".into(),
        11 => "embedded.mobileprovision illisible".into(),
        12 => "aucun certificat dans le Keychain de cette app : importez votre .p12 (Réglages › Certificat), ou exportez en ad hoc".into(),
        13 => "l'élément du Keychain ne contient pas de .p12".into(),
        14 => "la phrase du .p12 dépasse 511 octets : réimportez le certificat avec une phrase plus courte".into(),
        21 => "export annulé".into(),
        _ => format!("le signeur a refusé (code {rc}){}", if err.is_empty() { String::new() } else { format!(" : {err}") }),
    }
}

impl CodeSigner for CSigner {
    fn mode(&self) -> &str {
        "identity(zsign, in-memory .p12)"
    }
    fn sign(&self, t: &SignTarget<'_>) -> Result<SignReport, SignError> {
        let dir = t
            .framework
            .ok_or_else(|| SignError::Format("no folder to seal with".into()))?;
        let exe = t
            .executable
            .strip_prefix(dir)
            .map_err(|_| SignError::Format("the executable is not inside its folder".into()))?;
        let (fd, ex) = (
            c_string(&dir.to_string_lossy()),
            c_string(&exe.to_string_lossy()),
        );
        let (mut mode, mut ident, mut err) =
            ([0 as c_char; 256], [0 as c_char; 256], [0 as c_char; 1024]);
        if let Some(target_id) = t.identifier.filter(|s| !s.is_empty()) {
            if target_id.len() >= ident.len() {
                return Err(SignError::Format(
                    "signing identifier exceeds 255 bytes".into(),
                ));
            }
            // SAFETY: `ident` is a valid writable buffer of `ident.len()` bytes.
            unsafe { fill(ident.as_mut_ptr(), ident.len() as c_int, target_id) };
        }
        // SAFETY: the caller's sign callback with valid NUL-terminated inputs and writable output buffers of the stated sizes.
        let rc = unsafe {
            (self.f)(
                self.user.get(),
                fd.as_ptr(),
                ex.as_ptr(),
                mode.as_mut_ptr(),
                256,
                ident.as_mut_ptr(),
                256,
                err.as_mut_ptr(),
                1024,
            )
        };
        for b in [&mut mode[..], &mut ident[..], &mut err[..]] {
            if let Some(last) = b.last_mut() {
                *last = 0;
            }
        }
        // SAFETY: the buffers were NUL-terminated just above.
        let s = |b: &[c_char]| {
            unsafe { CStr::from_ptr(b.as_ptr()) }
                .to_string_lossy()
                .into_owned()
        };
        if rc != 0 {
            return Err(SignError::Format(sign_failure(rc, &s(&err))));
        }
        Ok(SignReport {
            mode: s(&mode),
            identifier: s(&ident),
            info: None,
        })
    }
}

/// How the game's files are held in Documents: what an export needs to know to weigh them and to say where the container goes.
struct RomfsInfo {
    kind: &'static str,
    containers: Vec<String>,
    /// bytes of the file as it is on disk (its apparent length)
    image_len: u64,
}

fn romfs_info(docs: &Path) -> Result<RomfsInfo, String> {
    use std::io::Read;
    let img = docs.join("extract").join("RomFS.img");
    let md = std::fs::metadata(&img).map_err(|e| format!("{}: {e}", img.display()))?;
    let mut magic = [0u8; 8];
    std::fs::File::open(&img)
        .and_then(|mut f| f.read_exact(&mut magic))
        .map_err(|e| format!("{}: {e}", img.display()))?;
    if &magic == b"DMROMFS1" {
        return Ok(RomfsInfo {
            kind: "full",
            containers: vec![],
            image_len: md.len(),
        });
    }
    if &magic != b"DMROMFS2" {
        return Err("extract/RomFS.img n'est ni DMROMFS1 ni DMROMFS2".into());
    }
    let (kind, containers) = sidecar_containers(docs, &romfs_nca::sidecar_path(&img))?;
    Ok(RomfsInfo {
        kind,
        containers,
        image_len: md.len(),
    })
}

/// What a DirectArchive descriptor (`<image>.src`) names: its kind (`descriptor2`: `DMSRC002`, a .nsp/.xci and maybe its update; `descriptor1`: `DMSRC001`, a .nup) and its
/// containers, Documents-relative. One reader for the base game's RomFS and for the add-ons', so both are named the same way.
fn sidecar_containers(docs: &Path, src: &Path) -> Result<(&'static str, Vec<String>), String> {
    use std::io::Read;
    let mut m = [0u8; 8];
    std::fs::File::open(src)
        .and_then(|mut f| f.read_exact(&mut m))
        .map_err(|e| format!("{}: {e}", src.display()))?;
    if &m == romfs_nca::SRC2_MAGIC {
        let sc = romfs_nca::read_sidecar(src).map_err(|e| e.to_string())?;
        let mut c = vec![sc.container];
        if let Some(u) = sc.update_container.filter(|u| !c.contains(u)) {
            c.push(u);
        }
        Ok(("descriptor2", c))
    } else if &m == ibuilder_nup::romfs_src::SRC_MAGIC {
        let (c, _) =
            ibuilder_nup::romfs_src::read_sidecar_within(docs, src).map_err(|e| e.to_string())?;
        let rel = Path::new(&c)
            .strip_prefix(docs)
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or(c);
        Ok(("descriptor1", vec![rel]))
    } else {
        Err(format!(
            "le descripteur {} n'est ni DMSRC001 ni DMSRC002",
            src.file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default()
        ))
    }
}

/// The containers of the add-on images the plan packs SPARSE (`ibuilder_export::sparse_aoc_images`: a DMROMFS2 `aoc/...img` with its `.img.src`), Documents-relative, each once.
/// An add-on copied whole into the IPA (a DMROMFS1 image, a descriptor without its image) needs nothing beside the app and is not named.  A descriptor that cannot be read
/// is an error: the plan still packs that image sparse, and an exported app without its container could not read the add-on.
#[cfg(test)]
fn aoc_containers(docs: &Path, tid: &str) -> Result<Vec<String>, String> {
    aoc_containers_except(docs, tid, &[])
}

/// `aoc_containers` but for the images in `skip` (the add-ons the export writes whole).
fn aoc_containers_except(docs: &Path, tid: &str, skip: &[&Path]) -> Result<Vec<String>, String> {
    let mut out = Vec::new();
    for img in ibuilder_export::sparse_aoc_images(docs, tid).map_err(|e| e.to_string())? {
        if skip.contains(&img.as_path()) {
            continue;
        }
        let (_, cs) = sidecar_containers(docs, &img.with_extension("img.src")).map_err(|e| {
            format!(
                "add-on {} : descripteur illisible ({e}) : l'app exportée ne saurait pas où lire ce contenu",
                img.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
            )
        })?;
        for c in cs {
            if !out.contains(&c) {
                out.push(c);
            }
        }
    }
    Ok(out)
}

/// Whether `extract/RomFS.img` is a DMROMFS2 image (a DirectArchive reference), read from its magic alone: what decides, when its descriptor cannot be read, that the
/// export would need a container it cannot name.
fn base_is_dmromfs2(docs: &Path) -> bool {
    use std::io::Read;
    let mut magic = [0u8; 8];
    std::fs::File::open(docs.join("extract").join("RomFS.img"))
        .and_then(|mut f| f.read_exact(&mut magic))
        .is_ok()
        && &magic == b"DMROMFS2"
}

/// The containers the exported app needs beside it (Documents-relative, each once), as `ibuilder_export::plan` packs: the base game's (`romfs_info`) when its RomFS goes as a
/// DirectArchive reference (a `DMROMFS2` image with no `full_image`), then those of the add-ons packed sparse. A `DMROMFS1` image (embedded, or left out with
/// `EXPORT_NO_ROMFS`) and a full image (embedded, or written beside the IPA for « sans RomFS.img »: the player imports that one file) need no container. The ONE computation `ibuilder_export_plan` and `ibuilder_export_ipa` use.
/// An error when a needed container cannot be named (a reference RomFS or a sparse add-on whose descriptor is unreadable): the plan would pack it, the app could not read it.
#[cfg(test)]
fn required_containers(
    docs: &Path,
    tid: &str,
    full_image: bool,
    flags: u32,
    info: &Result<RomfsInfo, String>,
) -> Result<Vec<String>, String> {
    export_needs(docs, tid, full_image, flags, info, false).map(|n| n.containers)
}

/// A sparse add-on image the export writes whole (`romfs_nca::write_aoc_image`) instead of packing it sparse: its path under `games/<id>/` (`aoc/0.img`), the sparse image, its descriptor.
struct AocFull {
    rel: String,
    sparse: PathBuf,
    sidecar: romfs_nca::Sidecar,
}

/// What the exported app needs beside it: the containers, and the add-ons the export writes whole so that they need none.
struct Needs {
    containers: Vec<String>,
    aoc_full: Vec<AocFull>,
}

/// `required_containers`, and with `keys` (prod.keys loaded): when the base game needs no container (a full image, embedded or imported as RomFS.img), each sparse add-on of a
/// .nsp/.xci (a `DMSRC002` descriptor) is written whole instead, so the app needs only RomFS.img, not the container and prod.keys for its DLC.  A descriptor that does
/// not read as `DMSRC002` (a .nup's) keeps the sparse way and its container.
fn export_needs(
    docs: &Path,
    tid: &str,
    full_image: bool,
    _flags: u32,
    info: &Result<RomfsInfo, String>,
    keys: bool,
) -> Result<Needs, String> {
    // a full image travels in the IPA or, with `EXPORT_NO_ROMFS`, as the RomFS.img the player imports: no container either way
    let embedded = full_image;
    let mut out = match info {
        Ok(i) if i.kind != "full" && !embedded => i.containers.clone(),
        Ok(_) => Vec::new(),
        Err(e) if !embedded && base_is_dmromfs2(docs) => {
            return Err(format!(
                "extract/RomFS.img : descripteur illisible ({e}) : l'app exportée ne saurait pas où lire le jeu"
            ));
        }
        Err(_) => Vec::new(),
    };
    let mut aoc_full = Vec::new();
    if keys && out.is_empty() {
        let game_dir = docs.join("games").join(tid);
        for img in ibuilder_export::sparse_aoc_images(docs, tid).map_err(|e| e.to_string())? {
            let Ok(sidecar) = romfs_nca::read_sidecar(&romfs_nca::sidecar_path(&img)) else {
                continue;
            };
            let Ok(rel) = img.strip_prefix(&game_dir) else {
                continue;
            };
            let rel = rel
                .components()
                .map(|c| c.as_os_str().to_string_lossy().into_owned())
                .collect::<Vec<_>>()
                .join("/");
            aoc_full.push(AocFull {
                rel,
                sparse: img,
                sidecar,
            });
        }
    }
    let skip: Vec<&Path> = aoc_full.iter().map(|a| a.sparse.as_path()).collect();
    for c in aoc_containers_except(docs, tid, &skip)? {
        if !out.contains(&c) {
            out.push(c);
        }
    }
    Ok(Needs {
        containers: out,
        aoc_full,
    })
}

struct Opts<'a> {
    app: PathBuf,
    docs: PathBuf,
    out: PathBuf,
    tid: String,
    name: String,
    pack: PathBuf,
    full: Option<PathBuf>,
    icons: Vec<(String, Vec<u8>)>,
    flags: u32,
    free: Option<u64>,
    containers: Vec<String>,
    /// add-on images written whole for this export: (path under games/<id>/, full image)
    aoc_full: Vec<(String, PathBuf)>,
    expected_fw: Option<String>,
    host_sha: Option<String>,
    host_label: Option<String>,
    _raw: &'a ExportOptions,
}

/// # Safety
/// `o` is NULL or a valid `ExportOptions` whose strings are NUL-terminated.
unsafe fn read_opts<'a>(o: *const ExportOptions) -> Result<Opts<'a>, String> {
    if o.is_null() {
        return Err("ibuilder_export: NULL options".into());
    }
    // SAFETY: `struct_size` is read before forming `&ExportOptions` so an undersized caller struct never causes UB.
    let sz = unsafe { std::ptr::addr_of!((*o).struct_size).read() } as usize;
    if sz < std::mem::size_of::<ExportOptions>() {
        return Err("ibuilder_export: struct_size too small".into());
    }
    // SAFETY: `struct_size` >= `size_of::<ExportOptions>()` verified above.
    let r = unsafe { &*o };
    // SAFETY: NUL-terminated strings or NULL, by the contract above.
    let (app, docs, out, tid, name, pack) = unsafe {
        (
            cstr(r.app_bundle),
            cstr(r.documents_dir),
            cstr(r.out_dir),
            cstr(r.title_id),
            cstr(r.game_name),
            cstr(r.shader_pack),
        )
    };
    let (Some(app), Some(docs), Some(out), Some(tid), Some(pack)) = (app, docs, out, tid, pack)
    else {
        return Err("ibuilder_export: app_bundle, documents_dir, out_dir, title_id and shader_pack are required".into());
    };
    // SAFETY: as above.
    let (full, i2, i3) = unsafe { (cstr(r.full_image), cstr(r.icon_2x), cstr(r.icon_3x)) };
    // SAFETY: NUL-terminated strings or NULL, by the contract above.
    let (itv, itv2, ts, tsw) = unsafe {
        (
            cstr(r.icon_tv),
            cstr(r.icon_tv_2x),
            cstr(r.topshelf),
            cstr(r.topshelf_wide),
        )
    };
    let mut icons = Vec::new();
    let mut named = vec![("GameIcon60x60@2x.png", i2), ("GameIcon60x60@3x.png", i3)];
    if r.flags & EXPORT_TARGET_TVOS != 0 {
        // icon_tv carries the layered Assets.car when the app could build
        // one (the tvOS home screen reads the stack inside it, never a loose
        // PNG); a .png there is the old fallback.
        let tv_name = match itv {
            Some(ref p) if p.ends_with(".car") => "Assets.car",
            _ => "GameIconTV.png",
        };
        named.extend([
            (tv_name, itv),
            ("GameIconTV@2x.png", itv2),
            ("TopShelf.png", ts),
            ("TopShelfWide.png", tsw),
        ]);
    }
    for (n, p) in named {
        if let Some(p) = p.filter(|p| !p.is_empty()) {
            let b = std::fs::read(&p).map_err(|e| format!("icône {p}: {e}"))?;
            icons.push((n.to_string(), b));
        }
    }
    Ok(Opts {
        app: app.into(),
        docs: docs.into(),
        out: out.into(),
        name: name
            .filter(|n| !n.is_empty())
            .unwrap_or_else(|| tid.clone()),
        tid,
        pack: pack.into(),
        full: full.filter(|f| !f.is_empty()).map(PathBuf::from),
        icons,
        flags: r.flags,
        free: u64::try_from(r.free_bytes).ok(),
        containers: vec![],
        aoc_full: vec![],
        // SAFETY: NUL-terminated strings or NULL, by the contract above.
        expected_fw: unsafe { cstr(r.expected_framework_id) }.filter(|v| !v.is_empty()),
        host_sha: unsafe { cstr(r.host_sha) }.filter(|v| !v.is_empty()),
        host_label: unsafe { cstr(r.host_label) },
        _raw: r,
    })
}

fn request<'a>(o: &'a Opts<'_>) -> Request<'a> {
    Request {
        app_bundle: &o.app,
        documents: &o.docs,
        out_dir: &o.out,
        title_id: &o.tid,
        game_name: &o.name,
        shader_pack: &o.pack,
        romfs: o.full.clone().map(Romfs::Full).unwrap_or(Romfs::Reference),
        icons: o.icons.clone(),
        keep_bridge: o.flags & EXPORT_KEEP_BRIDGE != 0,
        bundle_id: None,
        containers: o.containers.clone(),
        free_bytes: o.free,
        expected_framework_id: o.expected_fw.as_deref(),
        host_sha: o.host_sha.as_deref(),
        host_label: o.host_label.as_deref(),
        include_shaders: o.flags & EXPORT_NO_SHADERS == 0,
        include_romfs: o.flags & EXPORT_NO_ROMFS == 0,
        target_tvos: o.flags & EXPORT_TARGET_TVOS != 0,
        aoc_full: o.aoc_full.clone(),
        entitlement_mask: if o.flags & EXPORT_CUSTOM_ENTITLEMENTS != 0 {
            let mut m = 0u32;
            if o.flags & EXPORT_ENT_INCREASED_MEM != 0 {
                m |= ibuilder_export::ENT_INCREASED_MEMORY;
            }
            if o.flags & EXPORT_ENT_EXTENDED_VA != 0 {
                m |= ibuilder_export::ENT_EXTENDED_VA;
            }
            if o.flags & EXPORT_ENT_DEBUG_MEM != 0 {
                m |= ibuilder_export::ENT_DEBUG_MEMORY;
            }
            Some(m)
        } else {
            None
        },
    }
}

fn say(o: &ExportOptions, line: &str) {
    if let Some(f) = o.log {
        // SAFETY: the caller's log callback with a NUL-terminated line that lives for the call.
        with_c_line(line, |c| unsafe { f(o.log_user, 0, c) });
    }
}

/// `ibuilder_export_plan(o, buf, cap)`: `key=value` lines (ipa, bundle_id, app, game, shaders, romfs, total, needed, files, romfs_kind, romfs_image_len, containers, then one
/// `warning: ...` per warning), or the reason in `buf` and `IBUILDER_E_IO`. Returns the length the whole text needs (the usual buf/cap protocol).
///
/// # Safety
/// `o` is NULL or valid with NUL-terminated strings; `buf` is NULL or valid for `cap` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ibuilder_export_plan(
    o: *const ExportOptions,
    buf: *mut c_char,
    cap: c_int,
) -> c_int {
    guard(E_PANIC, || {
        // SAFETY: the contract above.
        let mut opts = match unsafe { read_opts(o) } {
            Ok(v) => v,
            Err(e) => {
                set_error(&e);
                // SAFETY: the caller's buffer contract.
                unsafe { fill(buf, cap, &e) };
                return E_BAD_ARG;
            }
        };
        let mut info = romfs_info(&opts.docs);
        let mut aoc_full_len = 0u64;
        // a .nsp/.xci game planned as a reference: the add-ons the export WILL write whole once its full image is made (« Sans RomFS.img » or an embedded
        // image), so that the sheet weighs them for those choices (the plan is asked without a full image)
        let have_keys = crate::direct::keys().is_some();
        let aoc_full_if_image: u64 = match &info {
            Ok(i) if i.kind == "descriptor2" && opts.full.is_none() && have_keys => {
                export_needs(&opts.docs, &opts.tid, true, opts.flags, &info, true)
                    .map(|n| {
                        n.aoc_full
                            .iter()
                            .map(|a| std::fs::metadata(&a.sparse).map(|m| m.len()).unwrap_or(0))
                            .sum()
                    })
                    .unwrap_or(0)
            }
            _ => 0,
        };
        opts.containers = match export_needs(
            &opts.docs,
            &opts.tid,
            opts.full.is_some(),
            opts.flags,
            &info,
            have_keys,
        ) {
            Ok(n) => {
                // the plan weighs the sparse image: a full image is as long (same layout), written beside the IPA while it is assembled
                for a in &n.aoc_full {
                    aoc_full_len += std::fs::metadata(&a.sparse).map(|m| m.len()).unwrap_or(0);
                    opts.aoc_full.push((a.rel.clone(), a.sparse.clone()));
                }
                n.containers
            }
            Err(m) => {
                set_error(&m);
                // SAFETY: the caller's buffer contract.
                unsafe { fill(buf, cap, &m) };
                return E_IO;
            }
        };
        if let Ok(i) = &mut info {
            // the `containers=` line says what the export needs, not what the descriptor names
            i.containers = opts.containers.clone();
        }
        match ibuilder_export::plan(&request(&opts)) {
            Ok(p) => {
                let mut t = format!(
                    "ipa={}\nbundle_id={}\napp={}\ngame={}\nshaders={}\nromfs={}\nromfs_omitted={}\ntotal={}\nneeded={}\nfiles={}\nshaders_omitted={}\ntotal_with_shaders={}\ntotal_without_shaders={}\n",
                    p.ipa.display(),
                    p.bundle_id,
                    p.sizes.app,
                    p.sizes.game,
                    p.sizes.shaders,
                    p.sizes.romfs,
                    p.sizes.romfs_omitted,
                    p.sizes.total,
                    p.bytes_needed().saturating_add(aoc_full_len),
                    p.sizes.files,
                    p.sizes.shaders_omitted,
                    p.total_with_shaders(),
                    p.total_without_shaders()
                );
                if let Ok(i) = &info {
                    t.push_str(&format!(
                        "romfs_kind={}\nromfs_image_len={}\ncontainers={}\naoc_full_bytes={}\n",
                        i.kind,
                        i.image_len,
                        i.containers.join(";"),
                        aoc_full_if_image
                    ));
                }
                for w in &p.warnings {
                    t.push_str(&format!("warning: {w}\n"));
                }
                // SAFETY: the caller's buffer contract.
                unsafe { fill(buf, cap, &t) }
            }
            Err(e) => {
                let m = e.to_string();
                set_error(&m);
                // SAFETY: the caller's buffer contract.
                unsafe { fill(buf, cap, &m) };
                E_IO
            }
        }
    })
}

/// `ibuilder_export_ipa(o, buf, cap)`: 0 and the report in `buf` (`ipa=`, `size=`, `bundle_id=`, `entries=`, `signed<TAB>entry<TAB>identifier<TAB>mode` per Mach-O, `warning: ...`),
/// or `IBUILDER_E_IO` (the reason in `buf` and `ibuilder_last_error()`: a missing piece, a stale framework, no room, a signer that refused, a cancel).
///
/// # Safety
/// As `ibuilder_export_plan`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ibuilder_export_ipa(
    o: *const ExportOptions,
    buf: *mut c_char,
    cap: c_int,
) -> c_int {
    guard(E_PANIC, || {
        // SAFETY: the contract above.
        let mut opts = match unsafe { read_opts(o) } {
            Ok(v) => v,
            Err(e) => {
                set_error(&e);
                // SAFETY: the caller's buffer contract.
                unsafe { fill(buf, cap, &e) };
                return E_BAD_ARG;
            }
        };
        let raw = opts._raw;
        let fail = |m: String| {
            set_error(&m);
            say(raw, &format!("export : ÉCHEC : {m}"));
            // SAFETY: the caller's buffer contract.
            unsafe { fill(buf, cap, &m) };
            E_IO
        };
        if CANCEL.load(Ordering::SeqCst) {
            return fail("export annulé".into());
        }
        let keys = crate::direct::keys();
        let needs = match export_needs(
            &opts.docs,
            &opts.tid,
            opts.full.is_some(),
            opts.flags,
            &romfs_info(&opts.docs),
            keys.is_some(),
        ) {
            Ok(n) => n,
            Err(m) => return fail(m),
        };
        opts.containers = needs.containers;
        // the add-ons written whole, in a folder beside the IPA removed once the export ends (done, failed or cancelled)
        let aoc_dir = opts
            .out
            .join(format!(".aoc-{}-{}", opts.tid, std::process::id()));
        struct RemoveDir(PathBuf);
        impl Drop for RemoveDir {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        let _aoc_dir_guard = RemoveDir(aoc_dir.clone());
        if let (Some(keys), false) = (keys, needs.aoc_full.is_empty()) {
            let say_line = |s: &str| say(raw, s);
            let say_ref: &dyn Fn(&str) = &say_line;
            for a in &needs.aoc_full {
                if CANCEL.load(Ordering::SeqCst) {
                    return fail("export annulé".into());
                }
                let dest = aoc_dir.join(&a.rel);
                if let Some(d) = dest.parent()
                    && let Err(e) = std::fs::create_dir_all(d)
                {
                    return fail(format!("{}: {e}", d.display()));
                }
                say(
                    raw,
                    &format!(
                        "export : DLC {} écrit en image complète (sans conteneur ni prod.keys)",
                        a.rel
                    ),
                );
                let iopts = ImageOptions {
                    say: Some(say_ref),
                    cancelled: Some(&|| CANCEL.load(Ordering::SeqCst)),
                    ..ImageOptions::default()
                };
                match romfs_nca::write_aoc_image(
                    &opts.docs.join(&a.sidecar.container),
                    a.sidecar.title_id,
                    keys.clone(),
                    &dest,
                    &iopts,
                ) {
                    Ok(r) => {
                        opts.free = opts.free.map(|f| f.saturating_sub(r.image_len));
                        opts.aoc_full.push((a.rel.clone(), dest));
                    }
                    Err(e) => return fail(format!("DLC {} : {e}", a.rel)),
                }
            }
        }
        let identity;
        let signing = if opts.flags & EXPORT_IDENTITY != 0 {
            let Some(f) = raw.sign else {
                return fail(
                    "la signature par certificat demande le signeur de l'app (sign)".into(),
                );
            };
            identity = CSigner {
                f,
                user: UserPtr(raw.sign_user),
            };
            Signing::Identity(&identity)
        } else {
            Signing::Adhoc
        };
        say(
            raw,
            &format!(
                "export : {} ({}), {}",
                opts.name,
                opts.tid,
                if opts.flags & EXPORT_IDENTITY != 0 {
                    "signé avec le certificat de l'app"
                } else {
                    "signé ad hoc, sans certificat"
                }
            ),
        );
        let mut last_pct = u64::MAX;
        let mut progress = |p: ibuilder_export::Progress<'_>| {
            let frac = if p.total > 0 {
                p.done as f64 / p.total as f64
            } else {
                1.0
            };
            let pct = (frac * 100.0) as u64;
            if let Some(f) = raw.progress {
                let text = c_string(p.phase);
                // SAFETY: the caller's progress callback with a NUL-terminated text.
                unsafe { f(raw.progress_user, 0, 0, text.as_ptr(), frac) };
            }
            if p.phase == "archive" && pct / 10 != last_pct / 10 {
                last_pct = pct;
                say(
                    raw,
                    &format!("export : archive {pct} % ({} Mo)", p.done >> 20),
                );
            }
        };
        let _export_active = ExportActiveGuard::enter();
        match ibuilder_export::export(&request(&opts), &signing, &mut progress, &|| {
            CANCEL.load(Ordering::SeqCst)
        }) {
            Ok(r) => {
                let mut t = format!(
                    "ipa={}\nsize={}\nbundle_id={}\nentries={}\n",
                    r.ipa.display(),
                    r.size,
                    r.bundle_id,
                    r.entries
                );
                for (n, id, m) in &r.signed {
                    t.push_str(&format!("signed\t{n}\t{id}\t{m}\n"));
                }
                for w in &r.warnings {
                    t.push_str(&format!("warning: {w}\n"));
                }
                say(
                    raw,
                    &format!("export : terminé, {} octets → {}", r.size, r.ipa.display()),
                );
                // SAFETY: the caller's buffer contract.
                unsafe { fill(buf, cap, &t) };
                0
            }
            Err(e) => fail(e.to_string()),
        }
    })
}

/// `ibuilder_export_full_image(documents_dir, image, log, log_user, progress, progress_user, buf, cap)`: writes the game's files as a full `DMROMFS1` image at `image` (absolute), read
/// through the container the DirectArchive descriptor of `Documents/extract/RomFS.img.src` names, with the keys of `ibuilder_direct_set_keys`. 0 and a report line in `buf`; `IBUILDER_E_IO`
/// otherwise (no keys, a container that is not there, a descriptor that is not a DMSRC002, a cancel).
///
/// # Safety
/// Strings NUL-terminated; `buf` NULL or valid for `cap` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ibuilder_export_full_image(
    documents_dir: *const c_char,
    image: *const c_char,
    log: LogFn,
    log_user: *mut c_void,
    progress: ProgressFn,
    progress_user: *mut c_void,
    buf: *mut c_char,
    cap: c_int,
) -> c_int {
    guard(E_PANIC, || {
        // SAFETY: the contract above.
        let (docs, image) = unsafe { (cstr(documents_dir), cstr(image)) };
        let (Some(docs), Some(image)) = (docs, image) else {
            set_error("ibuilder_export_full_image: NULL documents_dir or image");
            return E_BAD_ARG;
        };
        let fail = |m: String| {
            set_error(&m);
            // SAFETY: the caller's buffer contract.
            unsafe { fill(buf, cap, &m) };
            E_IO
        };
        if CANCEL.load(Ordering::SeqCst) {
            return fail("export annulé".into());
        }
        let docs = PathBuf::from(docs);
        let sidecar = romfs_nca::sidecar_path(&docs.join("extract").join("RomFS.img"));
        let sc = match romfs_nca::read_sidecar(&sidecar) {
            Ok(s) => s,
            Err(_) => return fail("l'image du jeu n'est pas un descripteur DirectArchive .nsp/.xci (DMSRC002) : une image complète s'exporte telle quelle, un .nup se référence".into()),
        };
        let Some(keys) = crate::direct::keys() else {
            return fail("prod.keys n'est pas chargé (ibuilder_direct_set_keys) : placez prod.keys dans Documents".into());
        };
        let container = docs.join(&sc.container);
        let update = sc.update_container.as_ref().map(|u| docs.join(u));
        let say_line = |s: &str| {
            if let Some(f) = log {
                // SAFETY: the caller's log callback with a NUL-terminated line.
                with_c_line(s, |c| unsafe { f(log_user, 0, c) });
            }
        };
        let last_pct = std::cell::Cell::new(u64::MAX);
        let progress_fn = |done: u64, total: u64| {
            let frac = if total > 0 {
                (done as f64 / total as f64).clamp(0.0, 1.0)
            } else {
                1.0
            };
            if let Some(f) = progress {
                let text = c_string("romfs");
                // SAFETY: the caller's progress callback with a NUL-terminated text.
                unsafe { f(progress_user, 0, 0, text.as_ptr(), frac) };
            }
            let pct = (frac * 100.0) as u64;
            if pct / 10 != last_pct.get() / 10 {
                last_pct.set(pct);
                say_line(&format!(
                    "export : image complète {pct} % ({} Mo)",
                    done >> 20
                ));
            }
        };
        let say_ref: &dyn Fn(&str) = &say_line;
        let opts = ImageOptions {
            say: Some(say_ref),
            cancelled: Some(&|| CANCEL.load(Ordering::SeqCst)),
            // the title the descriptor was written for: a collection's game exports its own RomFS, not the container's default one
            title: Some(sc.title_id),
            ..ImageOptions::default()
        };
        match romfs_nca::write_image_with_progress(
            &container,
            update.as_deref(),
            keys,
            Path::new(&image),
            &opts,
            Some(&progress_fn),
        ) {
            Ok(r) => {
                let line = format!(
                    "{}: {} fichiers, {} octets, {} fils",
                    r.image.display(),
                    r.files,
                    r.image_len,
                    r.threads
                );
                // SAFETY: the caller's buffer contract.
                unsafe { fill(buf, cap, &line) };
                0
            }
            Err(e) => fail(e.to_string()),
        }
    })
}

/// `ibuilder_export_built_game(documents_dir, buf, cap)`: the title id (upper case) of the game the last build left in Documents (the `title_id` row of `profile.tsv`): the one game
/// that can be exported, the framework and `extract/` being its. 0 and the id in `buf`; `IBUILDER_E_IO` when nothing was built.
///
/// # Safety
/// `documents_dir` NUL-terminated; `buf` NULL or valid for `cap` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ibuilder_export_built_game(
    documents_dir: *const c_char,
    buf: *mut c_char,
    cap: c_int,
) -> c_int {
    guard(E_PANIC, || {
        // SAFETY: the contract above.
        let Some(docs) = (unsafe { cstr(documents_dir) }) else {
            set_error("ibuilder_export_built_game: NULL documents_dir");
            return E_BAD_ARG;
        };
        match ibuilder_export::current_title_id(Path::new(&docs)) {
            Some(id) => {
                // SAFETY: the caller's buffer contract.
                unsafe { fill(buf, cap, &id) };
                0
            }
            None => E_IO,
        }
    })
}

/// `ibuilder_export_cancel()`: the running export session (`ibuilder_export_full_image` and/or `ibuilder_export_ipa`) ends at its next step and returns `IBUILDER_E_IO` ("export annulé").
#[unsafe(no_mangle)]
pub extern "C" fn ibuilder_export_cancel() {
    CANCEL.store(true, Ordering::SeqCst);
}

/// `ibuilder_export_reset_cancel()`: clears the export cancel flag once at the start of a new export session, so a cancel raised during pre-export steps or between phases is never lost.
#[unsafe(no_mangle)]
pub extern "C" fn ibuilder_export_reset_cancel() {
    CANCEL.store(false, Ordering::SeqCst);
}

/// `ibuilder_export_is_cancelled()`: returns 1 while `ibuilder_export_ipa` is running and `ibuilder_export_cancel()` was called, else 0.
/// Polled cooperatively by the C zsign shim during `CodeResources` hashing so cancelling an identity-signed export stops mid-file without affecting later non-export signings.
#[unsafe(no_mangle)]
pub extern "C" fn ibuilder_export_is_cancelled() -> c_int {
    i32::from(EXPORT_ACTIVE.load(Ordering::SeqCst) && CANCEL.load(Ordering::SeqCst))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn romfs_info_emits_relative_container_for_descriptor1_nup() {
        let dir = std::env::temp_dir().join(format!("ibuilder-ffi-desc1-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let extract = dir.join("extract");
        let games = dir.join("games");
        std::fs::create_dir_all(&extract).unwrap();
        std::fs::create_dir_all(&games).unwrap();
        let nup = games.join("Demo.nup");
        std::fs::write(&nup, b"NUP0").unwrap();
        std::fs::write(extract.join("RomFS.img"), b"DMROMFS200000000").unwrap();
        ibuilder_nup::romfs_src::write_sidecar_within(
            &dir,
            &extract.join("RomFS.img.src"),
            &nup,
            &[],
        )
        .unwrap();
        let info = romfs_info(&dir).unwrap();
        assert_eq!(info.kind, "descriptor1");
        assert_eq!(info.containers, vec!["games/Demo.nup".to_string()]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    fn sidecar2(container: &str) -> Vec<u8> {
        romfs_nca::Sidecar {
            flags: 0,
            title_id: 0x0100DFA027504000,
            logical_len: 1000,
            tables: (0, 100),
            tables_sha256: [0; 32],
            container: container.into(),
            update_container: None,
            program: "p.nca".into(),
            update: None,
            segments: vec![romfs_nca::Segment {
                img_off: 32,
                len: 1000,
                logical_off: 0,
            }],
        }
        .encode()
        .unwrap()
    }

    /// A DMROMFS2 image the export packs sparse: its header names an index that ends the file
    fn dmromfs2(p: &Path) {
        let idx = [9u8; 16];
        let idx_off = 64u64;
        let mut v = b"DMROMFS2".to_vec();
        v.extend_from_slice(&idx_off.to_le_bytes());
        v.extend_from_slice(&(idx.len() as u64).to_le_bytes());
        v.resize(idx_off as usize, 0);
        v.extend_from_slice(&idx);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, v).unwrap();
    }

    #[test]
    fn required_containers_refuse_a_needed_container_they_cannot_name() {
        const TID: &str = "0100DFA027504001";
        let dir = std::env::temp_dir().join(format!("ibuilder-ffi-unnamed-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        // a sparse add-on whose descriptor is garbage: the plan packs it sparse, so its container is needed and cannot be named
        let aoc = dir.join("games").join(TID).join("aoc");
        dmromfs2(&aoc.join("d1.img"));
        std::fs::write(aoc.join("d1.img.src"), b"garbage!").unwrap();
        let none: Result<RomfsInfo, String> = Err("no RomFS".into());
        let err = required_containers(&dir, TID, false, 0, &none).unwrap_err();
        assert!(
            err.contains("d1.img") && err.contains("descripteur illisible"),
            "{err}"
        );
        std::fs::remove_file(aoc.join("d1.img.src")).unwrap();
        assert_eq!(
            required_containers(&dir, TID, false, 0, &none).unwrap(),
            Vec::<String>::new(),
            "no descriptor: copied whole, nothing needed"
        );

        // a DMROMFS2 base whose descriptor cannot be read: refused when it goes as a reference, fine when a full image is embedded
        let extract = dir.join("extract");
        std::fs::create_dir_all(&extract).unwrap();
        std::fs::write(extract.join("RomFS.img"), b"DMROMFS200000000").unwrap();
        std::fs::write(extract.join("RomFS.img.src"), b"garbage!").unwrap();
        let info = romfs_info(&dir);
        assert!(info.is_err());
        let err = required_containers(&dir, TID, false, 0, &info).unwrap_err();
        assert!(err.contains("RomFS.img"), "{err}");
        assert_eq!(
            required_containers(&dir, TID, true, EXPORT_NO_ROMFS, &info).unwrap(),
            Vec::<String>::new(),
            "left out with a full image written beside the IPA: the player imports RomFS.img, no container"
        );
        assert_eq!(
            required_containers(&dir, TID, true, 0, &info).unwrap(),
            Vec::<String>::new(),
            "embedded full image: no container"
        );
        // no RomFS image at all: nothing is needed
        std::fs::remove_dir_all(&extract).unwrap();
        assert_eq!(
            required_containers(&dir, TID, false, 0, &romfs_info(&dir)).unwrap(),
            Vec::<String>::new()
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn required_containers_follow_what_the_plan_packs_for_every_romfs_case() {
        const TID: &str = "0100DFA027504000";
        let dir =
            std::env::temp_dir().join(format!("ibuilder-ffi-required-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let aoc = dir.join("games").join(TID).join("aoc");
        // packed sparse: its container is needed
        dmromfs2(&aoc.join("d1.img"));
        std::fs::write(aoc.join("d1.img.src"), sidecar2("games/DLC1.nsp")).unwrap();
        // a full (DMROMFS1) add-on image is copied whole: its descriptor's container is NOT needed
        std::fs::write(
            aoc.join("d2.img"),
            [b"DMROMFS1".as_slice(), &[0u8; 40]].concat(),
        )
        .unwrap();
        std::fs::write(aoc.join("d2.img.src"), sidecar2("games/DLC2.nsp")).unwrap();
        // a descriptor without its image: nothing is packed sparse
        std::fs::write(aoc.join("d3.img.src"), sidecar2("games/DLC3.nsp")).unwrap();
        // a nested add-on image is walked by the plan
        dmromfs2(&aoc.join("sub").join("d4.img"));
        std::fs::write(
            aoc.join("sub").join("d4.img.src"),
            sidecar2("games/DLC4.nsp"),
        )
        .unwrap();
        // the same container twice is named once
        dmromfs2(&aoc.join("d5.img"));
        std::fs::write(aoc.join("d5.img.src"), sidecar2("games/DLC1.nsp")).unwrap();
        // what the plan itself packs sparse
        let sparse: Vec<String> = ibuilder_export::sparse_aoc_images(&dir, TID)
            .unwrap()
            .iter()
            .map(|p| p.strip_prefix(&aoc).unwrap().to_string_lossy().into_owned())
            .collect();
        assert_eq!(sparse, ["d1.img", "d5.img", "sub/d4.img"]);
        let aoc_want = ["games/DLC1.nsp", "games/DLC4.nsp"];
        assert_eq!(
            aoc_containers(&dir, TID).expect("readable descriptors"),
            aoc_want
        );

        let base = || -> Vec<(&str, Result<RomfsInfo, String>, Vec<&str>)> {
            vec![
                (
                    "full",
                    Ok(RomfsInfo {
                        kind: "full",
                        containers: vec![],
                        image_len: 1,
                    }),
                    vec![],
                ),
                (
                    "descriptor2",
                    Ok(RomfsInfo {
                        kind: "descriptor2",
                        containers: vec!["games/Game.nsp".into(), "games/Update.nsp".into()],
                        image_len: 1,
                    }),
                    vec!["games/Game.nsp", "games/Update.nsp"],
                ),
                (
                    "descriptor1",
                    Ok(RomfsInfo {
                        kind: "descriptor1",
                        containers: vec!["games/Game.nup".into()],
                        image_len: 1,
                    }),
                    vec!["games/Game.nup"],
                ),
                ("unreadable", Err("no RomFS.img".into()), vec![]),
            ]
        };
        for (name, info, base_containers) in base() {
            for full_image in [false, true] {
                for flags in [0, EXPORT_NO_ROMFS] {
                    // as `ibuilder_export::plan`: the base RomFS goes as a reference (its container needed) when it is a DMROMFS2 image and no full image was written
                    // (embedded, or beside the IPA with EXPORT_NO_ROMFS: the player imports that RomFS.img)
                    let reference = matches!(name, "descriptor1" | "descriptor2") && !full_image;
                    let mut want: Vec<&str> = if reference {
                        base_containers.clone()
                    } else {
                        vec![]
                    };
                    want.extend(aoc_want);
                    assert_eq!(
                        required_containers(&dir, TID, full_image, flags, &info)
                            .expect("readable descriptors"),
                        want,
                        "{name} full_image={full_image} flags={flags:#x}"
                    );
                    // with prod.keys loaded and a base that needs no container, the sparse .nsp/.xci add-ons are written whole: the app needs no container at all
                    let n = export_needs(&dir, TID, full_image, flags, &info, true)
                        .expect("readable descriptors");
                    let whole: Vec<&str> = n.aoc_full.iter().map(|a| a.rel.as_str()).collect();
                    if reference {
                        assert_eq!(n.containers, want, "{name} keys, reference base");
                        assert!(whole.is_empty(), "{name} keys, reference base: {whole:?}");
                    } else {
                        assert!(n.containers.is_empty(), "{name} keys: {:?}", n.containers);
                        assert_eq!(
                            whole,
                            ["aoc/d1.img", "aoc/d5.img", "aoc/sub/d4.img"],
                            "{name} keys"
                        );
                        assert_eq!(n.aoc_full[0].sidecar.container, "games/DLC1.nsp");
                    }
                }
            }
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn c_signer_passes_target_identifier_to_callback() {
        unsafe extern "C" fn echo_sign(
            _user: *mut c_void,
            _dir: *const c_char,
            _exe: *const c_char,
            mode: *mut c_char,
            mode_cap: c_int,
            ident: *mut c_char,
            ident_cap: c_int,
            _err: *mut c_char,
            _err_cap: c_int,
        ) -> c_int {
            unsafe { fill(mode, mode_cap, "test-mode") };
            // Keep caller-supplied identifier if present, else use default
            let got = unsafe { CStr::from_ptr(ident) }
                .to_string_lossy()
                .into_owned();
            if got.is_empty() {
                unsafe { fill(ident, ident_cap, "dev.ibuilder.app") };
            }
            0
        }
        let signer = CSigner {
            f: echo_sign,
            user: UserPtr(std::ptr::null_mut()),
        };
        let fw = Path::new("/tmp/Game.app");
        let exe = fw.join("Game");
        let report = signer
            .sign(&SignTarget {
                executable: &exe,
                framework: Some(fw),
                identifier: Some("dev.ibuildernx.game.0100000000010000"),
            })
            .unwrap();
        assert_eq!(report.identifier, "dev.ibuildernx.game.0100000000010000");
        assert_eq!(report.mode, "test-mode");
    }
}

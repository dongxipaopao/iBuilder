//! The app's side of mods and cheats: what the game sheet lists, switches and imports. A port of `GameAppMods.cs` (iBuilderRust's C# importer), over the same
//! canonical store the chain reads (see the crate docs). Nothing here applies a mod: exefs patches are applied by stage 2, RomFS files and cheats at each boot.
//!
//! The layouts the importer recognises (a folder in a path is matched without regard to case):
//!
//! ```text
//! Atmosphere    [atmosphere/]contents/<title id>/romfs/..., .../exefs/<build id>.ips, .../cheats/<build id>.txt
//!               [atmosphere/]exefs_patches/<name>/<build id>.ips (or .pchtxt)
//! Ryujinx/yuzu  mods/contents/<title id>/<mod name>/romfs|exefs|cheats/..., load/<title id>/<mod name>/romfs|exefs|cheats/...
//! loose         <mod name>/romfs|exefs|cheats/... at any depth, a .pchtxt or .ips anywhere, <build id>.txt under a cheats folder
//! ```
//!
//! A title id in the path keeps the entry only for this game (its base id, or its update's: base + 0x800); an entry with none is kept. Once the game has been
//! built the NSOs' build ids are known (`build_ids.txt`): an .ips, a cheat file or a .pchtxt that names none of them belongs to another version of the game
//! and is left out (and said).

use crate::patch::{parse_pchtxt, stem_bid};
use crate::pyfmt;
use crate::store::{
    ModState, exefs_signature, files, game_dir, list_mods, mods_dir, read_state, state_path,
};
use crate::zip::Zip;
use crate::{APPLIED_NAME, BUILD_IDS_NAME, cheat_sections, is_module_name};
use hc_core::path::{remove_dir_all_under, single_normal_component};
use std::collections::BTreeSet;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

/// Refused above this much unpacked data in one import (a zip's declared sizes are checked before anything is written).
pub const IMPORT_CAP: u64 = 4 << 30;

/// One stored mod, as the sheet lists it. `patches` are the `.pchtxt` blocks (name, on now, in the file's own order), `cheats` the `[sections]` of its cheat
/// files (name, on now).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModInfo {
    pub name: String,
    pub enabled: bool,
    pub romfs_files: usize,
    pub exefs_files: usize,
    pub cheat_files: usize,
    pub patches: Vec<(String, bool)>,
    pub cheats: Vec<(String, bool)>,
    pub bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportReport {
    pub mods: Vec<String>,
    pub kept: usize,
    pub notes: Vec<String>,
}

// ---- the state ------------------------------------------------------------------------------------------------------------------------------------

/// `WriteState`: sorted, atomic (unique temp, fsync, rename, dir fsync): the boot reads it.
pub fn write_state(docs: &Path, tid: &str, s: &ModState) -> io::Result<()> {
    let mut out = String::new();
    for (m, on) in &s.mods {
        out.push_str(&format!("mod\t{m}\t{}\n", *on as u8));
    }
    for ((m, n), on) in &s.patch {
        out.push_str(&format!("patch\t{m}\t{n}\t{}\n", *on as u8));
    }
    for ((m, n), on) in &s.cheat {
        out.push_str(&format!("cheat\t{m}\t{n}\t{}\n", *on as u8));
    }
    let path = state_path(docs, tid);
    hc_core::util::write_atomic(&path, out.as_bytes()).map_err(|e| match e {
        hc_core::Error::Io { source, .. } => source,
        other => io::Error::other(other.to_string()),
    })
}

fn plain(s: &str) -> bool {
    is_module_name(s) && single_normal_component(s) && !s.contains(['\t', '\n', '\r'])
}

fn state_of(docs: &Path, tid: &str) -> Result<ModState, String> {
    read_state(&state_path(docs, tid)).map_err(|e| format!("mods.tsv illisible : {e}"))
}

/// `SetMod` / `SetPatch` / `SetCheat`: `kind` is `mod`, `patch` or `cheat` (`name` is the block or section; `None` for a mod).
pub fn set(
    docs: &Path,
    tid: &str,
    kind: &str,
    module: &str,
    name: Option<&str>,
    on: bool,
) -> Result<(), String> {
    if !plain(module) {
        return Err("nom de mod invalide".into());
    }
    let mut s = state_of(docs, tid)?;
    match (kind, name) {
        ("mod", _) => {
            s.mods.insert(module.to_string(), on);
        }
        ("patch", Some(n)) if !n.contains(['\t', '\n', '\r']) => {
            s.patch.insert((module.to_string(), n.to_string()), on);
        }
        ("cheat", Some(n)) if !n.contains(['\t', '\n', '\r']) => {
            s.cheat.insert((module.to_string(), n.to_string()), on);
        }
        _ => return Err("réglage de mod invalide".into()),
    }
    write_state(docs, tid, &s).map_err(|e| format!("mods.tsv non écrit : {e}"))
}

/// `Delete`: the mod's folder and every row of `mods.tsv` that names it.
pub fn delete(docs: &Path, tid: &str, module: &str) -> Result<(), String> {
    if !plain(module) {
        return Err("nom de mod invalide".into());
    }
    let root = mods_dir(docs, tid);
    let dir = root.join(module);
    if dir.is_dir() {
        // confined to the game's mods folder: a `mods` or game folder that is a link elsewhere is refused, not emptied
        remove_dir_all_under(&root, &dir).map_err(|e| format!("{module} : {e}"))?;
    }
    let mut s = state_of(docs, tid)?;
    s.mods.remove(module);
    s.patch.retain(|(m, _), _| m != module);
    s.cheat.retain(|(m, _), _| m != module);
    write_state(docs, tid, &s).map_err(|e| format!("mods.tsv non écrit : {e}"))
}

// ---- reading ---------------------------------------------------------------------------------------------------------------------------------------

fn hex(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_hexdigit())
}

/// The build ids the chain recorded (the NSOs of this game's ExeFS), full upper-case hex; empty before the first build.
pub fn build_ids(docs: &Path, tid: &str) -> Vec<String> {
    let Ok(text) = fs::read_to_string(game_dir(docs, tid).join(BUILD_IDS_NAME)) else {
        return vec![];
    };
    text.lines()
        .filter_map(|l| l.split('\t').nth(1))
        .map(str::trim)
        .filter(|b| hex(b))
        .map(|b| b.to_uppercase())
        .collect()
}

/// `BidMatches`: does a file's build id (16 or more hex digits; a trailing run of zero bytes is dropped by some tools) name an NSO whose id is `nso` (hex)?
fn bid_hex_matches(wanted: &str, nso: &str) -> bool {
    if wanted.len() < 16 || !hex(wanted) {
        return false;
    }
    // whole zero bytes only: trimming single '0' digits made « …780 » the prefix « …78 », which named another NSO (« …781… »)
    let mut w = wanted.to_uppercase();
    while w.len() >= 2 && w.ends_with("00") {
        w.truncate(w.len() - 2);
    }
    !w.is_empty() && nso.to_uppercase().starts_with(&w)
}

fn matches_any(wanted: &str, known: &[String]) -> bool {
    known.iter().any(|k| bid_hex_matches(wanted, k))
}

fn text_of(path: &Path) -> String {
    fs::read(path)
        .map(|b| String::from_utf8_lossy(&b).into_owned())
        .unwrap_or_default()
}

/// `List`: the stored mods by name; the first in this order wins a RomFS file two mods both carry.
pub fn list(docs: &Path, tid: &str) -> Vec<ModInfo> {
    let state = read_state(&state_path(docs, tid)).unwrap_or_default();
    let known = build_ids(docs, tid);
    let root = mods_dir(docs, tid);
    let mut out = Vec::new();
    for name in list_mods(docs, tid) {
        let dir = root.join(&name);
        let rom = files(&dir.join("romfs"));
        let exe = files(&dir.join("exefs"));
        let chf = files(&dir.join("cheats"));
        let mut patches: Vec<(String, bool)> = Vec::new();
        for rel in &exe {
            if !rel.to_lowercase().ends_with(".pchtxt") {
                continue;
            }
            let Ok(found) = parse_pchtxt(&text_of(&dir.join("exefs").join(rel)), &name, rel) else {
                continue;
            };
            for p in found {
                if known.is_empty() || matches_any(&p.bid, &known) {
                    let on = state
                        .patch
                        .get(&(name.clone(), p.name.clone()))
                        .copied()
                        .unwrap_or(p.on);
                    patches.push((p.name, on));
                }
            }
        }
        let mut cheats: Vec<(String, bool)> = Vec::new();
        for rel in &chf {
            for c in cheat_sections(&text_of(&dir.join("cheats").join(rel))) {
                if !cheats.iter().any(|(n, _)| *n == c) {
                    let on = state
                        .cheat
                        .get(&(name.clone(), c.clone()))
                        .copied()
                        .unwrap_or(false);
                    cheats.push((c, on));
                }
            }
        }
        let size = |sub: &str, v: &[String]| -> u64 {
            v.iter()
                .map(|r| {
                    fs::metadata(dir.join(sub).join(r))
                        .map(|m| m.len())
                        .unwrap_or(0)
                })
                .sum()
        };
        out.push(ModInfo {
            enabled: state.mods.get(&name).copied().unwrap_or(false),
            romfs_files: rom.len(),
            exefs_files: exe.len(),
            cheat_files: chf.len(),
            bytes: size("romfs", &rom) + size("exefs", &exe) + size("cheats", &chf),
            patches,
            cheats,
            name,
        });
    }
    out
}

fn clean(s: &str) -> String {
    s.replace(['\t', '\n', '\r'], " ")
}

/// What `ibuilder_mods_list` returns: `mod TAB name TAB on TAB romfs TAB exefs TAB cheat files TAB bytes`, then that mod's
/// `patch TAB mod TAB name TAB on` and `cheat TAB mod TAB name TAB on` rows.
pub fn list_tsv(docs: &Path, tid: &str) -> String {
    let mut out = String::new();
    for m in list(docs, tid) {
        out.push_str(&format!(
            "mod\t{}\t{}\t{}\t{}\t{}\t{}\n",
            clean(&m.name),
            m.enabled as u8,
            m.romfs_files,
            m.exefs_files,
            m.cheat_files,
            m.bytes
        ));
        for (n, on) in &m.patches {
            out.push_str(&format!(
                "patch\t{}\t{}\t{}\n",
                clean(&m.name),
                clean(n),
                *on as u8
            ));
        }
        for (n, on) in &m.cheats {
            out.push_str(&format!(
                "cheat\t{}\t{}\t{}\n",
                clean(&m.name),
                clean(n),
                *on as u8
            ));
        }
    }
    out
}

/// `ExefsChangedSinceBuild`: the enabled mods' exefs patches differ from what the last rewrite applied (`mods.applied`): the game has to be rebuilt for them.
pub fn rebuild_needed(docs: &Path, tid: &str) -> bool {
    let applied = fs::read_to_string(game_dir(docs, tid).join(APPLIED_NAME)).unwrap_or_default();
    match exefs_signature(docs, tid) {
        Ok(sig) => applied != sig,
        Err(_) => true,
    }
}

// ---- importing -------------------------------------------------------------------------------------------------------------------------------------

const GENERIC: [&str; 7] = [
    "atmosphere",
    "contents",
    "mods",
    "load",
    "mod",
    "exefs_patches",
    "titles",
];

fn is_title_seg(s: &str) -> bool {
    s.len() == 16 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

/// `SafeName`: a mod's folder name made safe: no path separators, no control characters, not empty, not hidden, not `.`/`..`, at most 64 characters.
pub fn safe_name(name: &str) -> String {
    let mapped: String = name
        .chars()
        .map(|c| {
            if c.is_control() || "/\\:*?\"<>|".contains(c) {
                '_'
            } else {
                c
            }
        })
        .collect();
    let s = mapped
        .trim_start_matches(|c: char| c == '.' || c.is_whitespace())
        .trim_end();
    let s: String = if s.chars().count() > 64 {
        s.chars().take(64).collect::<String>().trim().to_string()
    } else {
        s.to_string()
    };
    if s.is_empty() || s == "." || s == ".." || !single_normal_component(&s) {
        "Mod".to_string()
    } else {
        s
    }
}

struct Class {
    module: Option<String>,
    kind: &'static str,
    rel: String,
    tid: Option<String>,
}

fn ends(file: &str, ext: &str) -> bool {
    file.to_lowercase().ends_with(ext)
}

/// What a path is: the mod's name (`None`: "the source's name"), the kind (`romfs`, `exefs`, `cheats`), the path inside the kind's folder and a title id in
/// the path; `None` when the layouts above do not recognise it.
fn classify(path: &str) -> Option<Class> {
    let seg: Vec<&str> = path.split('/').collect();
    let (file, dirs) = seg.split_last()?;
    let tid = dirs
        .iter()
        .find(|s| is_title_seg(s))
        .map(|s| s.to_uppercase());
    let a = dirs
        .iter()
        .position(|s| ["romfs", "exefs", "cheats"].contains(&s.to_lowercase().as_str()));
    let named =
        |prev: &str| !is_title_seg(prev) && !GENERIC.contains(&prev.to_lowercase().as_str());
    if let Some(a) = a {
        let kind: &'static str = match seg[a].to_lowercase().as_str() {
            "romfs" => "romfs",
            "exefs" => "exefs",
            _ => "cheats",
        };
        let module = if a > 0 && named(seg[a - 1]) {
            Some(seg[a - 1].to_string())
        } else {
            None
        };
        let rel = seg[a + 1..].join("/");
        if kind == "cheats" && !(ends(file, ".txt") && stem_bid(file).is_some()) {
            return None;
        }
        if kind == "exefs" && !(ends(file, ".ips") || ends(file, ".pchtxt")) {
            return None;
        }
        return Some(Class {
            module,
            kind,
            rel,
            tid,
        });
    }
    // exefs_patches/<name>/<build id>.ips, and a loose .ips or .pchtxt
    if ends(file, ".ips") || ends(file, ".pchtxt") {
        let ep = seg
            .iter()
            .position(|s| s.eq_ignore_ascii_case("exefs_patches"));
        let module = match ep {
            Some(ep) if ep + 2 < seg.len() => Some(seg[ep + 1].to_string()),
            _ => dirs.last().filter(|p| named(p)).map(|p| p.to_string()),
        };
        return Some(Class {
            module,
            kind: "exefs",
            rel: file.to_string(),
            tid,
        });
    }
    None
}

enum Origin {
    Zip(usize),
    File(PathBuf),
}

struct Entry {
    path: String,
    origin: Origin,
    size: u64,
}

enum Source {
    Zip(Zip),
    Folder,
}

impl Source {
    fn copy_to(&mut self, e: &Entry, out: &mut dyn Write) -> io::Result<()> {
        match (&mut *self, &e.origin) {
            (Source::Zip(z), Origin::Zip(i)) => z.extract(*i, out).map(|_| ()),
            (_, Origin::File(p)) => {
                let mut f = fs::File::open(p)?;
                io::copy(&mut f, out).map(|_| ())
            }
            _ => Err(io::Error::other("source inconnue")),
        }
    }
    fn read(&mut self, e: &Entry) -> io::Result<Vec<u8>> {
        let mut v = Vec::new();
        self.copy_to(e, &mut v)?;
        Ok(v)
    }
}

fn junk(path: &str) -> bool {
    let name = path.rsplit('/').next().unwrap_or(path);
    path.split('/').any(|s| s == "__MACOSX") || name == ".DS_Store" || name.starts_with("._")
}

fn zip_entries(z: &Zip) -> Vec<Entry> {
    let mut out = Vec::new();
    for (i, m) in z.members.iter().enumerate() {
        let p = m.name.replace('\\', "/");
        if p.ends_with('/') || p.starts_with('/') {
            continue;
        }
        let seg: Vec<&str> = p.split('/').collect();
        if seg.iter().any(|s| {
            let t = s.trim();
            t.is_empty()
                || t == ".."
                || t == "."
                || t.trim_start_matches(|c: char| c == '.' || c.is_whitespace())
                    .is_empty()
        }) || junk(&p)
        {
            continue;
        }
        out.push(Entry {
            path: p,
            origin: Origin::Zip(i),
            size: m.size,
        });
    }
    out
}

fn folder_entries(root: &Path) -> Vec<Entry> {
    fn walk(dir: &Path, rel: &str, out: &mut Vec<Entry>) {
        let Ok(rd) = fs::read_dir(dir) else { return };
        for e in rd.filter_map(|e| e.ok()) {
            let Ok(name) = e.file_name().into_string() else {
                continue;
            };
            let path = e.path();
            let Ok(md) = fs::symlink_metadata(&path) else {
                continue;
            };
            let r = if rel.is_empty() {
                name.clone()
            } else {
                format!("{rel}/{name}")
            };
            if md.file_type().is_symlink() {
                continue; // never followed: a link must not lead the importer out of the folder the user picked
            }
            if md.is_dir() {
                if name != "__MACOSX" && out.len() < 200_000 {
                    walk(&path, &r, out);
                }
            } else if md.is_file() && !junk(&r) {
                out.push(Entry {
                    path: r,
                    origin: Origin::File(path),
                    size: md.len(),
                });
            }
        }
    }
    let mut out = Vec::new();
    walk(root, "", &mut out);
    out.sort_by(|a, b| a.path.cmp(&b.path));
    out
}

struct Placed {
    module: String,
    kind: &'static str,
    rel: String,
    idx: usize,
}

/// `Import`: keep what belongs to this game from `entries`, store it as mods named after the folders it came in (`source_name` for files that name none) and
/// turn each new mod on. `Err` is the reason when nothing is kept (French, ready to show).
fn import(
    docs: &Path,
    tid: &str,
    mut src: Source,
    entries: Vec<Entry>,
    source_name: &str,
) -> Result<ImportReport, String> {
    let base =
        u64::from_str_radix(tid, 16).map_err(|_| "identifiant de titre invalide".to_string())?;
    let tid_up = tid.to_uppercase();
    let update = format!("{:016X}", base | 0x800);
    let known = build_ids(docs, tid);
    let mut placed: Vec<Placed> = Vec::new();
    let mut other_titles = BTreeSet::new();
    let (mut other_builds, mut unrecognised, mut ips_no_bid, mut unusable) =
        (0usize, 0usize, 0usize, 0usize);
    for (idx, e) in entries.iter().enumerate() {
        let Some(c) = classify(&e.path) else {
            unrecognised += 1;
            continue;
        };
        if let Some(t) = &c.tid
            && *t != tid_up
            && *t != update
        {
            other_titles.insert(t.clone());
            continue;
        }
        let file = c.rel.rsplit('/').next().unwrap_or(&c.rel).to_string();
        let is_ips = c.kind == "exefs" && ends(&file, ".ips");
        if is_ips && stem_bid(&file).is_none() {
            ips_no_bid += 1;
            continue;
        }
        if !known.is_empty() {
            let bid = if c.kind == "cheats" || is_ips {
                stem_bid(&file)
            } else {
                None
            };
            let keep = if let Some(b) = bid {
                matches_any(&b, &known)
            } else if c.kind == "exefs" {
                // a .pchtxt: kept when some @nsobid- in it is one of ours
                let text =
                    String::from_utf8_lossy(&src.read(e).map_err(|x| format!("{} : {x}", e.path))?)
                        .into_owned();
                match parse_pchtxt(&text, "", &file) {
                    Ok(p) => p.iter().any(|p| matches_any(&p.bid, &known)),
                    Err(_) => {
                        unusable += 1;
                        continue;
                    }
                }
            } else {
                true
            };
            if !keep {
                other_builds += 1;
                continue;
            }
        }
        if c.rel
            .split('/')
            .any(|s| s.is_empty() || s == ".." || s == ".")
        {
            unrecognised += 1;
            continue;
        }
        placed.push(Placed {
            module: safe_name(c.module.as_deref().unwrap_or(source_name)),
            kind: c.kind,
            rel: c.rel,
            idx,
        });
    }
    let mut notes = Vec::new();
    if !other_titles.is_empty() {
        let shown: Vec<&str> = other_titles.iter().take(3).map(String::as_str).collect();
        notes.push(format!(
            "laissé de côté : des fichiers d'autres jeux ({}{})",
            shown.join(", "),
            if other_titles.len() > 3 { ", ..." } else { "" }
        ));
    }
    if other_builds > 0 {
        notes.push(format!("laissé de côté : {other_builds} fichier(s) d'une autre version du jeu (leur identifiant de build n'est pas celui de ce jeu)"));
    }
    if ips_no_bid > 0 {
        notes.push(format!("laissé de côté : {ips_no_bid} fichier(s) .ips dont le nom n'est pas un identifiant de build (impossible de savoir pour quel jeu)"));
    }
    if unusable > 0 {
        notes.push(format!("laissé de côté : {unusable} fichier(s) .pchtxt illisible(s) (valeur entre guillemets non prise en charge)"));
    }
    if placed.is_empty() {
        let why = if notes.is_empty() {
            String::new()
        } else {
            format!(" {}.", notes.join(" ; "))
        };
        let hint = if unrecognised > 0 && notes.is_empty() {
            " Attendu : atmosphere/contents/<identifiant du titre>/romfs, exefs ou cheats, un dossier mods/<nom>/romfs|exefs|cheats, ou un patch .pchtxt / .ips."
        } else {
            ""
        };
        return Err(format!(
            "Rien là-dedans n'est un mod pour ce jeu.{why}{hint}"
        ));
    }
    // sizes a damaged or crafted archive declares: saturating, a sum that wrapped past u64::MAX passed the cap
    let declared: u64 = placed
        .iter()
        .fold(0u64, |t, p| t.saturating_add(entries[p.idx].size));
    if declared > IMPORT_CAP {
        return Err(format!(
            "{} Gio à copier : au-delà de la limite d'un import (4 Gio).",
            declared >> 30
        ));
    }

    // Everything is written beside the store first and moved in at the end: a failure half way (no space, a damaged archive) leaves the mods as they were.
    static N: AtomicU64 = AtomicU64::new(0);
    let root = mods_dir(docs, tid);
    let stage = root.join(format!(
        ".import-{}-{}",
        std::process::id(),
        N.fetch_add(1, Ordering::SeqCst)
    ));
    let _ = fs::remove_dir_all(&stage);
    let write_all = |src: &mut Source| -> Result<(), String> {
        for p in &placed {
            if !single_normal_component(&p.module) {
                return Err(format!("nom de mod invalide : {}", p.module));
            }
            let dest = stage.join(&p.module).join(p.kind).join(&p.rel);
            if let Some(parent) = dest.parent() {
                fs::create_dir_all(parent).map_err(|e| format!("{} : {e}", p.rel))?;
            }
            let mut out = fs::File::create(&dest).map_err(|e| format!("{} : {e}", p.rel))?;
            src.copy_to(&entries[p.idx], &mut out)
                .map_err(|e| format!("{} : {e}", entries[p.idx].path))?;
        }
        Ok(())
    };
    // the staging folder goes whatever happens after the copy (an unreadable mods.tsv, a mod that cannot be replaced or moved in): it was left
    // behind, a copy of up to 4 GiB in the game's mods/ that nothing cleans
    let mut move_in = || -> Result<Vec<String>, String> {
        write_all(&mut src)?;
        let mut state = state_of(docs, tid)?;
        let mut names: Vec<String> = Vec::new();
        for p in &placed {
            if !names.contains(&p.module) {
                names.push(p.module.clone());
            }
        }
        for name in &names {
            if !single_normal_component(name) {
                return Err(format!("nom de mod invalide : {name}"));
            }
            let dest = root.join(name);
            if dest.exists() {
                remove_dir_all_under(&root, &dest).map_err(|e| format!("{name} : {e}"))?; // the same name again: the new files replace the old ones
            }
            fs::rename(stage.join(name), &dest).map_err(|e| format!("{name} : {e}"))?;
            // Importing is the player's « turn this on »: the mod AND every cheat section it carries go on, so a
            // cheat imported once works at the next boot with no second toggle hunt. Sections of mods that were
            // not re-imported keep exactly the state they had.
            state.mods.insert(name.clone(), true);
            for p in placed.iter().filter(|p| &p.module == name && p.kind == "cheats") {
                for section in cheat_sections(&text_of(&dest.join("cheats").join(&p.rel))) {
                    state.cheat.insert((name.clone(), section), true);
                }
            }
        }
        write_state(docs, tid, &state).map_err(|e| format!("mods.tsv non écrit : {e}"))?;
        Ok(names)
    };
    let moved = move_in();
    let _ = fs::remove_dir_all(&stage);
    let mut names = moved?;
    names.sort();
    Ok(ImportReport {
        mods: names,
        kept: placed.len(),
        notes,
    })
}

/// `ImportPath`: from a .zip file or a folder on disk.
pub fn import_path(docs: &Path, tid: &str, path: &Path) -> Result<ImportReport, String> {
    let shown = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    if path.is_dir() {
        return import(docs, tid, Source::Folder, folder_entries(path), &shown);
    }
    if !shown.to_lowercase().ends_with(".zip") {
        return Err(format!("{shown} n'est ni un .zip ni un dossier."));
    }
    let z = Zip::open(path).map_err(|e| format!("{shown} : {e}"))?;
    let entries = zip_entries(&z);
    let stem = pyfmt::splitext_stem(&shown).to_string();
    import(docs, tid, Source::Zip(z), entries, &stem)
}

#[cfg(test)]
mod atomic_state_tests {
    use super::*;

    #[test]
    fn a_build_id_drops_whole_zero_bytes_only() {
        let nso = "ABCDEF0123456781000000000000000000000000000000000000000000000000";
        // « …780 » is not « …781 »: a single trailing '0' digit is part of the id
        assert!(!bid_hex_matches("ABCDEF0123456780", nso));
        assert!(bid_hex_matches("ABCDEF0123456781", nso));
        // a trailing run of zero bytes some tools add or drop still matches
        let nso2 = "ABCDEF0123456700000000000000000000000000000000000000000000000000";
        assert!(bid_hex_matches("ABCDEF0123456700", nso2));
        assert!(bid_hex_matches("ABCDEF01234567000000", nso2));
        assert!(
            !bid_hex_matches("0000000000000000", nso2),
            "an all-zero id names nothing"
        );
    }

    #[test]
    fn write_state_uses_unique_temp_not_fixed_mods_tsv_tmp() {
        let d = std::env::temp_dir().join(format!("ibuilder-mods-atomic-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        let tid = "0100000000010000";
        let gdir = game_dir(&d, tid);
        // A blocking directory at the legacy fixed `mods.tsv.tmp` path must not stop write_state.
        fs::create_dir_all(gdir.join("mods.tsv.tmp")).unwrap();
        let mut s = ModState::default();
        s.mods.insert("MyMod".into(), true);
        write_state(&d, tid, &s).unwrap();
        let back = read_state(&state_path(&d, tid)).unwrap();
        assert_eq!(back.mods.get("MyMod"), Some(&true));
        assert!(hc_core::util::stray_temps(&gdir, "mods.tsv").is_empty());
        let _ = fs::remove_dir_all(&d);
    }
}

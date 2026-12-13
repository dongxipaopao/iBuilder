//! `main()` of `shader_split.py` and `shader_device.split`: read every file of the game's RomFS (an image or a folder, the update's and the DLC's too) and its `main`, find the shaders,
//! merge them by key, write `pkg/<stage>_<group>.bin` and `tables/{shader_map,shader_facts,shader_pairs,pso_pairs}.tsv`.
//!
//! Threads: the files are scanned in jobs of at most 4 files / 16 MiB by `jobs` worker threads (the Python's process pool, or the phone's thread pool); a job's result is memoised on disk
//! ([`JobMemo`]) and every job goes through the caller's [`JobGate`] (the memory gate). The results are merged **in job order**, whatever order the threads finish in, so the
//! output is the same for 1, 2 or 8 threads and for a split resumed from its memo.

use crate::archive::zs_dicts_from;
use crate::carve::{CarveLimits, CarveStats, carve_source, is_media};
use crate::ctl::*;
use crate::error::{Failure, SplitError};
use crate::game::{Game, Profile};
use crate::image::{Entry, Loc, walk_root};
use crate::memo::{JobMemo, write_atomic};
use crate::oodle::OodleDecoder;
use crate::scan::*;
use crate::scan_types::*;
use crate::source::Source;
use crate::spill::{At, Spill};
use crate::unity::{self, Trees};
use crate::zstd::Zstd;
use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Condvar, Mutex, mpsc};
use std::time::{Duration, Instant};

/// Bump when a change of this crate can change the output of a split (the pipeline's work-folder signature and `stale_split` use [`split_version`]).
/// 2: the rebased engine (Snowdrop bare zlib caches, NVN2 ray tracing, CIVBSF 0x1118, bnd2 v2, Phyre, KIT, `main`'s `uniq_keys`: docs/shaders/SHADERSPLIT-RUST.md section 10)
/// 3: Vector Unit APF packages (`FPUV`, `apf.rs`): their entries are decoded and scanned (Beach Buggy Racing 2: 0 shaders before, 496 after)
/// 4: nxnative 34a7b06 (the pair tables: geo_pairs.tsv, mesh_pairs.tsv, the `# cover:` sections; nested zstd members and the shared expansion budget; main's unaligned control sections)
/// 5: nxnative 2b67b381 (main: Tomodachi Life's 0x28-byte raw_shaders records, Visual Concepts' / BL's / Spelunky 2's readers; the pixel cover reads an NVN2 SPH at its own place;
///    the new readers of docs/SHADER-SPLIT-PORT-v153.md)
/// 6: nxnative 100a5f2 (NX2Apple v1.5.4: separable unpaired BNSH cover, MVGL _vp/_fp pairing, main embedded SLLZ, Team Ninja GLSLC metadata, 14 new/updated formats of docs/SHADER-SPLIT-PORT-v154.md)
/// 7: memory streaming (0.3.32): a huge plain file is scanned in windows around magic hits, never read whole; a root whose Unreal archives gave shaders
///    does not plain-scan its huge .pak/.utoc/.ucas again; main's and the Unreal archives' shaders are merged into the spill as they are decoded, one
///    archive at a time, instead of all being resident until the jobs are planned
pub const SPLIT_REV: u32 = 7;

/// The shader split this build runs, as a short digest (`ShaderBackend::split_version`): the GLOBAL revision. A change to one reader bumps its revision in
/// `record::READERS` instead, and only the games that need that reader are split again. The crate version in the digest is the one it started with (0.1.0): a release of the
/// crate does not re-split every game.
pub fn split_version() -> String {
    let d = JobMemo::key(&["ibuilder-shadersplit", "0.1.0", &SPLIT_REV.to_string()]);
    format!("rs{}", &d[..10])
}

/// What a memoised job is valid for: the global revision and every reader's (an interrupted split resumed by a build whose readers changed runs its jobs again)
fn memo_version() -> String {
    format!("{} {}", split_version(), crate::record::revisions())
}

/// `shader_split.py`'s `SINGLE_STAGE`: sources whose every shader is a program of one stage
const SINGLE_STAGE: [&str; 30] = [
    "#GLSLC@",
    "#VIPER",
    "#CIVBSF@",
    "#UE",
    "#MTSPK@",
    "#MGFX@",
    "#NLG",
    "#PGSO",
    "#RAW@",
    "#TFXO@",
    "#NEEDLE@",
    "#SNOWDROP@",
    "#PHYRE@",
    "#SUMO@",
    "#NVNSH@",
    "#D3@",
    "#SHAD@",
    "#NXSD@",
    "#NXSH@",
    "#SHDR#",     // DrinkBox's SHADERS (df20cc25)
    "#TIGER@",    // 100a5f2: Foundation Engine Tiger libraries
    "#SCIMITAR:", // Scimitar's material templates (forge v25 / v27 / v31)
    "#RDHS4@",    // 2b67b381: REDengine 4's NVN2 caches
    "#RDHS5@",    // 100a5f2: REDengine 3 Switch 2 NVN2 caches
    "#FXP@",      // 2b67b381: Creation Engine's .fxp packs (BSA v105)
    "#PFX@",      // 2b67b381: KT Engine's PFX effects (PPKG v2)
    "#LIQUID@",   // 100a5f2: Liquid Engine (Frostpunk)
    "#HBH1@",     // 100a5f2: Level-5 HBH1 / NXGL
    "#SDC@",      // 100a5f2: Saber Interactive Switch shader caches
    "#BPAK@",     // 100a5f2: Jade Engine BPAK .sbc records
];

/// Lets a job through when the memory allows (the pipeline's `ShaderMemoryGate::run`)
pub trait JobGate: Sync {
    fn run(&self, f: &mut dyn FnMut());
}

pub struct NoGate;
impl JobGate for NoGate {
    fn run(&self, f: &mut dyn FnMut()) {
        f()
    }
}

/// The files of every root, by (root, path below it)
pub struct FileIndex {
    map: HashMap<(usize, String), Loc>,
}

impl FileIndex {
    /// no files at all (what the readers that look for a sibling file see in a unit test)
    pub fn empty() -> FileIndex {
        FileIndex {
            map: HashMap::new(),
        }
    }
    pub fn exists(&self, root: usize, rel: &str) -> bool {
        self.map.contains_key(&(root, rel.to_string()))
    }
    pub fn get(&self, root: usize, rel: &str) -> Option<&Loc> {
        self.map.get(&(root, rel.to_string()))
    }
}

pub struct SplitOptions<'a> {
    /// `(RomFS image or folder, main NSO)`: the base game first, then its updates (the output is the union of the versions)
    pub versions: Vec<(&'a Path, &'a Path)>,
    /// add-on content roots (`aoc/<index>.img` images or folders)
    pub dlc: Vec<&'a Path>,
    pub pkg_dir: &'a Path,
    pub tables_dir: &'a Path,
    /// the game's own profile folder (it holds `game.tsv`) or the folder that holds `<game_id>/`
    pub profile_dir: &'a Path,
    pub game_id: &'a str,
    /// reading threads
    pub jobs: usize,
    /// where finished jobs are kept: an interrupted split resumed gives the same bytes as one that was not
    pub memo_dir: Option<&'a Path>,
    /// `DM_GLSLC_CAPTURE` / `<version dir>/glslc_capture`: GLSLC outputs the game compiles at run time, captured on the Mac (None: the folder beside the RomFS)
    pub glslc_capture: Option<&'a Path>,
    /// `DM_NRO_DIR`: NROs the game decodes at run time, scanned like main
    pub nro_dir: Option<&'a Path>,
    /// `DM_SPLIT_REGISTERED_MAP`: a registered `shader_map.tsv` whose sources are kept when the same shader is found in several places (registered packing; None: the first copy)
    pub registered: Option<&'a Path>,
    /// `sys.argv[9]` (ae5d8f51): a JSON list of GLSLC outputs the Mac host captured during play (`glslc_play`); their shaders take no key a game file, a boot capture or an add-on has
    pub glslc_play: Option<&'a Path>,
    /// where the reader record of this split is written (`record.rs`: which readers the game's files needed, for a targeted re-split); None: not written
    pub record: Option<&'a Path>,
    /// the carving fallback (`carve.rs`): shaders found by their bytes in the files no reader got one from. [`Carve::Auto`] (the default): `IBUILDER_SHADER_CARVE=1` turns it on, `=0` off,
    /// and without the variable [`CARVE_DEFAULT_ON`] decides
    pub carve: Carve,
    /// Optional Oodle / LZ5 decoder (the game's own decoder, in-process or via `dmhost`).
    pub oodle: Option<&'a dyn OodleDecoder>,
}

/// Whether the carving fallback runs
#[derive(Clone, Debug, Default)]
pub enum Carve {
    /// the environment (`IBUILDER_SHADER_CARVE`), else [`CARVE_DEFAULT_ON`]
    #[default]
    Auto,
    Off,
    /// Byte-level carving fallback when no known RomFS reader extracted shaders
    /// (unrecognized format) or when a reader left unreadable files.
    Fallback(CarveLimits),
    On(CarveLimits),
}

/// What the fallback does when nothing says (no option, no `IBUILDER_SHADER_CARVE`)
pub const CARVE_DEFAULT_ON: bool = false;

enum CarveMode {
    Off,
    Fallback(CarveLimits),
    Always(CarveLimits),
}

impl Carve {
    /// Reads `IBUILDER_SHADER_CARVE`, defaulting to [`Carve::Fallback`] when unset or set to
    /// `"fallback"` / `"auto"`. Used by the pipeline / CLI so unrecognized shader formats
    /// automatically fall back to byte-level detection without slowing down known formats.
    pub fn from_env_or_fallback() -> Carve {
        match std::env::var("IBUILDER_SHADER_CARVE")
            .ok()
            .as_deref()
            .map(str::trim)
        {
            Some("1" | "on" | "true" | "yes") => Carve::On(CarveLimits::default()),
            Some("0" | "off" | "false" | "no") => Carve::Off,
            _ => Carve::Fallback(CarveLimits::default()),
        }
    }

    fn mode(&self) -> CarveMode {
        match self {
            Carve::Off => CarveMode::Off,
            Carve::Fallback(l) => CarveMode::Fallback(l.clone()),
            Carve::On(l) => CarveMode::Always(l.clone()),
            Carve::Auto => match std::env::var("IBUILDER_SHADER_CARVE")
                .ok()
                .as_deref()
                .map(str::trim)
            {
                Some("1" | "on" | "true" | "yes") => CarveMode::Always(CarveLimits::default()),
                Some("0" | "off" | "false" | "no") => CarveMode::Off,
                Some("fallback" | "auto") => CarveMode::Fallback(CarveLimits::default()),
                _ if CARVE_DEFAULT_ON => CarveMode::Always(CarveLimits::default()),
                _ => CarveMode::Off,
            },
        }
    }
}

impl<'a> SplitOptions<'a> {
    pub fn single(
        romfs: &'a Path,
        main: &'a Path,
        pkg_dir: &'a Path,
        tables_dir: &'a Path,
        profile_dir: &'a Path,
        game_id: &'a str,
    ) -> SplitOptions<'a> {
        SplitOptions {
            versions: vec![(romfs, main)],
            dlc: vec![],
            pkg_dir,
            tables_dir,
            profile_dir,
            game_id,
            jobs: 8,
            memo_dir: None,
            glslc_capture: None,
            nro_dir: None,
            registered: None,
            glslc_play: None,
            record: None,
            carve: Carve::Auto,
            oodle: None,
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct SplitStats {
    /// rows of the shader map
    pub shaders: usize,
    pub jobs_reused: usize,
    pub jobs_ran: usize,
    /// files no reader could read (left out, as in the Python)
    pub unreadable: usize,
    /// per stage name (`vertex`, ...)
    pub by_stage: Vec<(String, usize)>,
}

fn io(e: std::io::Error) -> SplitError {
    SplitError::Io(e.to_string())
}

fn red(msg: impl Into<String>) -> SplitError {
    SplitError::Red(msg.into())
}

/// Python's `f'{n:,}'`
fn thousands(n: usize) -> String {
    let s = n.to_string();
    let mut o = String::new();
    for (i, c) in s.chars().enumerate() {
        if i > 0 && (s.len() - i).is_multiple_of(3) {
            o.push(',');
        }
        o.push(c);
    }
    o
}

/// the base name of the directory a path is in (`os.path.basename(os.path.dirname(os.path.abspath(p)))`)
fn parent_name(p: &Path) -> String {
    let abs = if p.is_absolute() {
        p.to_path_buf()
    } else {
        std::env::current_dir().unwrap_or_default().join(p)
    };
    abs.parent()
        .and_then(|d| d.file_name())
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_default()
}

fn nro_files(dir: &Path) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = fs::read_dir(dir)
        .map(|rd| {
            rd.filter_map(|e| e.ok())
                .map(|e| e.path())
                .filter(|p| p.extension().is_some_and(|x| x == "nro"))
                .collect()
        })
        .unwrap_or_default();
    v.sort();
    v
}

/// One merged shader: where it first appeared, its stage, where its bytes are in the spill file, and a content hash to skip spill reads on identical duplicates
struct Held {
    label: String,
    st: St,
    at: At,
    content_hash: [u8; 32],
}

fn shader_content_hash(ctl: &[u8], code: &[u8]) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    let mut h = Sha256::new();
    h.update((ctl.len() as u64).to_le_bytes());
    h.update(ctl);
    h.update((code.len() as u64).to_le_bytes());
    h.update(code);
    h.finalize().into()
}

/// The merged shaders of the whole split: `key → first copy`, and where each came from. The bytes are in the spill file (`spill.rs`), the map holds only what the merge and the
/// package order need.
struct Merged<'r> {
    keys: HashMap<String, Held>,
    /// the keys in the order they were first found (a Python dict's order: `per_src` counts the groups in it)
    order: Vec<String>,
    pairs: BTreeSet<Pair>,
    spill: Spill,
    /// scratch for the first copy of a key being compared with a later one
    old: Vec<u8>,
    /// `DM_SPLIT_REGISTERED_MAP`: (key, stage name) → the source the registered shader map names
    registered: &'r Registered,
    /// copies found at their registered source, chosen once every copy is checked (`merge_keys`'s `preferred`)
    preferred: HashMap<String, Held>,
}

/// (key, stage name) → source, the rows of a registered `shader_map.tsv` (`read_registered_sources`)
pub type Registered = HashMap<(String, String), String>;

/// `read_registered_sources(path)`: the rows of a registered shader map with five columns; a missing file is an empty map (the packer checks that registered tables exist)
pub fn read_registered_sources(path: Option<&Path>) -> Result<Registered, SplitError> {
    let mut out = Registered::new();
    let Some(p) = path else { return Ok(out) };
    let text = match fs::read(p) {
        Ok(b) => String::from_utf8(b).map_err(|e| red(format!("{}: {e}", p.display())))?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(out),
        Err(e) => return Err(io(e)),
    };
    for line in text.split_inclusive('\n') {
        let line = line.strip_suffix('\n').unwrap_or(line);
        let f: Vec<&str> = line.splitn(5, '\t').collect();
        if f.len() == 5 {
            out.insert((f[3].to_string(), f[2].to_string()), f[4].to_string());
        }
    }
    Ok(out)
}

impl Merged<'_> {
    /// `merge_keys` for one file's result: a key found more than once keeps its first copy, except that the game's own copy takes the place of an add-on's (`/aoc/<index>/`), and that a copy
    /// at the source the registered map names is preferred (chosen in `finish_preferred`, once every copy has been checked)
    fn add(
        &mut self,
        cx: &Ctx<'_>,
        uniq: Vec<(String, Shader)>,
        pairs: Vec<Pair>,
    ) -> Result<(), SplitError> {
        self.pairs.extend(pairs);
        for (key, v) in uniq {
            let vhash = shader_content_hash(&v.ctl, &v.code);
            if let Some(old) = self.keys.get(&key) {
                let (old_at, old_label) = (old.at, old.label.clone());
                if vhash != old.content_hash {
                    self.spill.read(old_at, &mut self.old).map_err(io)?;
                    let (octl, ocode) = self.old.split_at(old_at.nctl as usize);
                    if !same_shader(cx.rules, (octl, ocode), (&v.ctl, &v.code))
                        .map_err(|e| red(e.to_string()))?
                    {
                        return Err(red(format!(
                            "key {key} is the same but the control section or code area differs ({} / {})",
                            v.label, old_label
                        )));
                    }
                }
                if old_label.starts_with("/aoc/")
                    && !v.label.starts_with("/aoc/")
                    && !v.label.starts_with("/glslc_play/")
                {
                    let at = self.spill.append(&v.ctl, &v.code).map_err(io)?;
                    self.keys.insert(
                        key,
                        Held {
                            label: v.label,
                            st: v.st,
                            at,
                            content_hash: vhash,
                        },
                    );
                } else if !self.registered.is_empty()
                    && v.label != old_label
                    && !self.preferred.contains_key(&key)
                    && self
                        .registered
                        .get(&(key.clone(), v.st.name().to_string()))
                        .is_some_and(|s| *s == v.label)
                {
                    let at = self.spill.append(&v.ctl, &v.code).map_err(io)?;
                    self.preferred.insert(
                        key,
                        Held {
                            label: v.label,
                            st: v.st,
                            at,
                            content_hash: vhash,
                        },
                    );
                }
                continue;
            }
            let at = self.spill.append(&v.ctl, &v.code).map_err(io)?;
            self.order.push(key.clone());
            self.keys.insert(
                key,
                Held {
                    label: v.label,
                    st: v.st,
                    at,
                    content_hash: vhash,
                },
            );
        }
        Ok(())
    }

    /// the end of `merge_keys`: a preferred copy replaces the chosen one only for the same stage and the same side of the game / add-on line; then the rows per source group, counted over the
    /// keys in the order they were found (`collections.Counter(group(shader[0]) for shader in keys.values())`)
    fn finish_preferred(&mut self, prof: &Profile) -> Vec<(String, i64)> {
        for (key, v) in std::mem::take(&mut self.preferred) {
            let old = &self.keys[&key];
            if v.st == old.st
                && !v.label.starts_with("/glslc_play/")
                && v.label.starts_with("/aoc/") == old.label.starts_with("/aoc/")
            {
                self.keys.insert(key, v);
            }
        }
        let mut per_src: Vec<(String, i64)> = Vec::new();
        for k in &self.order {
            let g = prof.group(&self.keys[k].label);
            match per_src.iter_mut().find(|(x, _)| x == g) {
                Some(e) => e.1 += 1,
                None => per_src.push((g.to_string(), 1)),
            }
        }
        per_src
    }
}

/// Merge one decoded batch of shaders (an Unreal archive's, a `ue_shaders/` file's) into the spill at
/// once: keyed here, deduplicated and checked by [`Merged::add`] exactly as the whole `found` list was,
/// so no batch's bytes outlive the batch
fn merge_found(
    cx: &Ctx<'_>,
    merged: &mut Merged<'_>,
    found: Vec<Shader>,
) -> Result<(), SplitError> {
    let mut uniq: Vec<(String, Shader)> = Vec::with_capacity(found.len());
    for s in found {
        let key = cx.skey(&s.ctl, &s.code).map_err(|e| red(e.to_string()))?;
        uniq.push((key, s));
    }
    merged.add(cx, uniq, Vec::new())
}

#[allow(clippy::too_many_arguments)] // one borrowed handle per input of the split context
fn make_cx<'a>(
    prof: &'a Profile,
    zstd: &'a dyn Zstd,
    common: Option<&'a HashMap<u32, String>>,
    borrowed: &'a Trees,
    zdicts: &'a HashMap<u32, Vec<u8>>,
    log: &'a (dyn Fn(&str) + Sync),
    files: &'a FileIndex,
    oodle: Option<&'a dyn OodleDecoder>,
) -> Ctx<'a> {
    Ctx {
        rules: &prof.rules,
        zstd,
        common,
        borrowed,
        zdicts,
        log,
        files,
        oodle,
        bahs_var: RefCell::new(HashMap::new()),
    }
}

/// One job of the first pass: a batch of 16 files
struct Job {
    files: Vec<FileRef>,
}

/// A batch of plain files, or a range of one archive's members
enum Work {
    Batch(Job),
    Special(crate::jobs::Special),
    /// a range of one KIT archive's members (Unravel TWO)
    Kit(crate::kit::KitJob),
    /// a batch of one MVGL archive's .shad entries (Digimon Story)
    Mvgl(crate::mvgl::MvglJob),
    /// a shard of one Falcom .pka archive's blobs (Trails into Reverie)
    Pka(crate::falcom::PkaJob),
    /// an EA container, or a range of a BIG4 archive's members (FIFA 18)
    Ea(crate::easf::EaJob),
    /// a range of one Frostbite cas file's CompiledBytecode resources (EA SPORTS FC 27)
    Frostbite(crate::frostbite::FbJob),
    /// a range of one TT Games DAT's .nnx_shaders members, or its index's error (LEGO Star Wars: The Skywalker Saga)
    Ttdat(crate::ttdat::TtJob),
    /// 2b67b381: a range of one TT Games / Double Eleven .DATNX archive's members, or its index's error (LEGO Harry Potter Collection)
    Datnx(crate::datnx::DatnxJob),
    /// 2b67b381: a 128 MiB range of one Visual Concepts numbered ZIP store
    Vc(crate::vc::VcJob),
    /// 100a5f2: Liquid Engine indexed `.idx`/`.str`/`.dat` archive (Frostpunk)
    Liquid(crate::liquid::LiquidJob),
    /// 100a5f2: Halley asset pack (Wargroove)
    Halley(crate::halley_pack::HalleyJob),
    /// 100a5f2: id Tech 6/7 IDCL v12 resource archive (Wolfenstein II)
    Idcl(crate::idcl::IdclJob),
}

type Results = Vec<FileResult>;

/// Runs `n` jobs on `nthreads` threads and hands each result to `sink` **in job order**
#[allow(clippy::too_many_arguments)]
/// the file a job reads (every kind of job but a batch of loose files reads one)
fn work_file(w: &Work) -> Option<&FileRef> {
    Some(match w {
        Work::Batch(_) => return None,
        Work::Special(s) => s.file(),
        Work::Kit(j) => &j.file,
        Work::Mvgl(j) => &j.file,
        Work::Pka(j) => &j.file,
        Work::Ea(j) => &j.file,
        Work::Frostbite(j) => &j.file,
        Work::Ttdat(j) => &j.file,
        Work::Datnx(j) => &j.file,
        Work::Vc(j) => &j.file,
        Work::Liquid(j) => &j.file,
        Work::Halley(j) => &j.file,
        Work::Idcl(j) => &j.file,
    })
}

fn run_pool<T: Send>(
    nthreads: usize,
    n: usize,
    work: &(dyn Fn(usize) -> Result<T, String> + Sync),
    sink: &mut dyn FnMut(usize, T) -> Result<(), SplitError>,
    log: &(dyn Fn(&str) + Sync),
    progress: bool,
) -> Result<(), SplitError> {
    let next = AtomicUsize::new(0);
    let stop = AtomicBool::new(false);
    // a worker does not start job `i` while the merge is more than `window` jobs behind it: the results that wait for their turn (the merge takes them in job order, and a
    // resumed split decodes them much faster than it merges them) are at most `window`, not all of them
    let window = nthreads.max(1);
    let ahead = (Mutex::new(0usize), Condvar::new());
    let (tx, rx) = mpsc::channel::<(usize, Result<T, String>)>();
    let total = n;
    let mut outcome: Result<(), SplitError> = Ok(());
    std::thread::scope(|sc| {
        for _ in 0..nthreads.max(1).min(n.max(1)) {
            let tx = tx.clone();
            let (next, stop, ahead) = (&next, &stop, &ahead);
            sc.spawn(move || {
                ibuilder_pipeline::sys::qos::lower_worker_qos();
                loop {
                    if stop.load(Ordering::Relaxed) {
                        break;
                    }
                    let i = next.fetch_add(1, Ordering::Relaxed);
                    if i >= n {
                        break;
                    }
                    if i >= window {
                        let mut merged_to = ahead.0.lock().unwrap();
                        while i >= *merged_to + window && !stop.load(Ordering::Relaxed) {
                            merged_to = ahead
                                .1
                                .wait_timeout(merged_to, Duration::from_millis(100))
                                .unwrap()
                                .0;
                        }
                        if stop.load(Ordering::Relaxed) {
                            break;
                        }
                    }
                    let r = work(i);
                    if r.is_err() {
                        stop.store(true, Ordering::Relaxed);
                    }
                    if tx.send((i, r)).is_err() {
                        break;
                    }
                }
            });
        }
        drop(tx);
        let mut pending: BTreeMap<usize, T> = BTreeMap::new();
        let (mut want, mut done) = (0usize, 0usize);
        let mut shown: Option<Instant> = None;
        loop {
            match rx.recv_timeout(Duration::from_millis(500)) {
                Ok((i, r)) => {
                    match r {
                        Ok(v) => {
                            pending.insert(i, v);
                        }
                        Err(m) => {
                            if outcome.is_ok() {
                                outcome = Err(SplitError::Unsupported(m));
                            }
                            stop.store(true, Ordering::Relaxed);
                            continue;
                        }
                    }
                    done += 1;
                    while let Some(v) = pending.remove(&want) {
                        if outcome.is_ok()
                            && let Err(e) = sink(want, v)
                        {
                            outcome = Err(e);
                            stop.store(true, Ordering::Relaxed);
                        }
                        want += 1;
                        *ahead.0.lock().unwrap() = want;
                        ahead.1.notify_all();
                    }
                    if progress
                        && shown.is_none_or(|t| t.elapsed() >= Duration::from_millis(500))
                        && done < total
                    {
                        log(&format!("progress: {done}/{total}"));
                        shown = Some(Instant::now());
                    }
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    if progress
                        && shown.is_none_or(|t| t.elapsed() >= Duration::from_millis(500))
                        && done < total
                    {
                        log(&format!("progress: {done}/{total}"));
                        shown = Some(Instant::now());
                    }
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            }
        }
        if progress && outcome.is_ok() {
            log(&format!("progress: {done}/{total}"));
        }
    });
    outcome
}

/// The whole split. `zstd` decodes the game's zstd files; `gate` lets each job through; `log` gets the Python's stdout lines (`progress: n/total`, `[RED] ...`, the summary).
pub fn split(
    opts: &SplitOptions<'_>,
    zstd: &dyn Zstd,
    gate: &dyn JobGate,
    log: &(dyn Fn(&str) + Sync),
) -> Result<SplitStats, SplitError> {
    let game = Game::load(opts.profile_dir, opts.game_id).map_err(SplitError::Input)?;
    let prof = Profile::from_game(game).map_err(SplitError::Input)?;
    let registered = read_registered_sources(opts.registered)?;
    if opts.versions.is_empty() {
        return Err(SplitError::Input("no RomFS and main were given".into()));
    }
    let memo = match opts.memo_dir {
        Some(d) => Some(JobMemo::open(d).map_err(io)?),
        None => None,
    };
    let empty_trees = Trees::new();
    let empty_dicts: HashMap<u32, Vec<u8>> = HashMap::new();
    let index_placeholder = FileIndex {
        map: HashMap::new(),
    };

    // The merge (and its spill file) exists from the start: main's shaders and each Unreal archive's go
    // into it as they are decoded, instead of every version's `found` staying resident until the jobs
    // are planned (MotoGP23: main + all archives + the planners' indexes at once was a kill peak)
    let mut merged = Merged {
        keys: HashMap::new(),
        order: Vec::new(),
        pairs: BTreeSet::new(),
        spill: Spill::create(opts.pkg_dir).map_err(io)?,
        old: Vec::new(),
        registered: &registered,
        preferred: HashMap::new(),
    };

    // ---- main(): the roots, the mains ----------------------------------------------------------------------------------------
    let mut files: Vec<FileRef> = Vec::new();
    let mut root_names: Vec<String> = Vec::new();
    let mut common: Option<HashMap<u32, String>> = None;
    let mut root_paths: Vec<PathBuf> = Vec::new();
    let mut romfs_found_any = false;
    let mut uepak_roots_with_shaders: HashSet<usize> = HashSet::new();
    for (i, (romfs, mainnso)) in opts.versions.iter().enumerate() {
        let tag = if i > 0 {
            parent_name(romfs)
        } else {
            String::new()
        };
        let entries: Vec<Entry> = walk_root(romfs).map_err(SplitError::Input)?;
        // 2b67b381 (BL, Tactics Ogre: Reborn): `os.path.isfile(os.path.join(romfs, 'Data/Shaders/Shader.dat'))`, read whole for bl_shader_archive
        let bl_path = "Data/Shaders/Shader.dat";
        let bl_data: Option<Vec<u8>> = match entries.iter().find(|e| e.rel == bl_path) {
            Some(e) => Some(e.loc.open().and_then(|s| s.read_all()).map_err(io)?),
            None => None,
        };
        let bl_label = format!(
            "/{}{bl_path}",
            if tag.is_empty() {
                String::new()
            } else {
                format!("{tag}/")
            }
        );
        let root = root_paths.len();
        root_paths.push(romfs.to_path_buf());
        root_names.push(tag.clone());
        for e in entries {
            files.push(FileRef {
                root,
                rel: if tag.is_empty() {
                    e.rel
                } else {
                    format!("{tag}/{}", e.rel)
                },
                loc: e.loc,
            });
        }
        let module = ibuilder_nso::read(mainnso).map_err(|e| red(e.to_string()))?;
        let img = module.image;
        if i == 0 {
            common = unity::common_strings(&img);
        }
        let lbl = format!(
            "main{}",
            if tag.is_empty() {
                String::new()
            } else {
                format!("@{tag}")
            }
        );
        let cx = make_cx(
            &prof,
            zstd,
            common.as_ref(),
            &empty_trees,
            &empty_dicts,
            log,
            &index_placeholder,
            opts.oodle,
        );
        let bl = bl_data.as_deref().map(|d| (d, bl_label.as_str()));
        let mut found = scan_main_image(&cx, &img, &lbl, bl).map_err(|e| match e {
            Failure::Unsupported(m) => SplitError::Unsupported(m),
            e => red(e.to_string()),
        })?;
        // NROs the game decodes at run time: scanned like main, as no RomFS file holds them
        if i == 0
            && let Some(dir) = opts.nro_dir
        {
            for n in nro_files(dir) {
                let b = fs::read(&n).map_err(io)?;
                let name = n
                    .file_name()
                    .map(|s| s.to_string_lossy().into_owned())
                    .unwrap_or_default();
                scan_blob(&cx, &b, &format!("main/{name}"), &mut found, 0, None).map_err(|e| {
                    match e {
                        Failure::Unsupported(m) => SplitError::Unsupported(m),
                        e => red(e.to_string()),
                    }
                })?;
            }
        }
        // GLSLC outputs the game compiles at run time, captured on the Mac (hle_glslc.c)
        let cap = match opts.glslc_capture {
            Some(c) => c.to_path_buf(),
            None => romfs
                .parent()
                .map(|p| p.join("glslc_capture"))
                .unwrap_or_else(|| PathBuf::from("glslc_capture")),
        };
        if cap.is_dir() {
            let mut names: Vec<String> = fs::read_dir(&cap)
                .map_err(io)?
                .filter_map(|e| e.ok())
                .map(|e| e.file_name().to_string_lossy().into_owned())
                .filter(|n| n.ends_with(".glslc") && !n.starts_with("._"))
                .collect();
            names.sort();
            for nm in names {
                let b = fs::read(cap.join(&nm)).map_err(io)?;
                found.extend(
                    crate::glslc::glslc_shaders(&b, &format!("/glslc_capture/{nm}"), true, &[])
                        .map_err(|e| red(e.to_string()))?,
                );
            }
        }
        // main's own shaders are merged into the spill now, before the Unreal archives are decoded one
        // at a time below: `found` used to accumulate main and every archive, then stay resident through
        // the planners (the MotoGP23 peak). The archives' shaders merge through the same `Merged::add`,
        // so first-copy, same-shader and registered-source behaviour is unchanged; they carry no pairs.
        // `uniq_keys(found)` (the rebased engine; the older one built `{skey(c, k): (w, s, c, k) for ...}` and let the LAST copy of a key win, at the position of the first): the first copy of a key
        // in main's list stays, and a later copy that is not the same shader is `red()`
        let mut order: Vec<String> = Vec::new();
        let mut at: HashMap<String, usize> = HashMap::new();
        let mut keys: Vec<String> = Vec::with_capacity(found.len());
        for s in &found {
            keys.push(cx.skey(&s.ctl, &s.code).map_err(|e| red(e.to_string()))?);
        }
        // var_pairs(found), the same as for a file
        let pairs = {
            let bv = cx.bahs_var.borrow();
            crate::scan::var_pairs_by(
                found.iter().zip(&keys).map(|(s, k)| (s, k.as_str())),
                |label| bv.get(label).cloned(),
            )
        };
        let mut uniq: Vec<(String, Shader)> = Vec::new();
        // `uniq_keys(found, registered)`: a later copy at the source the registered map names takes the first one's place (same stage), once every copy is checked
        let mut preferred: BTreeMap<usize, Shader> = BTreeMap::new();
        for (s, key) in found.into_iter().zip(keys) {
            match at.get(&key) {
                Some(&p) => {
                    if !cx
                        .same_shader(&uniq[p].1, &s)
                        .map_err(|e| red(e.to_string()))?
                    {
                        return Err(SplitError::Red(format!(
                            "key {key} is the same but the control section or code area differs ({})",
                            s.label
                        )));
                    }
                    if !registered.is_empty()
                        && s.st == uniq[p].1.st
                        && s.label != uniq[p].1.label
                        && !preferred.contains_key(&p)
                        && registered
                            .get(&(key.clone(), s.st.name().to_string()))
                            .is_some_and(|r| *r == s.label)
                    {
                        preferred.insert(p, s);
                    }
                }
                None => {
                    at.insert(key.clone(), uniq.len());
                    order.push(key.clone());
                    uniq.push((key, s));
                }
            }
        }
        for (p, s) in preferred {
            uniq[p].1 = s;
        }
        merged.add(&cx, uniq, pairs)?;
        // main's image (and the BL archive read with it) is done: give its memory back before the
        // Unreal archives are decoded, not after them
        drop(img);
        drop(bl_data);
        // Unreal Engine shader code archives: decoded on the Mac into <version dir>/ue_shaders (uepak.py job / finish), else read from the version's paks here (uepak.rs `archives_each`)
        {
            let ued = romfs
                .parent()
                .map(|p| p.join("ue_shaders"))
                .unwrap_or_else(|| PathBuf::from("ue_shaders"));
            let mut names: Vec<String> = if ued.is_dir() {
                fs::read_dir(&ued)
                    .map_err(io)?
                    .filter_map(|e| e.ok())
                    .map(|e| e.file_name().to_string_lossy().into_owned())
                    .filter(|n| n.ends_with(".ushaderbytecode") && !n.starts_with("._"))
                    .collect()
            } else {
                Vec::new()
            };
            names.sort();
            let rerr = |e: Failure| match e {
                Failure::Unsupported(m) => SplitError::Unsupported(m),
                e => red(e.to_string()),
            };
            let mut ue_found = 0usize;
            if !names.is_empty() {
                for nm in names {
                    let b = fs::read(ued.join(&nm)).map_err(io)?;
                    let shaders = crate::uepak::ue_shaders_file(&b, &format!("/ue_shaders/{nm}"))
                        .map_err(rerr)?;
                    ue_found += shaders.len();
                    merge_found(&cx, &mut merged, shaders)?;
                }
            } else {
                let mine: Vec<&FileRef> = files.iter().filter(|f| f.root == root).collect();
                let tag_of = |f: &FileRef| -> String {
                    let below = if tag.is_empty() {
                        f.rel.as_str()
                    } else {
                        f.rel.strip_prefix(&format!("{tag}/")).unwrap_or(&f.rel)
                    };
                    let r = romfs.display().to_string();
                    if r.ends_with('/') {
                        format!("{r}{below}")
                    } else {
                        format!("{r}/{below}")
                    }
                };
                let top = |f: &FileRef| -> Option<String> {
                    let below = if tag.is_empty() {
                        f.rel.as_str()
                    } else {
                        f.rel.strip_prefix(&format!("{tag}/"))?
                    };
                    (!below.contains('/')).then(|| below.to_string())
                };
                crate::uepak::archives_each(
                    &mine,
                    &tag_of,
                    zstd,
                    mainnso,
                    &top,
                    opts.oodle,
                    &mut |nm, sh| {
                        let shaders =
                            crate::uepak::ue_shaders(&sh, &format!("/ue_shaders/{nm}"))
                                .map_err(rerr)?;
                        ue_found += shaders.len();
                        merge_found(&cx, &mut merged, shaders)
                    },
                )?;
            }
            if ue_found > 0 {
                romfs_found_any = true;
                uepak_roots_with_shaders.insert(root);
            }
        }
    }
    for romfs in &opts.dlc {
        let name = romfs
            .components()
            .next_back()
            .map(|c| c.as_os_str().to_string_lossy().into_owned())
            .unwrap_or_default();
        let tag = format!(
            "aoc/{}",
            if crate::image::is_image(romfs) {
                name.strip_suffix(".img").unwrap_or(&name).to_string()
            } else {
                name
            }
        );
        let root = root_paths.len();
        root_paths.push(romfs.to_path_buf());
        root_names.push(tag.clone());
        for e in walk_root(romfs).map_err(SplitError::Input)? {
            files.push(FileRef {
                root,
                rel: format!("{tag}/{}", e.rel),
                loc: e.loc,
            });
        }
    }
    let findex = FileIndex {
        map: files
            .iter()
            .map(|f| ((f.root, f.rel.clone()), f.loc.clone()))
            .collect(),
    };
    // sibling lookups use the path below the root: for a version or DLC root the rels carry the tag, so the index is by those rels as well

    // Tears of the Kingdom's zstd dictionaries: Pack/ZsDic.pack.zs of every root
    let mut zdicts: HashMap<u32, Vec<u8>> = HashMap::new();
    for (ri, _) in root_paths.iter().enumerate() {
        let tag = &root_names[ri];
        let want = if tag.is_empty() {
            "Pack/ZsDic.pack.zs".to_string()
        } else {
            format!("{tag}/Pack/ZsDic.pack.zs")
        };
        if let Some(loc) = findex.get(ri, &want) {
            let b = loc.open().and_then(|s| s.read_all()).map_err(io)?;
            let m = zs_dicts_from(zstd, &b).map_err(|e| red(e.to_string()))?;
            zdicts.extend(m);
        }
    }
    // (the containers the Python's `*_jobs` plan are all read now: what a reader cannot decode ends the split there, `error::Failure::Unsupported`)

    // ---- first pass: every file; Unity bundles carry type trees, and the Shader trees are collected on the way -------------------
    // the archives the Python plans as jobs of their own come first (`big + files`), their files are not scanned as loose files
    // KIT archives (the rebased engine's `kit_jobs`, after the other planners): the path the Python's messages name a file by is the RomFS argument and the path below it
    let path_of = |f: &FileRef| -> String {
        let tag = &root_names[f.root];
        let below = if tag.is_empty() {
            f.rel.as_str()
        } else {
            f.rel.strip_prefix(&format!("{tag}/")).unwrap_or(&f.rel)
        };
        let root = root_paths[f.root].display().to_string();
        if root.ends_with('/') {
            format!("{root}{below}")
        } else {
            format!("{root}/{below}")
        }
    };
    let mains: Vec<PathBuf> = opts.versions.iter().map(|(_, m)| m.to_path_buf()).collect();
    let env = crate::jobs::PlanEnv {
        mains: &mains,
        nro_dir: opts.nro_dir,
        zstd,
    };
    // 100a5f2: Liquid Engine (.idx/.str/.dat), Visual Concepts stores, and IDCL v12 are filtered before the other planners.
    let (liquid_jobs, liquid_taken) = crate::liquid::plan(&files);
    let (vc_jobs, vc_taken) = crate::vc::plan(&files);
    let mut idcl_files: Vec<FileRef> = Vec::new();
    let mut idcl_taken: HashSet<(usize, String)> = HashSet::new();
    for f in &files {
        if let Ok(src) = f.loc.open()
            && src.read(0, 8).ok().as_deref() == Some(crate::idcl::MAGIC.as_slice())
        {
            idcl_taken.insert((f.root, f.rel.clone()));
            idcl_files.push(f.clone());
        }
    }
    let idcl_jobs = crate::idcl::jobs(&idcl_files);
    // Halley packs (`version_archive_jobs`): each version uses its own main, DLC uses the newest main.
    let mut halley_jobs: Vec<crate::halley_pack::HalleyJob> = Vec::new();
    let mut halley_taken: HashSet<(usize, String)> = HashSet::new();
    for f in &files {
        let k = (f.root, f.rel.clone());
        if vc_taken.contains(&k) || liquid_taken.contains(&k) || idcl_taken.contains(&k) {
            continue;
        }
        if let Ok(src) = f.loc.open()
            && src.read(0, 8).ok().as_deref() == Some(crate::halley_pack::MAGIC.as_slice())
        {
            let m = mains
                .get(f.root)
                .unwrap_or_else(|| mains.last().unwrap())
                .clone();
            halley_taken.insert(k);
            halley_jobs.push(crate::halley_pack::HalleyJob {
                file: f.clone(),
                main: m,
            });
        }
    }
    let pfiles: Vec<FileRef> = files
        .iter()
        .filter(|f| {
            let k = (f.root, f.rel.clone());
            !vc_taken.contains(&k)
                && !liquid_taken.contains(&k)
                && !idcl_taken.contains(&k)
                && !halley_taken.contains(&k)
        })
        .cloned()
        .collect();
    let files_all = files;
    let files = pfiles;
    let plan = crate::jobs::plan_env(&files, log, &path_of, &env)?;
    let (kit_jobs, kit_taken) = crate::kit::plan(&files, &path_of)?;
    // Media.Vision's MVGL archives (`mvgl_jobs`, after the CPK jobs and before the Diablo III jobs: `Plan::mvgl_at`) and Falcom's .pka archives (`falcom_pka_jobs`, the Python's last planner)
    let (mvgl_jobs, mvgl_taken) = crate::mvgl::plan(&files, &path_of);
    let (pka_jobs, pka_taken) = crate::falcom::plan(&files);
    // Frostbite's bundles (`fb_jobs`, after the ARH jobs: `Plan::fb_at`) and TT Games' DATs (`tt_jobs`, after the KIT jobs, before Falcom's)
    let (fb_jobs, fb_taken) = crate::frostbite::plan(&files, &path_of)?;
    let (tt_jobs, tt_taken) = crate::ttdat::plan(&files, &path_of)?;
    // 2b67b381: TT Games / Double Eleven .DATNX archives (`dn_jobs`, after the DAT jobs, before Falcom's)
    let (dn_jobs, dn_taken) = crate::datnx::plan(&files, &path_of)?;
    // EA's BIG4 / EASF / chunk / NXSHADER files (`ea_jobs`, after the LINKDATA jobs and before the others); their keys come from their own version's main
    let (ea_jobs, ea_taken) = crate::easf::plan(&files, opts.versions.len())?;
    let ea = crate::easf::EaShared::new(crate::easf::Keyring::new(
        opts.versions.iter().map(|(_, m)| m.to_path_buf()).collect(),
    ));
    let plain: Vec<FileRef> = files
        .iter()
        .filter(|f| {
            let k = (f.root, f.rel.clone());
            // A huge Unreal container of a root whose archives already gave shaders is not plain-scanned
            // again: the archives route extracted its shaders (and the inline route took its pak), so the
            // raw scan only re-searched gigabytes for records already merged -- and, on a magic hit
            // anywhere in it, read the whole container into memory (MotoGP23's kill). Small containers
            // keep the old scan, and a root the archives gave nothing for keeps it at any size (streamed
            // in windows by scan_plain_big, never whole).
            let ue_container_done = uepak_roots_with_shaders.contains(&f.root)
                && f.loc.len() > (256 << 20)
                && {
                    let lower = f.rel.to_ascii_lowercase();
                    lower.ends_with(".pak") || lower.ends_with(".utoc") || lower.ends_with(".ucas")
                };
            !ue_container_done
                && !plan.taken.contains(&k)
                && !kit_taken.contains(&k)
                && !mvgl_taken.contains(&k)
                && !pka_taken.contains(&k)
                && !ea_taken.contains(&k)
                && !fb_taken.contains(&k)
                && !tt_taken.contains(&k)
                && !dn_taken.contains(&k)
        })
        .cloned()
        .collect();
    let mut batches: Vec<Work> = plan.jobs.iter().cloned().map(Work::Special).collect();
    // the planners split.rs runs go to their place in the Python's order, the latest position first so that the earlier ones stay valid (0 <= ea_at <= mvgl_at <= fb_at)
    let (mvgl_at, fb_at) = (plan.mvgl_at, plan.fb_at);
    batches.splice(fb_at..fb_at, fb_jobs.into_iter().map(Work::Frostbite));
    batches.splice(mvgl_at..mvgl_at, mvgl_jobs.into_iter().map(Work::Mvgl));
    let ea_at = plan
        .jobs
        .iter()
        .position(|j| !matches!(j, crate::jobs::Special::Linkdata(..)))
        .unwrap_or(plan.jobs.len());
    batches.splice(ea_at..ea_at, ea_jobs.into_iter().map(Work::Ea));
    // `big = liquid + linkdata + halley + vc_work + ea_work + ...`
    batches.splice(ea_at..ea_at, vc_jobs.into_iter().map(Work::Vc));
    batches.splice(ea_at..ea_at, halley_jobs.into_iter().map(Work::Halley));
    batches.splice(0..0, liquid_jobs.into_iter().map(Work::Liquid));
    batches.extend(kit_jobs.into_iter().map(Work::Kit));
    batches.extend(tt_jobs.into_iter().map(Work::Ttdat));
    batches.extend(dn_jobs.into_iter().map(Work::Datnx));
    batches.extend(pka_jobs.into_iter().map(Work::Pka));
    batches.extend(idcl_jobs.into_iter().map(Work::Idcl));
    // Batches are capped by bytes as well as count: 16 large archives in one job held all their
    // shaders in memory until the merge (MotoGP23, 11 GB, was killed by iOS in this phase).
    // A file over the cap goes alone; order is unchanged, so the merged output is identical.
    const BATCH_MAX_FILES: usize = 4;
    const BATCH_MAX_BYTES: u64 = 16 << 20;
    let mut batch: Vec<FileRef> = Vec::new();
    let mut batch_bytes: u64 = 0;
    for f in plain {
        let n = f.loc.len();
        if !batch.is_empty()
            && (batch.len() >= BATCH_MAX_FILES || batch_bytes.saturating_add(n) > BATCH_MAX_BYTES)
        {
            batches.push(Work::Batch(Job {
                files: std::mem::take(&mut batch),
            }));
            batch_bytes = 0;
        }
        batch_bytes = batch_bytes.saturating_add(n);
        batch.push(f);
    }
    if !batch.is_empty() {
        batches.push(Work::Batch(Job { files: batch }));
    }
    let nj = opts.jobs.max(1);
    let mcx = make_cx(
        &prof,
        zstd,
        common.as_ref(),
        &empty_trees,
        &empty_dicts,
        log,
        &findex,
        opts.oodle,
    );
    let mut trees = Trees::new();
    // the scans to make again with the borrowed trees: a file (its index into `files`), or a CPK job's entries that needed a tree (ca4ffed4)
    enum Again {
        File(usize),
        Cpk(crate::cpk::CpkJob),
    }
    let mut defer: Vec<Again> = Vec::new();
    let mut unreadable: Vec<(String, usize)> = Vec::new();
    let mut unreadable_files: HashSet<(usize, String)> = HashSet::new();
    // the files a reader got a shader from (the carving fallback leaves them alone)
    let mut handled: HashSet<(usize, String)> = HashSet::new();
    if !uepak_roots_with_shaders.is_empty() {
        for f in &files_all {
            if uepak_roots_with_shaders.contains(&f.root) {
                let lower = f.rel.to_ascii_lowercase();
                if lower.ends_with(".pak") || lower.ends_with(".utoc") || lower.ends_with(".ucas") {
                    handled.insert((f.root, f.rel.clone()));
                }
            }
        }
    }
    let file_pos: HashMap<(usize, &str), usize> = files
        .iter()
        .enumerate()
        .map(|(i, f)| ((f.root, f.rel.as_str()), i))
        .collect();
    let scan_batch =
        |job: &Work, borrowed: &Trees, zd: &HashMap<u32, Vec<u8>>| -> Result<Results, String> {
            let cx = make_cx(
                &prof,
                zstd,
                common.as_ref(),
                borrowed,
                zd,
                log,
                &findex,
                opts.oodle,
            );
            match job {
                Work::Batch(b) => {
                    let mut out = Vec::with_capacity(b.files.len());
                    for f in &b.files {
                        out.push(scan_file(&cx, f)?);
                    }
                    Ok(out)
                }
                Work::Special(s) => Ok(vec![crate::jobs::scan_special(&cx, s)?]),
                Work::Kit(k) => Ok(vec![crate::kit::scan(&cx, k, &files)?]),
                Work::Mvgl(m) => Ok(vec![crate::mvgl::scan(&cx, m)?]),
                Work::Pka(p) => Ok(vec![crate::falcom::scan(&cx, p)?]),
                Work::Ea(e) => Ok(vec![crate::easf::scan(&cx, e, &ea)?]),
                Work::Frostbite(j) => Ok(vec![crate::frostbite::scan(&cx, j)?]),
                Work::Ttdat(j) => Ok(vec![crate::ttdat::scan(&cx, j)?]),
                Work::Datnx(j) => Ok(vec![crate::datnx::scan(&cx, j)?]),
                Work::Vc(j) => Ok(vec![crate::vc::scan(&cx, j)?]),
                Work::Liquid(j) => Ok(vec![crate::liquid::scan(&cx, j)?]),
                Work::Halley(j) => Ok(vec![crate::halley_pack::run(&cx, j)?]),
                Work::Idcl(j) => Ok(vec![crate::idcl::run(&cx, j)?]),
            }
        };
    let job_key = |kind: &str, fs_: &[FileRef]| -> String {
        let mut parts: Vec<String> = vec![kind.to_string(), memo_version()];
        for f in fs_ {
            parts.push(format!("{}:{}:{}", f.root, f.rel, f.loc.len()));
        }
        let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
        JobMemo::key(&refs)
    };
    {
        let work = |i: usize| -> Result<Results, String> {
            let job = &batches[i];
            let key = match job {
                Work::Batch(b) => job_key("scan_batch", &b.files),
                Work::Special(sp) => {
                    let mut parts: Vec<String> = vec!["special".to_string(), memo_version()];
                    parts.extend(sp.identity());
                    let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
                    JobMemo::key(&refs)
                }
                Work::Kit(k) => {
                    let mut parts: Vec<String> = vec!["special".to_string(), memo_version()];
                    parts.extend(k.identity());
                    let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
                    JobMemo::key(&refs)
                }
                Work::Mvgl(m) => {
                    let mut parts: Vec<String> = vec!["special".to_string(), memo_version()];
                    parts.extend(m.identity());
                    let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
                    JobMemo::key(&refs)
                }
                Work::Pka(p) => {
                    let mut parts: Vec<String> = vec!["special".to_string(), memo_version()];
                    parts.extend(p.identity());
                    let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
                    JobMemo::key(&refs)
                }
                Work::Ea(e) => {
                    let mut parts: Vec<String> = vec!["special".to_string(), memo_version()];
                    parts.extend(e.identity());
                    let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
                    JobMemo::key(&refs)
                }
                Work::Frostbite(j) => {
                    let mut parts: Vec<String> = vec!["special".to_string(), memo_version()];
                    parts.extend(j.identity());
                    let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
                    JobMemo::key(&refs)
                }
                Work::Ttdat(j) => {
                    let mut parts: Vec<String> = vec!["special".to_string(), memo_version()];
                    parts.extend(j.identity());
                    let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
                    JobMemo::key(&refs)
                }
                Work::Datnx(j) => {
                    let mut parts: Vec<String> = vec!["special".to_string(), memo_version()];
                    parts.extend(j.identity());
                    let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
                    JobMemo::key(&refs)
                }
                Work::Vc(j) => {
                    let mut parts: Vec<String> = vec!["special".to_string(), memo_version()];
                    parts.extend(j.identity());
                    let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
                    JobMemo::key(&refs)
                }
                Work::Liquid(j) => {
                    let mut parts: Vec<String> = vec!["special".to_string(), memo_version()];
                    parts.extend(j.identity());
                    let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
                    JobMemo::key(&refs)
                }
                Work::Halley(j) => {
                    let mut parts: Vec<String> = vec!["special".to_string(), memo_version()];
                    parts.extend(j.identity());
                    let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
                    JobMemo::key(&refs)
                }
                Work::Idcl(j) => {
                    let mut parts: Vec<String> = vec!["special".to_string(), memo_version()];
                    parts.extend(j.identity());
                    let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
                    JobMemo::key(&refs)
                }
            };
            if let Some(m) = &memo
                && let Some(hit) = m.get(&key)
            {
                return Ok(hit);
            }
            let mut res: Option<Result<Results, String>> = None;
            gate.run(&mut || res = Some(scan_batch(job, &empty_trees, &zdicts)));
            let res = res.unwrap();
            if let (Some(m), Ok(r)) = (&memo, &res) {
                m.put(&key, r);
            }
            res
        };
        let mut sink = |i: usize, results: Results| -> Result<(), SplitError> {
            for r in results {
                if !r.uniq.is_empty() {
                    romfs_found_any = true;
                    match (&batches[i], work_file(&batches[i])) {
                        (_, Some(f)) => {
                            handled.insert((f.root, f.rel.clone()));
                        }
                        (Work::Batch(b), None) => {
                            if let Some(f) = b.files.iter().find(|f| f.rel == r.rel) {
                                handled.insert((f.root, f.rel.clone()));
                            }
                        }
                        _ => {}
                    }
                }
                match r.extra {
                    Extra::Defer(t, entries) => {
                        // `DeferredUnity` (34a7b06): its trees are kept, its shaders (a CPK's other entries) merged here, and its scan made again in the second pass
                        for (k, v) in t {
                            trees.insert(k, v);
                        }
                        match (&batches[i], entries) {
                            (Work::Special(crate::jobs::Special::Cpk(j)), Some(es)) => {
                                defer.push(Again::Cpk(crate::cpk::CpkJob {
                                    file: j.file.clone(),
                                    path: j.path.clone(),
                                    entries: es
                                        .iter()
                                        .filter_map(|&e| j.entries.get(e).cloned())
                                        .collect(),
                                }));
                            }
                            (Work::Batch(b), _) => {
                                let p = file_pos.get(&(
                                    b.files
                                        .iter()
                                        .find(|f| f.rel == r.rel)
                                        .map(|f| f.root)
                                        .unwrap_or(0),
                                    r.rel.as_str(),
                                ));
                                if let Some(&p) = p {
                                    defer.push(Again::File(p));
                                }
                            }
                            _ => {}
                        }
                        merged.add(&mcx, r.uniq, r.pairs)?;
                    }
                    Extra::Trees(t) => {
                        for (k, v) in t {
                            trees.insert(k, v);
                        }
                        merged.add(&mcx, r.uniq, r.pairs)?;
                    }
                    Extra::Unreadable { why, count } => {
                        unreadable.push((why, count));
                        match (&batches[i], work_file(&batches[i])) {
                            (_, Some(f)) => {
                                unreadable_files.insert((f.root, f.rel.clone()));
                            }
                            (Work::Batch(b), None) => {
                                if let Some(f) = b.files.iter().find(|f| f.rel == r.rel) {
                                    unreadable_files.insert((f.root, f.rel.clone()));
                                }
                            }
                            _ => {}
                        }
                        // an Unreal pak job keeps the shaders of the packages that read (`lost or trees`): the others' results carry none
                        merged.add(&mcx, r.uniq, r.pairs)?;
                    }
                }
            }
            Ok(())
        };
        run_pool(nj, batches.len(), &work, &mut sink, log, true)?;
    }
    for n in ea.notes() {
        log(&n);
    }
    // ---- second pass: Unity serialized files without type trees are scanned again with the borrowed trees -------------------------
    if !defer.is_empty() {
        // a hash no bundle supplied takes the layout unityfs.py has for it (KNOWN_TREES); only here, so files a bundle lends a tree to keep their place in the tables
        for (k, node) in unity::known_trees() {
            trees.entry(k).or_insert(Some(node));
        }
        let borrowed = &trees;
        let again = &defer;
        let work = |i: usize| -> Result<Results, String> {
            let key = match &again[i] {
                Again::File(p) => job_key("scan_file", std::slice::from_ref(&files[*p])),
                Again::Cpk(j) => {
                    let mut parts: Vec<String> = vec!["again".to_string(), memo_version()];
                    parts.extend(j.identity());
                    let refs: Vec<&str> = parts.iter().map(|s| s.as_str()).collect();
                    JobMemo::key(&refs)
                }
            };
            if let Some(m) = &memo
                && let Some(hit) = m.get(&key)
            {
                return Ok(hit);
            }
            let mut res: Option<Result<Results, String>> = None;
            gate.run(&mut || {
                let cx = make_cx(
                    &prof,
                    zstd,
                    common.as_ref(),
                    borrowed,
                    &zdicts,
                    log,
                    &findex,
                    opts.oodle,
                );
                res = Some(match &again[i] {
                    Again::File(p) => scan_file(&cx, &files[*p]).map(|r| vec![r]),
                    Again::Cpk(j) => {
                        crate::jobs::scan_special(&cx, &crate::jobs::Special::Cpk(j.clone()))
                            .map(|r| vec![r])
                    }
                });
            });
            let res = res.unwrap();
            if let (Some(m), Ok(r)) = (&memo, &res) {
                m.put(&key, r);
            }
            res
        };
        let mut sink = |i: usize, results: Results| -> Result<(), SplitError> {
            for r in results {
                let f = match &again[i] {
                    Again::File(p) => &files[*p],
                    Again::Cpk(j) => &j.file,
                };
                if !r.uniq.is_empty() {
                    romfs_found_any = true;
                    handled.insert((f.root, f.rel.clone()));
                }
                match r.extra {
                    Extra::Defer(..) => {
                        return Err(red(format!(
                            "{}: Unity serialized file without type trees, and no bundle has a Shader type tree of the same hash to borrow",
                            r.rel
                        )));
                    }
                    Extra::Unreadable { why, count } => {
                        unreadable.push((why, count));
                        unreadable_files.insert((f.root, f.rel.clone()));
                    }
                    Extra::Trees(_) => merged.add(&mcx, r.uniq, r.pairs)?,
                }
            }
            Ok(())
        };
        run_pool(nj, again.len(), &work, &mut sink, log, false)?;
    }
    if !unreadable.is_empty() {
        log(&format!(
            "[RED] {} file(s) could not be read, their shaders are left out (first: {})",
            unreadable.iter().map(|u| u.1).sum::<usize>(),
            unreadable[0].0
        ));
    }
    let n_unreadable = unreadable.iter().map(|u| u.1).sum::<usize>();
    // ---- the carving fallback: the files no reader got a shader from, searched by their bytes (carve.rs) ------------------------------------------------
    match opts.carve.mode() {
        CarveMode::Always(lim) => {
            let env = CarveEnv {
                prof: &prof,
                zstd,
                common: common.as_ref(),
                zdicts: &zdicts,
                findex: &findex,
                gate,
                log,
                nj,
            };
            // every file, as the fallback mode: `files` left out the Visual Concepts stores (taken by their reader), so a store that reader got nothing
            // from was never carved; one it got shaders from is in `handled`
            carve_pass(&lim, &files_all, &handled, None, &env, &mcx, &mut merged)?;
        }
        CarveMode::Fallback(lim) => {
            let run_only: Option<Option<&HashSet<(usize, String)>>> = if !romfs_found_any {
                log(
                    "carve: no known RomFS shader format matched — falling back to byte-level detection",
                );
                Some(None)
            } else if !unreadable_files.is_empty() {
                log(&format!(
                    "carve: {} unreadable file(s) — falling back to byte-level detection on them",
                    unreadable_files.len()
                ));
                Some(Some(&unreadable_files))
            } else {
                None
            };
            if let Some(only) = run_only {
                let env = CarveEnv {
                    prof: &prof,
                    zstd,
                    common: common.as_ref(),
                    zdicts: &zdicts,
                    findex: &findex,
                    gate,
                    log,
                    nj,
                };
                carve_pass(&lim, &files_all, &handled, only, &env, &mcx, &mut merged)?;
            }
        }
        CarveMode::Off => {}
    }
    // play captures (ae5d8f51): game files, boot captures and add-ons keep any key they share with them
    let mut play_pairs: Vec<Pair> = Vec::new();
    if let Some(m) = opts.glslc_play {
        let (played, pp) = glslc_play(&mcx, m, log)?;
        merged.add(&mcx, played, vec![])?;
        play_pairs = pp;
    }

    // ---- pairs --------------------------------------------------------------------------------------------------------------------
    let per_src = merged.finish_preferred(&prof);
    let Merged {
        keys,
        pairs: mut all_pairs,
        mut spill,
        ..
    } = merged;
    // `any(k in keys and keys[k][0].startswith('/glslc_play/') for k in pair[:3])`: the tuple's first three items (a tag, or a mesh triple's pixel key, is the third)
    all_pairs.extend(play_pairs.into_iter().filter(|p| {
        let third = match p.kind {
            PairKind::Var => None,
            PairKind::Mesh => Some(&p.c),
            _ => None, // the tag ('prog', 'cover', 'geo') is no key
        };
        [Some(&p.a), Some(&p.b), third].iter().flatten().any(|k| {
            keys.get(*k)
                .is_some_and(|h| h.label.starts_with("/glslc_play/"))
        })
    }));
    let of = |kind: PairKind| -> BTreeSet<(String, String)> {
        all_pairs
            .iter()
            .filter(|p| p.kind == kind)
            .map(|p| (p.a.clone(), p.b.clone()))
            .collect()
    };
    // the mesh triples (mesh_pairs.tsv, 685d2aec) and the vertex / geometry pairs (geo_pairs.tsv, 610baa4d) go to their own tables
    let mesh: BTreeSet<(String, String, String)> = all_pairs
        .iter()
        .filter(|p| p.kind == PairKind::Mesh)
        .map(|p| (p.a.clone(), p.b.clone(), p.c.clone()))
        .collect();
    let geo = of(PairKind::Geo);
    let mut prog = of(PairKind::Prog);
    let mut pso_cover = of(PairKind::Cover);
    let pairs = of(PairKind::Var);
    prog = prog.difference(&pairs).cloned().collect();
    // faf91a9d: the legacy Unity pass-input covers stay apart from the real pairs (`pso_cover -= pairs | prog`)
    pso_cover.retain(|x| !pairs.contains(x) && !prog.contains(x));
    // the single-stage covers (`sp_cover = sp - pairs`), written under their own comment line
    let mut sp_cover: BTreeSet<(String, String)> = BTreeSet::new();
    // separable_pairs(keys, pairs | prog): single-stage programs and unpaired single-stage BNSH shaders
    let mut paired_vs: HashSet<&str> = HashSet::new();
    let mut paired_ps: HashSet<&str> = HashSet::new();
    for (v, p) in pairs.iter().chain(prog.iter()) {
        paired_vs.insert(v.as_str());
        paired_ps.insert(p.as_str());
    }
    let single: Vec<&String> = keys
        .iter()
        .filter(|(k, s)| {
            s.st == St::Vs
                && SINGLE_STAGE.iter().any(|x| s.label.contains(x))
                && !s.label.contains("#var")
                && !(!s.label.starts_with("main")
                    && s.label.contains("#NXSH@")
                    && paired_vs.contains(k.as_str()))
        })
        .map(|(k, _)| k)
        .collect();
    let mut sp: BTreeSet<(String, String)> = BTreeSet::new();
    let mut cover: Vec<String> = Vec::new();
    let read_ps_inputs = |spill: &mut Spill,
                          k: &String,
                          s: &Held,
                          prefix: &mut Vec<u8>|
     -> Result<(String, BTreeSet<u32>), SplitError> {
        spill.read_ctl_prefix(s.at, 8, prefix).map_err(io)?;
        let nvn2 = s.at.nctl as usize >= crate::ctl::NVN2_KEY_CTL
            && prefix.len() == 8
            && prefix[..4] == crate::ctl::CTL_MAGIC
            && prefix[4..8] == [0xc9, 0, 0, 0];
        spill
            .read_code_prefix(s.at, crate::scan::PS_INPUTS_PREFIX, prefix)
            .map_err(io)?;
        let set = crate::scan::ps_inputs_pub(nvn2, prefix).map_err(|e| red(e.to_string()))?;
        Ok((k.clone(), set))
    };
    let mut prefix: Vec<u8> = Vec::new();
    if !single.is_empty() {
        let mut ins: BTreeMap<String, BTreeSet<u32>> = BTreeMap::new();
        for (k, s) in keys.iter().filter(|(_, s)| s.st == St::Ps) {
            let (kk, set) = read_ps_inputs(&mut spill, k, s, &mut prefix)?;
            ins.insert(kk, set);
        }
        cover = crate::scan::pixel_cover_of_inputs(&ins);
        for v in &single {
            for p in &cover {
                sp.insert(((*v).clone(), p.clone()));
            }
        }
    }
    let mut by_var: HashMap<&str, Vec<(St, &str)>> = HashMap::new();
    for (k, s) in &keys {
        if s.label.contains("#BNSH@") && s.label.contains("#var") {
            by_var
                .entry(s.label.as_str())
                .or_default()
                .push((s.st, k.as_str()));
        }
    }
    for st_keys in by_var.values() {
        let has_ps = st_keys.iter().any(|(st, _)| *st == St::Ps);
        let has_vs_or_ms = st_keys.iter().any(|(st, _)| matches!(st, St::Vs | St::Ms));
        if has_ps && has_vs_or_ms {
            for &(st, k) in st_keys {
                if st == St::Vs {
                    paired_vs.insert(k);
                } else if st == St::Ps {
                    paired_ps.insert(k);
                }
            }
        }
    }
    let single_set: HashSet<&str> = single.iter().map(|k| k.as_str()).collect();
    let bnsh_vs: Vec<&String> = keys
        .iter()
        .filter(|(k, s)| {
            s.st == St::Vs
                && s.label.contains("#BNSH@")
                && !paired_vs.contains(k.as_str())
                && !single_set.contains(k.as_str())
        })
        .map(|(k, _)| k)
        .collect();
    let bnsh_ps_keys: Vec<(&String, &Held)> = keys
        .iter()
        .filter(|(k, s)| {
            s.st == St::Ps && s.label.contains("#BNSH@") && !paired_ps.contains(k.as_str())
        })
        .collect();
    if !bnsh_vs.is_empty() && !bnsh_ps_keys.is_empty() {
        let mut ins: BTreeMap<String, BTreeSet<u32>> = BTreeMap::new();
        for (k, s) in bnsh_ps_keys {
            let (kk, set) = read_ps_inputs(&mut spill, k, s, &mut prefix)?;
            ins.insert(kk, set);
        }
        let bnsh_cover = crate::scan::pixel_cover_of_inputs(&ins);
        for v in &bnsh_vs {
            for p in &bnsh_cover {
                sp.insert(((*v).clone(), p.clone()));
            }
        }
        for c in bnsh_cover {
            if !cover.contains(&c) {
                cover.push(c);
            }
        }
    }
    let sp_vs_count = sp
        .iter()
        .map(|(v, _)| v.as_str())
        .collect::<BTreeSet<_>>()
        .len();
    for x in sp {
        if !pairs.contains(&x) {
            sp_cover.insert(x);
        }
    }
    if !cover.is_empty() {
        log(&format!(
            "single-stage programs: {} vertex shaders are paired with a cover of {} pixel shader(s) ({})",
            thousands(sp_vs_count),
            cover.len(),
            cover.join(" ")
        ));
    }

    // ---- the package: one record per key, sorted -------------------------------------------------------------------------------------
    fs::create_dir_all(opts.pkg_dir).map_err(io)?;
    for e in fs::read_dir(opts.pkg_dir).map_err(io)? {
        let e = e.map_err(io)?;
        if e.file_name().to_string_lossy().ends_with(".bin") {
            let _ = fs::remove_file(e.path());
        }
    }
    // sorted by (group, label, key): each shader's group is found once (`prof.group` is a scan of the profile's groups), not twice per comparison
    let mut order: Vec<(&str, &String, &Held)> = keys
        .iter()
        .map(|(k, h)| (prof.group(&h.label), k, h))
        .collect();
    order.sort_by(|a, b| (a.0, &a.2.label, a.1).cmp(&(b.0, &b.2.label, b.1)));
    let mut writers: HashMap<String, std::io::BufWriter<fs::File>> = HashMap::new();
    let mut counts: HashMap<String, usize> = HashMap::new();
    let mut rows: Vec<(String, usize, &'static str, &str, &str)> = Vec::with_capacity(order.len());
    let mut bytes: Vec<u8> = Vec::new();
    let mut stat: BTreeMap<&'static str, usize> = BTreeMap::new();
    let mut facts: BTreeMap<String, serde_json::Value> = BTreeMap::new();
    let write_result = (|| -> Result<(), SplitError> {
        for (group, key, s) in &order {
            let name = format!("{}_{}.bin", s.st.short(), group);
            spill.read(s.at, &mut bytes).map_err(io)?;
            let (ctl, code) = bytes.split_at(s.at.nctl as usize);
            let rec = record(key, ctl, code).map_err(red)?;
            let idx = counts.entry(name.clone()).or_insert(0);
            rows.push((
                name.clone(),
                *idx,
                s.st.name(),
                key.as_str(),
                s.label.as_str(),
            ));
            *idx += 1;
            if !writers.contains_key(&name) {
                let f = fs::File::create(opts.pkg_dir.join(&name)).map_err(io)?;
                writers.insert(name.clone(), std::io::BufWriter::with_capacity(1 << 20, f));
            }
            writers
                .get_mut(&name)
                .unwrap()
                .write_all(&rec)
                .map_err(io)?;
            *stat.entry(s.st.short()).or_insert(0) += 1;
            if s.st == St::Cs {
                // NVN2: the thread group at +0x58; shared memory taken from +0x64
                let ([x, y, z], sh) = compute_facts(ctl)
                    .map_err(|e| red(format!("compute shader {key}: control {e} ({})", s.label)))?;
                facts.insert(
                    (*key).clone(),
                    serde_json::json!({"local": [x, y, z], "shared": sh}),
                );
            }
        }
        for (_, mut w) in writers.drain() {
            w.flush().map_err(io)?;
        }
        Ok(())
    })();
    if let Err(e) = write_result {
        // the Python writes nothing when a record cannot be cut: do not leave half a package behind
        drop(writers);
        for n in counts.keys() {
            let _ = fs::remove_file(opts.pkg_dir.join(n));
        }
        return Err(e);
    }

    // ---- the tables ------------------------------------------------------------------------------------------------------------------
    fs::create_dir_all(opts.tables_dir).map_err(io)?;
    let any = |pred: &dyn Fn(&str) -> bool| rows.iter().any(|r| pred(r.4));
    let unity_shader = |w: &str| {
        w.contains("#var")
            && !w.contains("#HCPS@")
            && !w.contains("#PMAP@")
            && !w.contains("#BNSH@")
            && !w.contains("#MSHD#")
            && !w.contains("#SDF#")
            && !w.contains("#GLSLC@")
            && !w.contains("#SNVN@")
            && !w.contains("#BSHD#")
    };
    let kinds: Vec<&str> = [
        (
            "BNSH / BAHS",
            any(&|w| w.contains("#BNSH@") || w.contains("#BAHS@")),
        ),
        ("Monolith HCPS / SLCT", any(&|w| w.contains("#HCPS@"))),
        ("Unity Shader", any(&unity_shader)),
        ("Retro Studios SNVN", any(&|w| w.contains("#SNVN@"))),
        ("phx PMAP", any(&|w| w.contains("#PMAP@"))),
        ("MSHD", any(&|w| w.contains("#MSHD#"))),
        ("GLSLC", any(&|w| w.contains("#GLSLC@"))),
        ("RE Engine SDF", any(&|w| w.contains("#SDF#"))),
        ("MT Framework SPK", any(&|w| w.contains("#MTSPK@"))),
        ("MonoGame MGFX", any(&|w| w.contains("#MGFX@"))),
        (
            "PlatinumGames shader objects",
            any(&|w| w.contains("#PGSO")),
        ),
        (
            "Snowdrop shader objects",
            any(&|w| w.contains("#SNOWDROP@")),
        ),
        ("Liquid Engine shaders", any(&|w| w.contains("#LIQUID@"))),
        ("Saber shader caches", any(&|w| w.contains("#SDC@"))),
        ("Larian BSHD", any(&|w| w.contains("#BSHD#"))),
        ("Needle", any(&|w| w.contains("#NEEDLE@"))),
        ("Visual Concepts ZIP shaders", any(&|w| w.contains("#VC@"))),
        (
            "Unreal Engine shader code archives",
            any(&|w| w.contains("#UE")),
        ),
        ("Media.Vision NXSH", any(&|w| w.contains("#NXSH@"))),
        ("Telltale effect packs", any(&|w| w.contains("#TTFX@"))),
    ]
    .iter()
    .filter(|(_, hit)| *hit)
    .map(|(k, _)| *k)
    .collect();
    let t = |n: &str| opts.tables_dir.join(n);
    // each table is written whole or not at all (`<name>.part`, then renamed over it): the old one stays when this run cannot finish it (review r2, N7)
    write_atomic(&t("shader_map.tsv"), |f| {
        writeln!(f, "# kind: evidence  {} ({} in RomFS + main) \u{2192} control section + code area keys (dm/gfx/tools/shader_split.py)", prof.note, kinds.join(" / "))?;
        writeln!(f, "# column 5 records where each key first appears, a copy in the game before one in an add-on; no PC shader pairing supplied")?;
        writeln!(f, "package\tindex\tstage\tdm_ctl_sha16\tsource")?;
        for r in &rows {
            writeln!(f, "{}\t{}\t{}\t{}\t{}", r.0, r.1, r.2, r.3, r.4)?;
        }
        Ok(())
    })
    .map_err(io)?;
    // Hand-written facts the machine code cannot give (the profile's shader_facts_manual.tsv, same row format) are merged over the generated ones
    if prof.manual_facts.exists() {
        let text = fs::read_to_string(&prof.manual_facts).map_err(io)?;
        for ln in text.lines() {
            if ln.trim().is_empty() || ln.starts_with('#') {
                continue;
            }
            let (k, v) = ln.split_once('\t').ok_or_else(|| {
                red(format!(
                    "{}: a facts row without a tab: {ln:?}",
                    prof.manual_facts.display()
                ))
            })?;
            let add: serde_json::Value = serde_json::from_str(v)
                .map_err(|e| red(format!("{}: {k}: {e}", prof.manual_facts.display())))?;
            let mut base = facts
                .get(k)
                .cloned()
                .unwrap_or_else(|| serde_json::json!({}));
            if let (Some(b), Some(a)) = (base.as_object_mut(), add.as_object()) {
                for (kk, vv) in a {
                    b.insert(kk.clone(), vv.clone());
                }
            }
            facts.insert(k.to_string(), base);
        }
    }
    write_atomic(&t("shader_facts.tsv"), |f| {
        writeln!(f, "# Answer table for translation queries (generated by dm/gfx/tools/shader_split.py, do not edit): key <TAB> fact JSON. No PC shader pairing supplied: only the thread group / shared memory of compute shaders (taken from the control section); other queries get the translator defaults")?;
        for (k, v) in &facts {
            writeln!(f, "{k}\t{}", crate::pyjson::compact_sorted(v))?;
        }
        Ok(())
    })
    .map_err(io)?;
    write_atomic(&t("shader_pairs.tsv"), |f| {
        writeln!(f, "# kind: evidence  vertex / pixel shader pairs within BNSH variations (generated by dm/gfx/tools/shader_split.py, do not edit): vertex key <TAB> pixel key")?;
        for (a, b) in &pairs {
            writeln!(f, "{a}\t{b}")?;
        }
        if !sp_cover.is_empty() {
            writeln!(f, "# cover: single-stage padding pairs (for vertex output padding only; skipped by pso_offline.py and pso_prebuild)")?;
            for (a, b) in &sp_cover {
                writeln!(f, "{a}\t{b}")?;
            }
        }
        Ok(())
    })
    .map_err(io)?;
    write_atomic(&t("pso_pairs.tsv"), |f| {
        writeln!(f, "# kind: evidence  supplemental vertex / pixel shader pairs (BAHS program variations and legacy Unity pass-input covers) for vertex output padding and the pipeline prebuild (generated by dm/gfx/tools/shader_split.py, do not edit): vertex key <TAB> pixel key")?;
        for (a, b) in &prog {
            writeln!(f, "{a}\t{b}")?;
        }
        if !pso_cover.is_empty() {
            writeln!(f, "# cover: legacy Unity pass-input padding pairs (for vertex output padding only; skipped by pso_offline.py and pso_prebuild)")?;
            for (a, b) in &pso_cover {
                writeln!(f, "{a}\t{b}")?;
            }
        }
        Ok(())
    })
    .map_err(io)?;
    // beside the pair table: geo_pairs.tsv and mesh_pairs.tsv (var_pairs; 610baa4d, 685d2aec)
    write_atomic(&t("geo_pairs.tsv"), |f| {
        writeln!(f, "# kind: evidence  vertex / geometry shader pairs within shader variations, for mesh libraries (generated by dm/gfx/tools/shader_split.py, do not edit): vertex key <TAB> geometry key")?;
        for (a, b) in &geo {
            writeln!(f, "{a}\t{b}")?;
        }
        Ok(())
    })
    .map_err(io)?;
    write_atomic(&t("mesh_pairs.tsv"), |f| {
        writeln!(f, "# kind: evidence  task / mesh / pixel shader triples within shader variations, for mesh pipeline bases (generated by dm/gfx/tools/shader_split.py, do not edit): M <TAB> task key (or -) <TAB> mesh key <TAB> pixel key (or -)")?;
        for (a, b, c) in &mesh {
            writeln!(f, "M\t{a}\t{b}\t{c}")?;
        }
        Ok(())
    })
    .map_err(io)?;
    let mut ps: Vec<(String, i64)> = per_src.clone();
    ps.sort_by_key(|a| std::cmp::Reverse(a.1)); // Counter.most_common(): by count, ties in insertion order (a stable sort)
    log(&format!(
        "shaders: {} ({}); sources {}; compute shader answers {} rows; variation pairs {}{}",
        rows.len(),
        stat.iter()
            .map(|(s, n)| format!("{} {}", St::from_short(s).unwrap().name(), n))
            .collect::<Vec<_>>()
            .join(", "),
        ps.iter()
            .map(|(g, n)| format!("{g} {n}"))
            .collect::<Vec<_>>()
            .join(", "),
        facts.len(),
        pairs.len(),
        if sp_cover.is_empty() {
            String::new()
        } else {
            format!(" (+ {} cover)", sp_cover.len())
        }
    ));
    // which readers this game needed (record.rs): written only for a split that finished
    if let Some(path) = opts.record {
        // every top-level file, the Visual Concepts stores too (their reader is in `uses` through its labels)
        let mut rec = crate::record::classify_files(&files_all);
        rec.uses.insert("generic".into()); // main is scanned by the generic readers
        for r in &rows {
            rec.add_label(r.4);
        }
        let text = rec.text();
        write_atomic(path, |f| f.write_all(text.as_bytes())).map_err(io)?;
    }
    let (reused, ran) = memo
        .as_ref()
        .map(|m| {
            (
                m.hits.load(Ordering::Relaxed),
                m.runs.load(Ordering::Relaxed),
            )
        })
        .unwrap_or((0, 0));
    Ok(SplitStats {
        shaders: rows.len(),
        jobs_reused: reused,
        jobs_ran: ran,
        unreadable: n_unreadable,
        by_stage: stat
            .iter()
            .map(|(s, n)| (St::from_short(s).unwrap().name().to_string(), *n))
            .collect(),
    })
}

/// A carved file's result: the shaders that are new to the file, their pairs, and what the carve cost
type Carved = (Vec<(String, Shader)>, Vec<Pair>, CarveStats);

/// what the carving pass shares with the split
struct CarveEnv<'e> {
    prof: &'e Profile,
    zstd: &'e dyn Zstd,
    common: Option<&'e HashMap<u32, String>>,
    zdicts: &'e HashMap<u32, Vec<u8>>,
    findex: &'e FileIndex,
    gate: &'e dyn JobGate,
    log: &'e (dyn Fn(&str) + Sync),
    nj: usize,
}

/// The carving fallback over the files no reader got a shader from. Which files and how much of each is decided before anything is read, from sizes alone (so the same files are carved
/// whatever the threads do): a file is left when its head says it is media, and when the game's budget (`per_game_scan`) has no room for its capped size (smaller files after it may still fit).
/// The carved shaders go in only when their key is not in the split already, labelled `carve:/<file>@<offset>...`; a file whose carve cannot be keyed is left (and named).
fn carve_pass(
    lim: &CarveLimits,
    files: &[FileRef],
    handled: &HashSet<(usize, String)>,
    only_files: Option<&HashSet<(usize, String)>>,
    env: &CarveEnv<'_>,
    mcx: &Ctx<'_>,
    merged: &mut Merged<'_>,
) -> Result<(), SplitError> {
    let t0 = Instant::now();
    let (mut planned, mut over_budget, mut media) = (0u64, 0usize, 0usize);
    let mut cands: Vec<&FileRef> = Vec::new();
    for f in files {
        let n = f.loc.len();
        let key = (f.root, f.rel.clone());
        if let Some(only) = only_files
            && !only.contains(&key)
        {
            continue;
        }
        if n < 0x40 || handled.contains(&key) {
            continue;
        }
        if f.loc
            .open()
            .and_then(|s| s.read(0, 16))
            .is_ok_and(|h| is_media(&h))
        {
            media += 1;
            continue;
        }
        let take = n.min(lim.per_file_scan);
        if planned + take > lim.per_game_scan {
            over_budget += 1;
            continue;
        }
        planned += take;
        cands.push(f);
    }
    let chunks: Vec<&[&FileRef]> = cands.chunks(8).collect();
    let empty_trees = Trees::new();
    let log = env.log;
    let work = |i: usize| -> Result<Vec<Carved>, String> {
        let mut res: Option<Vec<Carved>> = None;
        env.gate.run(&mut || {
            let cx = make_cx(
                env.prof,
                env.zstd,
                env.common,
                &empty_trees,
                env.zdicts,
                log,
                env.findex,
                None,
            );
            let mut out = Vec::new();
            for f in chunks[i] {
                let Ok(src) = f.loc.open() else { continue };
                let c = carve_source(&cx, &src, &f.rel, lim);
                let mut stats = c.stats;
                if c.shaders.is_empty() {
                    out.push((Vec::new(), Vec::new(), stats));
                    continue;
                }
                match crate::scan::finish(&cx, &f.rel, c.shaders, [], Trees::new()) {
                    Ok(r) => out.push((r.uniq, r.pairs, stats)),
                    Err(e) => {
                        // two different shaders under one key: nothing of this file is taken
                        log(&format!(
                            "[carve] {}: {e} (its carved shaders are left out)",
                            f.rel
                        ));
                        stats.shaders = 0;
                        stats.rejected += 1;
                        out.push((Vec::new(), Vec::new(), stats));
                    }
                }
            }
            res = Some(out);
        });
        Ok(res.unwrap_or_default())
    };
    let (mut total, mut found, mut added) = (CarveStats::default(), 0usize, 0usize);
    let mut sink = |_i: usize, results: Vec<Carved>| -> Result<(), SplitError> {
        for (uniq, pairs, stats) in results {
            total.add(&stats);
            found += uniq.len();
            // only a key the split does not have: what the readers found stays as it is
            let fresh: Vec<(String, Shader)> = uniq
                .into_iter()
                .filter(|(k, _)| !merged.keys.contains_key(k))
                .collect();
            let fresh_keys: HashSet<&str> = fresh.iter().map(|(k, _)| k.as_str()).collect();
            // a pair is kept when it names a shader this file adds
            let pairs: Vec<Pair> = pairs
                .into_iter()
                .filter(|p| {
                    fresh_keys.contains(p.a.as_str())
                        || fresh_keys.contains(p.b.as_str())
                        || (p.kind == PairKind::Mesh && fresh_keys.contains(p.c.as_str()))
                })
                .collect();
            added += fresh.len();
            merged.add(mcx, fresh, pairs)?;
        }
        Ok(())
    };
    run_pool(env.nj, chunks.len(), &work, &mut sink, log, false)?;
    log(&format!(
        "carve: {} file(s) carved, {} shader(s) added ({} found, {} already known), {} bytes scanned ({} expanded from {} stream(s)), {} candidate(s) rejected, {} limit(s) hit, {} file(s) left over the budget, {} media file(s) skipped, {:.1} s",
        total.files,
        added,
        found,
        found - added,
        thousands(total.scanned as usize),
        thousands(total.expanded as usize),
        total.streams,
        total.rejected,
        total.capped,
        over_budget,
        media,
        t0.elapsed().as_secs_f64()
    ));
    Ok(())
}

/// the play captures' shaders (one per key) and their pairs
type Played = (Vec<(String, Shader)>, Vec<Pair>);

/// `glslc_play(manifest)`: the whole GLSLC outputs of the host's play capture, each file's pairs kept even when only one of their stages needs a new row; a file that cannot be read or holds
/// no whole output is named and passed over
fn glslc_play(
    cx: &Ctx<'_>,
    manifest: &Path,
    log: &(dyn Fn(&str) + Sync),
) -> Result<Played, SplitError> {
    let text = fs::read_to_string(manifest)
        .map_err(|e| SplitError::Input(format!("{}: {e}", manifest.display())))?;
    let paths: Vec<String> = serde_json::from_str(&text)
        .map_err(|e| SplitError::Input(format!("{}: {e}", manifest.display())))?;
    let (mut played, mut pairs) = (Vec::new(), Vec::new());
    for path in paths {
        let base = path.rsplit('/').next().unwrap_or(&path);
        let label = format!("/glslc_play/{base}");
        let data = match fs::read(&path) {
            Ok(d) => d,
            Err(e) => {
                // `OSError` as Python words it: [Errno n] strerror: 'path'
                let msg = e.to_string();
                let strerror = msg.split(" (os error").next().unwrap_or(&msg);
                let why = match e.raw_os_error() {
                    Some(n) => format!("[Errno {n}] {strerror}: {}", crate::casc::py_repr(&path)),
                    None => msg.clone(),
                };
                log(&format!(
                    "[RED] {path}: could not read GLSLC capture: {why}"
                ));
                continue;
            }
        };
        let whole = crate::bytes::starts(&data, &GLSLC_MAGIC)
            && crate::glslc::glslc_layout(&data, 0)
                .map_err(|e| red(e.to_string()))?
                .0
                == data.len();
        let found = if whole {
            crate::glslc::glslc_shaders_at(&data, &label, false, &[0])
                .map_err(|e| red(e.to_string()))?
        } else {
            Vec::new()
        };
        if found.is_empty() {
            log(&format!("[RED] {path}: no complete GLSLC shader output"));
            continue;
        }
        pairs.extend(crate::scan::var_pairs_of(cx, &found).map_err(|e| red(e.to_string()))?);
        played.extend(found);
    }
    let uniq = crate::scan_types::uniq_keys(cx, played).map_err(|e| red(e.to_string()))?;
    Ok((uniq, pairs))
}

#[cfg(test)]
mod run_pool_tests {
    use super::*;

    #[test]
    fn run_pool_keeps_reporting_progress_after_500ms_timeout() {
        let logs = Mutex::new(Vec::new());
        let mut seen = Vec::new();
        run_pool(
            1,
            3,
            &|i| {
                if i == 0 || i == 1 {
                    std::thread::sleep(Duration::from_millis(550));
                }
                Ok(i)
            },
            &mut |i, v| {
                assert_eq!(i, v);
                seen.push(v);
                Ok(())
            },
            &|line| logs.lock().unwrap().push(line.to_string()),
            true,
        )
        .unwrap();
        let logs = logs.into_inner().unwrap();
        assert_eq!(seen, vec![0, 1, 2]);
        assert!(
            logs.iter()
                .any(|l| l == "progress: 1/3" || l == "progress: 2/3"),
            "expected intermediate progress log after >500ms job, got {logs:?}"
        );
        assert_eq!(logs.last().map(String::as_str), Some("progress: 3/3"));
    }
}

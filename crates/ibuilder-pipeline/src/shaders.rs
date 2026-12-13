//! Stage 3 on the phone: the game's shaders become a library THIS host takes, with no Mac (docs/GAME-APP.md §8.7), and everything around it that survives a kill:
//! the resumable work folder (`ShaderResume`, DECISIONS trap 74), the memory/thermal-gated threads (traps 71 and 76), the shared translation cache (trap 51), the
//! "this game holds no shader" marker, libraries that are stale because the split or the DLC set changed (traps 33, 67), and the live shaders the running game lacks (trap 68).
//!
//! The split and the translation themselves are `ShaderBackend` (the `ibuilder-shader` crate); the translator (`dmsh_xlate`, C#) and SPIRV-Cross (C) are the host's `ShaderTools`.

use crate::adapters::{
    BuildRequest, LiveEntry, LiveRequest, ShaderBackend, ShaderTools, SplitReader, SplitRequest,
};
use crate::ctx::Ctx;
use crate::error::{PipelineError, Result};
use crate::gate::ShaderMemoryGate;
use crate::layout::Docs;
use crate::live::LiveQueue;
use crate::log::Log;
use crate::memory::{MemSource, SHADER_PER_JOB, mem_line, release_memory, shader_jobs_for_memory};
use crate::settings::shader_pulling_wanted;
use crate::shaderpack::{
    SHADER_PACK_SUFFIX, aoc_images, cache_keep_effective, cache_limit_bytes, dlc_signature,
    install_shader_packs, prune_lru, set_cache_keep, set_tool_memo, shader_cache_folder, stale_dlc,
    tool_memo_wanted, top_up_pack,
};
use crate::stage::write_stage;
use crate::stop;
use crate::tsv::map_has_rows;
use crate::util::{
    MIB, folder_bytes, gib_text, is_dir, is_file, list_names, read_text, rmtree, utc_now_iso,
    write_atomic,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;

/// What stage 3 leaves in its work folder when a person paused or cancelled the build (`stop`): the work is kept (the split, the shader cache when it is the work folder's own) and this file,
/// "<pause|cancel> <time>", says a person stopped it. The next run then does not take the folder for one an earlier run DIED under (the memory kill that makes a run read and translate on one
/// thread, below), and goes on at full speed.
pub const STOPPED_BY_USER: &str = "stopped.by.user";
/// In the work folder of a FINISHED build whose cache is kept (`shader_cache_keep=1`): the folder holds only the split (`pkg/`, `tables/`, `split.ok`, `resume.json`), which the next build of the
/// same game, DLC, split version and chain takes as it is (the split is a tenth of a build, and all of a build that finds everything in the cache). The marker makes the next run take the
/// folder for what it is, not for one the system ended (which would run at half speed and say so)
pub const KEPT_SPLIT: &str = "kept.split";
/// In the work folder: how many runs in a row ended under it without a person stopping them (a kill: memory, a crash, the background time running out). Removed with the folder,
/// and when a person stops the build.
pub const KILLED_RUNS: &str = "killed.runs";
/// Speed-up B6 (2026-11-23): in the work folder, the game's previous library of this chain (`b-<chain>.img` and its digests table `b-<chain>.img.digests`), kept aside when a stale pack
/// is rebuilt (a game update, a DLC change, a re-split) until the new library is in place. The build (`ibuilder_shaderbuild::cache::Store`) finds it as `<out_dir>/prev/` (hard links made
/// before the build) and takes every shader whose digest did not change from it instead of translating it again: the new image is byte for byte the one a build without it makes. It goes
/// with the work folder (a finished build, a failed one, or a game the app deletes) and stays with it when a person stops the build (the resumed build takes it again).
pub const PREV_LIBRARY: &str = "prev";
/// What the build leaves in `<out_dir>/prev/` about the previous library (`ibuilder_shaderbuild::cache::REUSE_FILE`): `state`, `entries`, `looked`, `hits` rows
pub const PREV_REUSE: &str = "reuse.tsv";

/// The split's tables the build reads from the profile folder (and that ride with the pack, as every `.tsv` of it does). nxnative 34a7b06: `geo_pairs.tsv` (610baa4d, every
/// vertex / geometry pair of a shader variation: the build composes their mesh libraries, and the library's input digest covers it) and `mesh_pairs.tsv` (685d2aec, the task / mesh /
/// pixel triples the host prebuilds Metal 4 mesh pipeline bases for, read beside the shader map), kept as `pso_pairs.tsv` is
pub const SHADER_TABLES: [&str; 6] = [
    "shader_map.tsv",
    "shader_facts.tsv",
    "shader_pairs.tsv",
    "pso_pairs.tsv",
    "geo_pairs.tsv",
    "mesh_pairs.tsv",
];

fn hex(d: &[u8]) -> String {
    d.iter().map(|b| format!("{b:02x}")).collect()
}

/// `file_fingerprint`: a file's identity for "the same input as last time": its size and a hash of its first and last 4 MiB (a game's RomFS.img is many GB: reading all of it
/// would cost what the resume saves, and a rewritten copy of the same bytes, as a new extraction makes, must still count as the same file, which its modification time would not).
/// "-" when unreadable. (A sha256 prefix where the Python app used sha1's: a work folder left by the Python app does not resume once, which is harmless.)
pub fn file_fingerprint(path: &Path) -> String {
    const FOUR: u64 = 4 * MIB;
    let go = || -> std::io::Result<String> {
        let size = fs::metadata(path)?.len();
        let mut f = fs::File::open(path)?;
        let mut h = Sha256::new();
        let mut buf = vec![0u8; FOUR as usize];
        let mut read_up_to = |f: &mut fs::File, h: &mut Sha256| -> std::io::Result<()> {
            let mut total = 0usize;
            while total < buf.len() {
                let n = f.read(&mut buf[total..])?;
                if n == 0 {
                    break;
                }
                total += n;
            }
            h.update(&buf[..total]);
            Ok(())
        };
        read_up_to(&mut f, &mut h)?;
        if size > 2 * FOUR {
            f.seek(SeekFrom::Start(size - FOUR))?;
        }
        read_up_to(&mut f, &mut h)?;
        Ok(format!("{size}:{}", &hex(&h.finalize())[..16]))
    };
    go().unwrap_or_else(|_| "-".to_string())
}

/// `shader_work_signature`: what an interrupted stage 3's work folder is valid for: the game (its RomFS and main), its DLC images, the shader split and translation chain of this
/// app, and the game's profile tables. Anything else changing means the work is not reused.
pub fn shader_work_signature(
    split_version: &str,
    tid: &str,
    chain: &str,
    dlc: &[PathBuf],
    romfs: &Path,
    main_nso: &Path,
    derived: Option<&Path>,
) -> String {
    let mut h = Sha256::new();
    let mut parts: Vec<String> = vec![
        "shader-work-1".into(),
        split_version.into(),
        tid.into(),
        chain.into(),
        dlc_signature(dlc),
        file_fingerprint(romfs),
        file_fingerprint(main_nso),
    ];
    parts.extend(dlc.iter().map(|p| file_fingerprint(p)));
    for p in parts {
        h.update(p.as_bytes());
        h.update(b"\0");
    }
    if let Some(d) = derived.filter(|d| is_dir(d)) {
        for name in list_names(d) {
            let path = d.join(&name);
            if (name.ends_with(".tsv") || name == crate::seedlist::SEED_GZ) && is_file(&path) {
                h.update(name.as_bytes());
                h.update(b"\0");
                if let Ok(b) = fs::read(&path) {
                    h.update(&b);
                }
            }
        }
    }
    hex(&h.finalize())[..24].to_string()
}

/// The game's stage 3 work folder (`Documents/shaders/<id>.work`), made resumable. iOS can end the app under stage 3 (SIGKILL, nothing logged); the folder it leaves holds what was finished:
///   * `splitjobs/`: every finished job of the shader split (the backend's memo), so the next split runs only the jobs that were not done and its output is byte-identical to an uninterrupted one;
///   * `split.ok`: the split finished (its shader count): `pkg/` and `tables/` are complete and the split is not run again;
///   * the translation's finished shaders are in the shader cache (`cas-<chain>.dmsb`, a folder with one file per shader, each renamed into place when it is finished: a kill keeps them), which this build keeps in the work folder (`cas/`) when the shared cache is off.
///
/// `resume.json` holds the signature of the inputs (`shader_work_signature`): the same game, DLC, split version and chain resume; a different signature empties the folder.
/// A partial job file (a kill mid-write) is a temp name and is dropped.
pub struct ShaderResume {
    pub work: PathBuf,
    sig: String,
    pub resumed: bool,
}

impl ShaderResume {
    pub const FILE: &'static str = "resume.json";
    pub const OK: &'static str = "split.ok";

    pub fn new(work: &Path, sig: &str) -> ShaderResume {
        ShaderResume {
            work: work.to_path_buf(),
            sig: sig.to_string(),
            resumed: false,
        }
    }

    pub fn jobs_dir(&self) -> PathBuf {
        self.work.join("splitjobs")
    }

    fn read(&self, name: &str) -> Option<Value> {
        serde_json::from_str(&read_text(&self.work.join(name)).ok()?).ok()
    }

    fn write(&self, name: &str, v: &Value) -> std::io::Result<()> {
        write_atomic(&self.work.join(name), v.to_string().as_bytes())
    }

    /// Keeps the folder when it was left by a run of the same inputs, else starts it empty. True when kept.
    pub fn open(&mut self) -> bool {
        let info = if is_dir(&self.work) {
            self.read(Self::FILE)
        } else {
            None
        };
        if info
            .as_ref()
            .and_then(|i| i.get("sig"))
            .and_then(|s| s.as_str())
            == Some(self.sig.as_str())
        {
            self.resumed = true;
            let mut stack = vec![self.work.clone()];
            while let Some(d) = stack.pop() {
                let Ok(rd) = fs::read_dir(&d) else { continue };
                for e in rd.flatten() {
                    let p = e.path();
                    if e.file_type().map(|t| t.is_dir()).unwrap_or(false) {
                        stack.push(p);
                    } else if e.file_name().to_string_lossy().contains(".tmp") {
                        let _ = fs::remove_file(&p);
                    }
                }
            }
        } else {
            // everything goes but the previous library (B6: a game update changes the inputs, and its unchanged shaders are what that library is kept for)
            for name in list_names(&self.work) {
                if name != PREV_LIBRARY {
                    remove_path(&self.work.join(name));
                }
            }
            let _ = fs::create_dir_all(&self.work);
            let _ = self.write(
                Self::FILE,
                &json!({"sig": self.sig, "started": utc_now_iso()}),
            );
        }
        let _ = fs::create_dir_all(self.jobs_dir());
        self.resumed
    }

    /// The shader count of a finished split, when its pkg/ and tables/ are there; else `None`.
    pub fn split_done(&self) -> Option<usize> {
        let ok = self.read(Self::OK)?;
        if ok.get("sig").and_then(|s| s.as_str()) != Some(self.sig.as_str()) {
            return None;
        }
        let n = ok.get("n").and_then(|n| n.as_i64()).filter(|n| *n > 0)? as usize;
        let pkg = self.work.join("pkg");
        if !list_names(&pkg).iter().any(|n| n.ends_with(".bin")) {
            return None;
        }
        let tables = self.work.join("tables");
        if !["shader_map.tsv", "shader_facts.tsv"]
            .iter()
            .all(|t| is_file(&tables.join(t)))
        {
            return None;
        }
        Some(n)
    }

    pub fn mark_split(&self, n: usize) {
        let _ = self.write(Self::OK, &json!({"sig": self.sig, "n": n}));
    }
}

/// A `<pack>.none` marker ("this game holds no shader this split reads") is only believed when the split that wrote it reads the game as this app's would (`split_verdict`):
/// a newer split may read the game (Beach Buggy Racing 2's Vector Unit .apf archive: 0 shaders, then 496 with SPLIT_REV 3).
/// A marker without a `split` line was written before the version was recorded and is stale for the same reason. Its rows are `<key> <value>` lines.
fn marker_rows(text: &str) -> BTreeMap<String, String> {
    text.lines()
        .filter_map(|l| l.split_once(' '))
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect()
}

/// Beside `pack.txt`: every reason a shader stayed `.metal` in an AIR build, written by the build (`ibuilder_shaderbuild::build::AIR_FALLBACK_TSV`,
/// the same name: a test there checks it) into its out folder and kept in the pack.
pub const AIR_FALLBACK_TSV: &str = "air_fallback.tsv";

/// `pack.txt`'s rows (`<key> TAB <value>`)
fn pack_rows(text: &str) -> BTreeMap<String, String> {
    text.lines()
        .filter_map(|l| l.split_once('\t'))
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect()
}

/// GL / Vulkan (crate::layers): the backend's layer library version, `-` without one
fn layer_version(ctx: &Ctx) -> String {
    ctx.adapters
        .shaders
        .as_ref()
        .map(|b| b.layer_version())
        .unwrap_or_else(|| "-".to_string())
}

fn split_version(ctx: &Ctx) -> String {
    ctx.adapters
        .shaders
        .as_ref()
        .map(|b| b.split_version())
        .unwrap_or_else(|| "-".to_string())
}

/// The rows of a split's record (`split_record_path`: `revs`, `uses`, `unknown`) as the library keeps them: `split-revs`, `split-uses`, `split-unknown`
pub fn record_rows(record: &str) -> Vec<(String, String)> {
    record
        .lines()
        .filter_map(|l| l.split_once('\t'))
        .filter(|(k, _)| matches!(*k, "revs" | "uses" | "unknown"))
        .map(|(k, v)| (format!("split-{k}"), v.to_string()))
        .collect()
}

/// What `split_verdict` says of a library (or a no-shader marker) made on this device
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SplitVerdict {
    /// split by this app's split, or by one that reads the game the same way
    Current,
    /// current, after a look at what changed: these record rows replace the library's (this app's revisions, what the game uses), so the next run does not look again
    Kept(Vec<(String, String)>),
    /// split again: why
    Stale(String),
}

fn revs_of(t: &str) -> BTreeMap<String, u32> {
    t.split_whitespace()
        .filter_map(|w| w.split_once('='))
        .filter_map(|(n, r)| r.parse().ok().map(|r| (n.to_string(), r)))
        .collect()
}

/// `<ext>#<magic>` read by a reader that claims `.ext` or `#<hex prefix>` (`<ext>#*`: more first-byte kinds than the record keeps, any magic claim matches)
fn claims_kind(claims: &[String], kind: &str) -> bool {
    let (ext, magic) = kind.split_once('#').unwrap_or((kind, ""));
    claims.iter().any(|c| match c.strip_prefix('#') {
        Some(hex) => magic == "*" || (!hex.is_empty() && magic.starts_with(hex)),
        None => !c.is_empty() && ext == c,
    })
}

/// `split_verdict`: is the split a library (`rows`: its `pack.txt`, or a no-shader marker's lines) was made with current for this app? The split version is the GLOBAL revision: another
/// one makes every library stale. With per-reader revisions (`ShaderBackend::split_revisions`) only a library whose game needs a reader that changed is split again: a reader its
/// record uses, or one that claims a kind of file its record lists as read by no reader. A library from before records existed is taken to have the legacy revisions, and what its game
/// needs is asked of the backend (`split_probe`: its files classified again, the labels of its shader map); the answer is kept (`Kept`) so it is asked once.
pub fn split_verdict(
    backend: Option<&dyn ShaderBackend>,
    rows: &BTreeMap<String, String>,
    split_ver: &str,
    romfs: &Path,
    dlc: &[PathBuf],
    shader_map: Option<&Path>,
) -> SplitVerdict {
    let have = rows.get("split").map(String::as_str).unwrap_or("none");
    if split_ver == "-" {
        return SplitVerdict::Current;
    }
    if have != split_ver {
        return SplitVerdict::Stale(format!(
            "split by another version of the shader split ({have}, this app {split_ver})"
        ));
    }
    let Some(now) = backend.and_then(|b| b.split_revisions()) else {
        return SplitVerdict::Current;
    };
    let recorded = rows.get("split-revs").map(|t| revs_of(t));
    let pack_revs = recorded.clone().unwrap_or_else(|| now.legacy.clone());
    let changed: Vec<&SplitReader> = now
        .readers
        .iter()
        .filter(|r| pack_revs.get(&r.name).copied().unwrap_or(0) != r.rev)
        .collect();
    if changed.is_empty() {
        return SplitVerdict::Current;
    }
    let (uses, unknown) = match (rows.get("split-uses"), recorded.is_some()) {
        (Some(u), true) => (
            u.clone(),
            rows.get("split-unknown").cloned().unwrap_or_default(),
        ),
        _ => {
            let probed = backend.and_then(|b| b.split_probe(romfs, dlc, shader_map));
            let Some(text) = probed else {
                return SplitVerdict::Stale(format!(
                    "split before the split recorded its readers, and reader {} changed since",
                    changed
                        .iter()
                        .map(|r| r.name.as_str())
                        .collect::<Vec<_>>()
                        .join(", ")
                ));
            };
            let r: BTreeMap<String, String> = record_rows(&text).into_iter().collect();
            (
                r.get("split-uses").cloned().unwrap_or_default(),
                r.get("split-unknown").cloned().unwrap_or_default(),
            )
        }
    };
    let used: Vec<&str> = uses.split_whitespace().collect();
    for r in &changed {
        let was = pack_revs.get(&r.name).copied().unwrap_or(0);
        if used.contains(&r.name.as_str()) {
            return SplitVerdict::Stale(format!(
                "its game needs reader {}, which is at revision {} in this app ({was} when it was split)",
                r.name, r.rev
            ));
        }
        if let Some(k) = unknown
            .split_whitespace()
            .find(|k| claims_kind(&r.claims, k))
        {
            return SplitVerdict::Stale(format!(
                "reader {} (revision {} in this app, {was} when it was split) may read its files of kind {k}, which no reader read then",
                r.name, r.rev
            ));
        }
    }
    let revs: BTreeMap<&str, u32> = now
        .readers
        .iter()
        .map(|r| (r.name.as_str(), r.rev))
        .collect();
    SplitVerdict::Kept(vec![
        (
            "split-revs".into(),
            revs.iter()
                .map(|(n, r)| format!("{n}={r}"))
                .collect::<Vec<_>>()
                .join(" "),
        ),
        ("split-uses".into(), uses),
        ("split-unknown".into(), unknown),
    ])
}

/// `text` with the record rows replaced by `rows` (`sep`: a tab in `pack.txt`, a space in a marker)
fn with_record_rows(text: &str, rows: &[(String, String)], sep: char) -> String {
    let mut out: String = text
        .lines()
        .filter(|l| {
            !rows
                .iter()
                .any(|(k, _)| l.split_once(sep).is_some_and(|(x, _)| x == k))
        })
        .map(|l| format!("{l}\n"))
        .collect();
    for (k, v) in rows {
        out.push_str(&format!("{k}{sep}{v}\n"));
    }
    out
}

/// The record a finished split left in the work folder, as library rows (empty without one)
fn work_record_rows(work: &Path) -> Vec<(String, String)> {
    read_text(&crate::adapters::split_record_path(&work.join("tables")))
        .map(|t| record_rows(&t))
        .unwrap_or_default()
}

/// [`ShaderBackend::prepare_romfs`](crate::adapters::ShaderBackend::prepare_romfs) for the config's `romfs`, before stage 3 reads it (a DirectArchive image's
/// sidecar opened and registered: the split, the probe and the GL / Vulkan layer then read the game's bytes); what it did goes to the log. Nothing to do
/// without a backend or an image.
pub fn prepare_romfs(ctx: &Ctx) -> Result<()> {
    if let Some(line) = prepare_romfs_quiet(ctx)? {
        ctx.log(&format!("stage 3 shaders: {line}"));
    }
    Ok(())
}

fn prepare_romfs_quiet(ctx: &Ctx) -> Result<Option<String>> {
    let Some(backend) = ctx.adapters.shaders.as_deref() else {
        return Ok(None);
    };
    let romfs = Path::new(ctx.cfg.get_or("romfs", ""));
    if romfs.as_os_str().is_empty() || !romfs.is_file() {
        return Ok(None);
    }
    backend.prepare_romfs(romfs, &ctx.view())
}

/// [`prepare_romfs`] before a verdict may probe the RomFS (a library split before records existed), without a line on success (a verdict has no
/// side effects worth a log line): a refusal leaves the probe failing, which splits the game again, where stage 3's own [`prepare_romfs`] stops by name
fn prepare_romfs_for_verdict(ctx: &Ctx) {
    let _ = prepare_romfs_quiet(ctx);
}

/// `split_verdict` of the game's library (`pack.txt`), or None when there is none or it was not made on this device (an imported pack is never second-guessed)
fn pack_verdict(ctx: &Ctx, tid: &str, pack: &Path) -> Option<SplitVerdict> {
    let rows = pack_rows(&read_text(&pack.join("pack.txt")).ok()?);
    if !rows
        .get("made")
        .is_some_and(|m| m.starts_with("on this device"))
    {
        return None;
    }
    prepare_romfs_for_verdict(ctx);
    Some(split_verdict(
        ctx.adapters.shaders.as_deref(),
        &rows,
        &split_version(ctx),
        Path::new(ctx.cfg.get_or("romfs", "")),
        &aoc_images(ctx, tid),
        Some(&pack.join("shader_map.tsv")),
    ))
}

/// `split_verdict` of a no-shader marker's text
fn marker_verdict(ctx: &Ctx, tid: &str, text: &str) -> SplitVerdict {
    prepare_romfs_for_verdict(ctx);
    split_verdict(
        ctx.adapters.shaders.as_deref(),
        &marker_rows(text),
        &split_version(ctx),
        Path::new(ctx.cfg.get_or("romfs", "")),
        &aoc_images(ctx, tid),
        None,
    )
}

/// Whether an on-device pack disagrees with `shader_air_emit`: wanted and the pack was built as `.metal` or with an older AIR compiler fingerprint, or not wanted and the pack
/// holds AIR libraries (switching the experimental compiler off is how a player gets back to `.metal` libraries when an AIR one draws wrong: without this, the AIR pack stayed until a
/// manual rebuild). Imported Mac packs (`made` does not start with `"on this device"`) are never invalidated.
fn stale_air_emit(ctx: &Ctx, pack: &Path) -> Option<String> {
    let wanted = crate::shaderpack::air_emit_wanted(ctx);
    let rows = pack_rows(&read_text(&pack.join("pack.txt")).ok()?);
    if !rows
        .get("made")
        .is_some_and(|m| m.starts_with("on this device"))
    {
        return None;
    }
    // the same reading as the live translations' (`pack_air_emit`)
    let air = pack_air_emit(pack);
    if !wanted {
        return air.then(|| "built with the AIR compiler (.metallib), now off".into());
    }
    if !air {
        return Some("built without AIR (.metallib)".into());
    }
    if let Some(want_fp) = ctx
        .adapters
        .shaders
        .as_deref()
        .and_then(|s| s.air_compiler_fp())
        && rows.get("air_emit_fp").map(String::as_str) != Some(want_fp.as_str())
    {
        return Some(format!("AIR compiler updated ({want_fp})"));
    }
    None
}

/// `shaders_will_build`: whether stage 3 (`do_shaders`) would translate this game's shaders (no side effects on the app's data): it has no library of this host's chain yet, is not marked as
/// holding none, and its inputs are there. The pack judged is the one `build_shaders_with_mode` judges, after its first two steps: `recover_pack` (an `<id>.old` with no `<id>` is
/// put back) and `install_shader_packs` (a waiting tar of this id replaces the pack: judged from its skeleton, [`crate::shaderpack::pending_install_view`]).
/// `tests/contract_equivalence.rs` compares it with `do_shaders` over random states.
pub fn shaders_will_build(ctx: &Ctx) -> bool {
    let Some(tid) = ctx.title_id() else {
        return false;
    };
    let chain = ctx.cfg.get_or("shader_chain", "");
    if chain.is_empty()
        || ctx.cfg.get_or("shader_build", "1") == "0"
        || ctx
            .cfg
            .get_nonempty("shader_manifest")
            .map(|m| is_dir(Path::new(m)))
            .unwrap_or(false)
    {
        return false;
    }
    let pack = ctx.shader_packs.join(&tid);
    let none_marker = with_ext(&pack, ".none");
    let view = crate::shaderpack::pending_install_view(ctx, &tid);
    let pack = match &view {
        Some(v) => v.path().to_path_buf(),
        None => recovered_pack(&pack),
    };
    let dlc_sig = dlc_signature(&aoc_images(ctx, &tid));
    if is_file(&none_marker) {
        let t = read_text(&none_marker).unwrap_or_default();
        if !matches!(marker_verdict(ctx, &tid, &t), SplitVerdict::Stale(_))
            && (dlc_sig == "-" || t.contains(&format!("dlc {dlc_sig}\n")))
            && !crate::layers::none_marker_misses_layers(&t, &layer_version(ctx))
        // GL / Vulkan (crate::layers)
        {
            return false;
        }
    }
    // the build's three checks that set the whole pack aside (`set_aside_library` removes it, a GL / Vulkan layer library included) before it looks for a library
    let stale = matches!(pack_verdict(ctx, &tid, &pack), Some(SplitVerdict::Stale(_)))
        || stale_dlc(&pack, &dlc_sig).is_some()
        || stale_air_emit(ctx, &pack).is_some();
    if !stale && crate::layers::current(&pack, &layer_version(ctx)).is_some() {
        return false; // GL / Vulkan (crate::layers)
    }
    let have = list_names(&pack)
        .iter()
        .any(|n| *n == format!("b-{chain}.img") || *n == format!("b-{chain}"));
    if !stale && have && map_has_rows(&pack.join("shader_map.tsv")) && partial_pack(&pack).is_none()
    {
        return false;
    }
    crate::profile::table_dir(ctx, &tid).is_some()
        && Path::new(ctx.cfg.get_or("romfs", "")).exists()
        && Path::new(ctx.cfg.get_or("exe_dir", ""))
            .join("main")
            .exists()
}

fn with_ext(p: &Path, suffix: &str) -> PathBuf {
    let mut s = p.as_os_str().to_owned();
    s.push(suffix);
    PathBuf::from(s)
}

/// The game's profile the build reads, `work/profile/<tid>`: its game.tsv is copied there, so the pulling decision reads it there too (it used to read `work/profile`, which never
/// holds one: a profile turning pso_mtl4 on got no Metal 4 libraries)
fn work_profile(work: &Path, tid: &str) -> PathBuf {
    work.join("profile").join(tid)
}

/// `app_setting`: a row of `Documents/gameapp.settings.tsv` (the app's settings screen writes it), or `default`.
pub fn app_setting(ctx: &Ctx, key: &str) -> Option<String> {
    let text = read_text(&ctx.docs.app_settings()).ok()?;
    for line in text.lines() {
        if let Some((k, v)) = line.split_once('\t')
            && k.trim() == key
        {
            return Some(v.split('#').next().unwrap_or("").trim().to_string());
        }
    }
    None
}

/// The app's "Fast build" setting (`fast_build`, default off): when on, the build's worker threads keep the QoS of the thread that runs the chain instead of utility (`sys::qos`),
/// so the build is faster and hotter and the UI may lag. Timing only, never a result.
pub fn fast_build_setting(ctx: &Ctx) -> bool {
    matches!(
        app_setting(ctx, "fast_build")
            .unwrap_or_default()
            .to_lowercase()
            .as_str(),
        "1" | "on" | "yes" | "true"
    )
}

/// The app's "Gentle background build" setting (`build_gentle_bg`, default off): 1 worker at background QoS, pauses on serious heat.
pub fn gentle_build_setting(ctx: &Ctx) -> bool {
    matches!(
        app_setting(ctx, "build_gentle_bg")
            .unwrap_or_default()
            .to_lowercase()
            .as_str(),
        "1" | "on" | "yes" | "true"
    )
}

/// `shader_parallelism`: whether stage 3 finishes its shaders on several cores at once: on unless the player turned "Parallel shader preparation" off (`parallel_shaders 0`).
/// (The CPython build also needed a free-threaded runtime for this to mean anything; Rust threads always run in parallel.)
pub fn shader_parallelism(ctx: &Ctx) -> (bool, &'static str) {
    let on = !matches!(
        app_setting(ctx, "parallel_shaders")
            .unwrap_or_else(|| "1".into())
            .to_lowercase()
            .as_str(),
        "0" | "off" | "no" | "false"
    );
    if on {
        (true, "on")
    } else {
        (
            false,
            "off (the app setting \"Parallel shader preparation\")",
        )
    }
}

struct SplitLog<'a> {
    inner: &'a dyn Log,
    mem: &'a dyn MemSource,
    last: Mutex<Instant>,
}

impl Log for SplitLog<'_> {
    fn line(&self, line: &str) {
        self.inner.line(line);
        if let Some(rest) = line.strip_prefix("progress:") {
            // the decision is taken under the lock, the app's log is called outside it (a callback that logs back would deadlock)
            let due = {
                let mut last = self.last.lock().unwrap();
                if last.elapsed().as_secs() >= 15 {
                    *last = Instant::now();
                    true
                } else {
                    false
                }
            };
            if due {
                mem_line(&format!("reading {}", rest.trim()), self.inner, self.mem);
            }
        }
    }
}

/// `^\s*([\w .-]+): (\d+)/(\d+) shaders`: the translation's progress line.
pub fn parse_progress(line: &str) -> Option<(u64, u64)> {
    let t = line.trim_start();
    let (prefix, rest) = t.split_once(':')?;
    if prefix.is_empty()
        || !prefix
            .chars()
            .all(|c| c.is_alphanumeric() || matches!(c, '_' | ' ' | '.' | '-'))
    {
        return None;
    }
    let rest = rest.strip_prefix(' ')?;
    let (a, rest) = rest.split_once('/')?;
    let b: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
    if a.is_empty()
        || !a.chars().all(|c| c.is_ascii_digit())
        || b.is_empty()
        || !rest[b.len()..].starts_with(" shaders")
    {
        return None;
    }
    Some((a.parse().ok()?, b.parse().ok()?))
}

/// `build_shaders_on_device`: stage 3 on the phone: the game's shaders become a library THIS host takes, with no Mac (docs/GAME-APP.md §8.7). The result is installed as a shader pack,
/// `Documents/shaders/<id>/`, exactly where an imported pack goes. Skipped when this game already has a pack of the host's chain. Returns the pack folder, or `None` (nothing to build,
/// a stop, or a failure the log says: `build_shaders` tells the failure apart).
/// `b-<chain>.img`: the library of the host's chain
fn library_file(chain: &str) -> String {
    format!("b-{chain}.img")
}

/// `b-<chain>.img.digests`: the library's digests table (`ibuilder_shaderbuild::library::digests_path`), what lets a rebuild take its unchanged shaders from it (B6)
fn digests_file(chain: &str) -> String {
    format!("{}.digests", library_file(chain))
}

fn has_library_and_table(dir: &Path, chain: &str) -> bool {
    is_file(&dir.join(library_file(chain))) && is_file(&dir.join(digests_file(chain)))
}

/// B6: a stale pack goes, but its library of this chain (with its digests table) is moved into `<work>/prev` first. Returns its size when it was kept.
fn set_aside_library(pack: &Path, work: &Path, chain: &str) -> Option<u64> {
    let mut kept = None;
    if has_library_and_table(pack, chain) {
        let prev = work.join(PREV_LIBRARY);
        rmtree(&prev);
        let moved = fs::create_dir_all(&prev).is_ok()
            && [library_file(chain), digests_file(chain)]
                .iter()
                .all(|n| fs::rename(pack.join(n), prev.join(n)).is_ok());
        if moved {
            kept = fs::metadata(prev.join(library_file(chain)))
                .ok()
                .map(|m| m.len());
        } else {
            rmtree(&prev);
        }
    }
    rmtree(pack);
    kept
}

/// The file a fast-boot build leaves in its profile folder when it built a subset of the shader map (`ibuilder_shaderbuild::build`): `mode`, `built`, `total` rows. The pipeline reads
/// "partial" from it, and writes it to `pack.txt` as `partial 1` (+ `fast_boot_*`).
pub const FAST_BOOT_MARKER: &str = "fast_boot.tsv";

/// `(built, total)` when the pack's `pack.txt` says the library is a fast-boot PARTIAL one (`partial 1`)
pub fn partial_pack(pack: &Path) -> Option<(String, String)> {
    let rows = pack_rows(&read_text(&pack.join("pack.txt")).ok()?);
    if rows.get("partial").map(String::as_str) != Some("1") {
        return None;
    }
    let get = |k: &str| {
        rows.get(&format!("fast_boot_{k}"))
            .cloned()
            .unwrap_or_else(|| "?".to_string())
    };
    Some((get("built"), get("total")))
}

fn kept_aside(ctx: &Ctx, kept: Option<u64>) {
    if let Some(bytes) = kept {
        ctx.log(&format!("stage 3 shaders: its library ({}) is kept aside until the new one is built: the shaders that did not change are taken from it instead of translated", gib_text(bytes as f64)));
    }
}

/// B6: the previous library goes (the build is over, or will not run); the work folder too when nothing else is in it
fn drop_previous_library(work: &Path) {
    let prev = work.join(PREV_LIBRARY);
    if is_dir(&prev) {
        rmtree(&prev);
        if list_names(work).is_empty() {
            let _ = fs::remove_dir(work);
        }
    }
}

/// A finished build with a kept cache (`shader_cache_keep=1`): the work folder keeps the split only (`pkg/`, `tables/`, `split.ok`, `resume.json`: about half a GB for Ocarina) and the
/// `KEPT_SPLIT` marker; the build's own work (`out/`, `profile/`, `splitjobs/`, the previous library, the work folder's own cache) goes. The next build of the same inputs does not read the
/// game's shaders again (`ShaderResume::split_done`); a different game, DLC, split version, chain or profile table drops the folder as any stale one.
fn keep_split_only(ctx: &Ctx, work: &Path) {
    let keep = ["pkg", "tables", ShaderResume::OK, ShaderResume::FILE];
    if !keep.iter().all(|n| exists(&work.join(n))) {
        rmtree(work); // no whole split in it (a build whose split was not marked): nothing to keep
        return;
    }
    for name in list_names(work) {
        if !keep.contains(&name.as_str()) {
            remove_path(&work.join(name));
        }
    }
    match write_atomic(&work.join(KEPT_SPLIT), utc_now_iso().as_bytes()) {
        Ok(()) => ctx.log(&format!(
            "shader split: {} kept after the build ({}): the next build of the same game does not read its shaders again",
            work.display(),
            gib_text(folder_bytes(work) as f64)
        )),
        Err(e) => {
            ctx.log(&format!("shader split: could not be kept ({e})"));
            rmtree(work);
        }
    }
}

/// A work folder an earlier run left: anything in it but the previous library (B6), which a stale pack's removal puts there before any build starts
fn work_left_behind(work: &Path) -> bool {
    is_dir(work) && list_names(work).iter().any(|n| n != PREV_LIBRARY)
}

/// B6: hard links of the previous library (`src`: `<work>/prev`, or the pack in place when it is rebuilt) in `<out>/prev/`, where the build looks for it; a symlink where a hard link
/// cannot be made. Returns the library's size.
fn link_previous_library(src: &Path, out: &Path, chain: &str) -> Option<u64> {
    let dst = out.join(PREV_LIBRARY);
    rmtree(&dst);
    fs::create_dir_all(&dst).ok()?;
    for n in [library_file(chain), digests_file(chain)] {
        let (a, b) = (src.join(&n), dst.join(&n));
        if fs::hard_link(&a, &b).is_err() && std::os::unix::fs::symlink(&a, &b).is_err() {
            rmtree(&dst);
            return None;
        }
    }
    fs::metadata(src.join(library_file(chain)))
        .ok()
        .map(|m| m.len())
}

/// B6: the line about the previous library, from what the build left beside it (`PREV_REUSE`); `None` when the build did not get that far
fn previous_library_line(out: &Path) -> Option<String> {
    let text = read_text(&out.join(PREV_LIBRARY).join(PREV_REUSE)).ok()?;
    let rows: BTreeMap<&str, &str> = text.lines().filter_map(|l| l.split_once('\t')).collect();
    let state = rows.get("state").copied().unwrap_or("");
    if state != "used" {
        return Some(format!(
            "stage 3 shaders: the previous library was {state}: every shader is translated or restored from the shader cache"
        ));
    }
    Some(format!(
        "stage 3 shaders: {} of {} shaders taken from the previous library (unchanged since it was built; it held {})",
        rows.get("hits").copied().unwrap_or("0"),
        rows.get("looked").copied().unwrap_or("0"),
        rows.get("entries").copied().unwrap_or("0")
    ))
}

/// B2: the translator's and SPIRV-Cross's calls and the time spent in them, summed over the build's threads (inside the memory/thermal gate: a wait there is not counted)
#[derive(Default)]
struct ToolClock {
    xlate_calls: std::sync::atomic::AtomicU64,
    xlate_ns: std::sync::atomic::AtomicU64,
    cross_calls: std::sync::atomic::AtomicU64,
    cross_ns: std::sync::atomic::AtomicU64,
}

impl ToolClock {
    fn wrap(self: &Arc<Self>, tools: &ShaderTools) -> ShaderTools {
        let timed = |f: &crate::adapters::ToolFn, xlate: bool| -> crate::adapters::ToolFn {
            let (f, clock) = (f.clone(), self.clone());
            Arc::new(move |argv: &[String]| {
                let t = Instant::now();
                let r = f(argv);
                let ns = t.elapsed().as_nanos() as u64;
                let (calls, total) = if xlate {
                    (&clock.xlate_calls, &clock.xlate_ns)
                } else {
                    (&clock.cross_calls, &clock.cross_ns)
                };
                calls.fetch_add(1, Ordering::Relaxed);
                total.fetch_add(ns, Ordering::Relaxed);
                r
            })
        };
        let xlate_mem = tools.xlate_mem.as_ref().map(|f| {
            let (f, clock) = (f.clone(), self.clone());
            Arc::new(move |job: &str, codes: &[(&str, &[u8])]| {
                let t = Instant::now();
                let r = f(job, codes);
                clock.xlate_calls.fetch_add(1, Ordering::Relaxed);
                clock
                    .xlate_ns
                    .fetch_add(t.elapsed().as_nanos() as u64, Ordering::Relaxed);
                r
            }) as crate::adapters::XlateMemFn
        });
        let spirv_cross_mem = tools.spirv_cross_mem.as_ref().map(|f| {
            let (f, clock) = (f.clone(), self.clone());
            Arc::new(move |spv: &[u8], argv: &[String]| {
                let t = Instant::now();
                let r = f(spv, argv);
                clock.cross_calls.fetch_add(1, Ordering::Relaxed);
                clock
                    .cross_ns
                    .fetch_add(t.elapsed().as_nanos() as u64, Ordering::Relaxed);
                r
            }) as crate::adapters::SpvcMemFn
        });
        ShaderTools {
            xlate: timed(&tools.xlate, true),
            spirv_cross: timed(&tools.spirv_cross, false),
            glslang: tools.glslang.clone(), // GL games only: not counted in B2's two tool clocks
            xlate_mem,
            spirv_cross_mem,
        }
    }
}

/// B2: the process's user and system CPU seconds (`getrusage(RUSAGE_SELF)`: every thread, the in-process translator's too)
#[allow(unsafe_code)]
fn cpu_seconds() -> Option<(f64, f64)> {
    // SAFETY: `ru` is a zeroed rusage that getrusage fills; nothing else is read or written
    let ru = unsafe {
        let mut ru: libc::rusage = std::mem::zeroed();
        if libc::getrusage(libc::RUSAGE_SELF, &mut ru) != 0 {
            return None;
        }
        ru
    };
    let s = |t: libc::timeval| t.tv_sec as f64 + t.tv_usec as f64 / 1e6;
    Some((s(ru.ru_utime), s(ru.ru_stime)))
}

/// B6, the free-space gate: whether the previous library (`prev` bytes, 0 = none) stays, and the free space the gate counts (`have`, -1 = unknown). It stays when the build's `need` fits
/// beside it; else it goes, and its room counts as free, as it did when a stale pack was removed before the gate. Unknown free space keeps it (the gate is skipped then too).
fn previous_library_fits(have: i64, need: u64, prev: u64) -> (bool, i64) {
    if prev == 0 || have < 0 || (have as u64) >= need.saturating_add(prev) {
        (true, have)
    } else {
        (false, have.saturating_add(prev as i64))
    }
}

/// `"shader cache: hit 12, rebuilt 300"` (the build's summary line) -> (12, 300)
fn parse_cache_line(line: &str) -> Option<(u64, u64)> {
    let rest = line.strip_prefix("shader cache: hit ")?;
    let (h, r) = rest.split_once(", rebuilt ")?;
    Some((h.trim().parse().ok()?, r.trim().parse().ok()?))
}

/// `"air emit: 12 .metallib (...), 34 .metal fallback; top fallbacks: a=1, b=2"` -> `(12, 34, Some("a=1, b=2"))`
fn parse_air_emit_line(line: &str) -> Option<(u64, u64, Option<String>)> {
    let rest = line.strip_prefix("air emit: ")?;
    let (emitted_s, after_emitted) = rest.split_once(" .metallib")?;
    let emitted = emitted_s.trim().parse().ok()?;
    let after_comma = after_emitted.split_once("), ")?.1;
    let (fallback_s, tail) = after_comma.split_once(" .metal fallback")?;
    let fallback = fallback_s.trim().parse().ok()?;
    let top = tail
        .strip_prefix("; top fallbacks: ")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    Some((emitted, fallback, top))
}

pub fn build_shaders_on_device(ctx: &mut Ctx) -> Option<PathBuf> {
    build_shaders(ctx).ok().flatten()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ShaderBuildMode {
    Build,
    BootOnly,
}

fn has_playable_pack(ctx: &Ctx, pack: &Path, lib_names: &[String]) -> bool {
    crate::layers::current(pack, &layer_version(ctx)).is_some()
        || (list_names(pack).iter().any(|n| lib_names.contains(n))
            && map_has_rows(&pack.join("shader_map.tsv")))
}

/// Ensures a shader library is present for `boot_only`: if a playable pack of the host's chain (including a fast-boot partial pack, or a pack built under earlier split/DLC/AIR settings) is
/// already on disk, it is topped up and used directly without attempting a rebuild (the game's ExeFS is typically removed after build). Only when no playable pack exists does it fall back to
/// building one.
pub fn ensure_shaders_for_boot(ctx: &mut Ctx) -> Result<Option<PathBuf>> {
    build_shaders_with_mode(ctx, ShaderBuildMode::BootOnly)
}

/// `build_shaders_on_device`, with a failure told apart (review r3 §3.1): `Ok(Some(pack))` the library is there, `Ok(None)` there is nothing to build (no chain in the config, `shader_build=0`,
/// a game whose split finds no shader) or a stop ended the stage, `Err` the game was to get a library and has none (too little space, no backend, inputs missing, the split, the translation or
/// the install failed). The chain goes on after an `Err` too; it counts as a failed stage 3.
pub fn build_shaders(ctx: &mut Ctx) -> Result<Option<PathBuf>> {
    build_shaders_with_mode(ctx, ShaderBuildMode::Build)
}

fn build_shaders_with_mode(ctx: &mut Ctx, mode: ShaderBuildMode) -> Result<Option<PathBuf>> {
    let tid = ctx.title_id();
    let chain = ctx.cfg.get_or("shader_chain", "").to_string();
    let Some(tid) = tid.filter(|_| !chain.is_empty()) else {
        ctx.log("stage 3 shaders: no title id or no host chain in the config -- not built on this device");
        return Ok(None);
    };
    let pack = ctx.shader_packs.join(&tid);
    let work = with_ext_dir(&ctx.shader_packs, &format!("{tid}.work"));
    if let Some(what) = recover_pack(&pack) {
        ctx.log(&format!("stage 3 shaders: {what}"));
    }
    install_shader_packs(ctx); // an imported pack is used, never rebuilt and then overwritten
    let none_marker = with_ext(&pack, ".none");
    let dlc = aoc_images(ctx, &tid);
    let dlc_sig = dlc_signature(&dlc);
    let split_ver = split_version(ctx);
    let lib_names = [format!("b-{chain}.img"), format!("b-{chain}")];
    if mode == ShaderBuildMode::BootOnly {
        if is_file(&none_marker) {
            let t = read_text(&none_marker).unwrap_or_default();
            ctx.log(&format!(
                "stage 3 shaders: {tid} holds no shader this split reads ({}) -- not tried again",
                t.trim()
            ));
            drop_previous_library(&work);
            return Ok(None);
        }
        if has_playable_pack(ctx, &pack, &lib_names) {
            if let Some((built, total)) = partial_pack(&pack) {
                ctx.log(&format!(
                    "stage 3 shaders: Documents/shaders/{tid} holds a fast-boot partial library ({built} of {total} shaders) of chain {chain} -- using it for boot"
                ));
            } else if let Some(api) = crate::layers::current(&pack, &layer_version(ctx)) {
                ctx.log(&format!(
                    "stage 3 shaders: Documents/shaders/{tid} already holds its {api} layer library -- nothing to build"
                ));
            } else {
                ctx.log(&format!(
                    "stage 3 shaders: Documents/shaders/{tid} already holds a library of chain {chain} -- nothing to build"
                ));
            }
            top_up_pack(ctx, &tid, &pack);
            drop_previous_library(&work);
            return Ok(Some(pack));
        }
    }
    let can_rebuild = ctx.cfg.get_or("shader_build", "1") != "0";
    if can_rebuild && is_file(&none_marker) {
        let t = read_text(&none_marker).unwrap_or_default();
        match marker_verdict(ctx, &tid, &t) {
            SplitVerdict::Current => {}
            SplitVerdict::Kept(rows) => {
                ctx.log(&format!("stage 3 shaders: {tid} held no shader for an earlier split ({split_ver} now): no reader its files need changed since -- the marker is kept"));
                let _ = write_atomic(&none_marker, with_record_rows(&t, &rows, ' ').as_bytes());
            }
            SplitVerdict::Stale(why) => {
                ctx.log(&format!("stage 3 shaders: {tid} held no shader for another version of the shader split ({why}); this app's is {split_ver} -- split again"));
                let _ = fs::remove_file(&none_marker);
            }
        }
    }
    if can_rebuild && is_file(&none_marker) {
        let t = read_text(&none_marker).unwrap_or_default();
        if !t.contains(&format!("dlc {dlc_sig}\n")) && dlc_sig != "-" {
            ctx.log(&format!("stage 3 shaders: {tid} held no shader without its DLC; DLC {dlc_sig} is installed now -- split again"));
            let _ = fs::remove_file(&none_marker);
        }
    }
    if can_rebuild && is_file(&none_marker) {
        // GL / Vulkan (crate::layers): a marker written before this app could read the game's GLSL / SPIR-V
        let t = read_text(&none_marker).unwrap_or_default();
        if crate::layers::none_marker_misses_layers(&t, &layer_version(ctx)) {
            ctx.log(&format!("stage 3 shaders: {tid} held no NVN shader; this app also reads GL / Vulkan shaders -- split again"));
            let _ = fs::remove_file(&none_marker);
        }
    }
    if is_file(&none_marker) {
        let t = read_text(&none_marker).unwrap_or_default();
        ctx.log(&format!(
            "stage 3 shaders: {tid} holds no shader this split reads ({}) -- not tried again",
            t.trim()
        ));
        drop_previous_library(&work);
        return Ok(None);
    }
    if can_rebuild {
        match pack_verdict(ctx, &tid, &pack) {
            None | Some(SplitVerdict::Current) => {}
            Some(SplitVerdict::Kept(rows)) => {
                ctx.log(&format!("stage 3 shaders: Documents/shaders/{tid}: the readers of the shader split changed since it was split, none its game needs -- kept"));
                let txt = pack.join("pack.txt");
                let t = read_text(&txt).unwrap_or_default();
                if let Err(e) = write_atomic(&txt, with_record_rows(&t, &rows, '\t').as_bytes()) {
                    ctx.log(&format!(
                        "stage 3 shaders: could not update {}: {e} (looked at again next run)",
                        txt.display()
                    ));
                }
            }
            Some(SplitVerdict::Stale(why)) => {
                ctx.log(&format!(
                    "stage 3 shaders: Documents/shaders/{tid} was {why}: it may miss shaders this version finds -- built again"
                ));
                kept_aside(ctx, set_aside_library(&pack, &work, &chain));
            }
        }
        if let Some((had, want)) = stale_dlc(&pack, &dlc_sig) {
            ctx.log(&format!("stage 3 shaders: Documents/shaders/{tid} was split with DLC {had}, installed now {want}: split again so the DLC's own shaders are translated too"));
            kept_aside(ctx, set_aside_library(&pack, &work, &chain));
        }
        if let Some(why) = stale_air_emit(ctx, &pack) {
            let into = if crate::shaderpack::air_emit_wanted(ctx) {
                "into .metallib"
            } else {
                "as .metal"
            };
            ctx.log(&format!("stage 3 shaders: Documents/shaders/{tid} is stale for AIR ({why}): rebuilding {into}"));
            kept_aside(ctx, set_aside_library(&pack, &work, &chain));
        }
    }
    if let Some(api) = crate::layers::current(&pack, &layer_version(ctx)) {
        // GL / Vulkan (crate::layers)
        ctx.log(&format!("stage 3 shaders: Documents/shaders/{tid} already holds its {api} layer library -- nothing to build"));
        return Ok(Some(pack));
    }
    // a fast-boot PARTIAL library (`pack.txt` `partial 1`) is playable but not finished: this build completes it (the shaders it holds come from it and from the kept cache), unless the app
    // does not build on this device (`shader_build=0`), where there is nothing to complete it with
    let partial = partial_pack(&pack).filter(|_| can_rebuild);
    let complete_partial = partial.is_some();
    if let Some((built, total)) = &partial
        && list_names(&pack).iter().any(|n| lib_names.contains(n))
    {
        ctx.log(&format!("stage 3 shaders: Documents/shaders/{tid} holds a fast-boot PARTIAL library ({built} of {total} shaders, pack.txt partial 1): this build completes it, every shader of the game; those it holds are taken from it and from the cache"));
    }
    if !complete_partial
        && list_names(&pack).iter().any(|n| lib_names.contains(n))
        && map_has_rows(&pack.join("shader_map.tsv"))
    {
        ctx.log(&format!("stage 3 shaders: Documents/shaders/{tid} already holds a library of chain {chain} -- nothing to build"));
        write_stage(
            &ctx.docs,
            3,
            5,
            &format!("shaders: the library for {tid} is already here"),
            Some(&*ctx.log),
        );
        top_up_pack(ctx, &tid, &pack); // a pack built before the app carried the game's small input tables (pso_manifest.tsv, ...) gets them now
        drop_previous_library(&work);
        return Ok(Some(pack));
    }
    if ctx.cfg.get_or("shader_build", "1") == "0" {
        ctx.log("stage 3 shaders: shader_build=0 -- not built on this device");
        drop_previous_library(&work);
        return Ok(None);
    }
    // A library of another chain (an app update moved the chain: paches/engine) is one this host refuses; it goes before the build, which needs the space (a Grizzy library is ~2 GB).
    if is_dir(&pack) {
        for name in list_names(&pack) {
            if name.starts_with("b-") && !lib_names.contains(&name) && name != digests_file(&chain)
            {
                let path = pack.join(&name);
                let r = if is_dir(&path) {
                    fs::remove_dir_all(&path)
                } else {
                    fs::remove_file(&path)
                };
                match r {
                    Ok(()) => ctx.log(&format!(
                        "stage 3 shaders: {name} removed (chain {}, this host takes {chain})",
                        name[2..].split('.').next().unwrap_or("")
                    )),
                    Err(e) => ctx.log(&format!(
                        "stage 3 shaders: {name} could not be removed: {e}"
                    )),
                }
            }
        }
    }
    let romfs = PathBuf::from(ctx.cfg.get_or("romfs", ""));
    let main_nso = Path::new(ctx.cfg.get_or("exe_dir", "")).join("main");
    let derived = crate::profile::table_dir(ctx, &tid); // the derived table, or the engine's own for a registered game
    let mut missing: Vec<String> = [&romfs, &main_nso]
        .into_iter()
        .filter(|p| !p.exists())
        .map(|p| p.display().to_string())
        .collect();
    if derived.is_none() {
        missing.push(format!("a profile table for {tid}"));
    }
    if !missing.is_empty() {
        let mut why = format!(
            "cannot build on this device, missing {}",
            missing.join(", ")
        );
        if !main_nso.exists() {
            // an exported game (« sans les shaders »): it carries the rewritten modules, never the game's original ExeFS the translation reads, so it cannot build its library
            why.push_str(&format!(
                " (an exported game does not translate its shaders: put {tid}{SHADER_PACK_SUFFIX}, made by iBuilderNX, in this app's Documents)"
            ));
        }
        ctx.log(&format!("stage 3 shaders: [RED] {why}"));
        drop_previous_library(&work);
        return Err(PipelineError::failed(why));
    }
    let derived = derived.unwrap();
    rmtree(&with_ext(&pack, ".part")); // a pack an earlier run was killed while installing: never a valid one, and it holds a whole library's room
    let need = (ctx.cfg.int_or("shader_free_gib", 8).max(0) as u64).saturating_mul(1 << 30); // ~4.4 GB of work at the peak + the 2.2 GB library (Grizzy) + margin
    // Review r5 P7, decided (2026-11-22): the gate counts the "important usage" capacity, Apple's API for space a user-initiated task may count on (iOS purges for it on demand), and not the
    // strict `statvfs` value: on the owner's device statvfs said 24 GB where Settings said more than 100 GB, and the strict number would refuse builds that fit. Both are logged below. When
    // the important-usage value cannot be read, `free_bytes` falls back to the strict one (never to 0); when neither can be read it is -1 and the gate is skipped, as before.
    let have = crate::sys::free_bytes(ctx.docs.root());
    if let Some(imp) = crate::sys::free_bytes_important(ctx.docs.root()) {
        let gb = |b: i64| b as f64 / (1u64 << 30) as f64;
        ctx.log(&format!(
            "stage 3 shaders: free: {:.1} GB for important use, {:.1} GB without purgeable space",
            gb(imp),
            gb(crate::sys::free_bytes_strict(ctx.docs.root()).max(0))
        ));
    }
    // B6: the previous library kept aside is room the build would have had without it (the stale pack went before this gate until B6): it stays only when the build fits beside it
    let prev_bytes = fs::metadata(work.join(PREV_LIBRARY).join(library_file(&chain)))
        .map(|m| m.len())
        .unwrap_or(0);
    let (keep_prev, have) = previous_library_fits(have, need, prev_bytes);
    if !keep_prev {
        drop_previous_library(&work);
        ctx.log(&format!(
            "stage 3 shaders: the previous library ({}) is removed to make room: every shader is translated or restored from the shader cache",
            gib_text(prev_bytes as f64)
        ));
    }
    if have >= 0 && (have as u64) < need {
        let why = format!(
            "{:.1} GB free, the translation needs about {} GB",
            have as f64 / (1u64 << 30) as f64,
            need >> 30
        );
        ctx.log(&format!("stage 3 shaders: [RED] {why} -- free some space (Files app: old games, Documents/shaders/<id> of games you no longer play) and run again"));
        return Err(PipelineError::failed(why));
    }
    let (Some(backend), Some(tools)) = (ctx.adapters.shaders.clone(), ctx.adapters.tools.clone())
    else {
        let why = "no shader backend or no translator tools in this build";
        ctx.log(&format!(
            "stage 3 shaders: [RED] {why} -- not built on this device"
        ));
        drop_previous_library(&work);
        return Err(PipelineError::failed(why));
    };
    // the backend builds libraries of the chain it implements, and stamps them with it: a host of another chain would accept them by that stamp and read them wrong, so stage 3 stops
    // here, by name, before the split (the backend refuses such a build itself too)
    if let Some(own) = backend.shader_chain()
        && own != chain
    {
        let why = format!(
            "this app's stage 3 builds shader chain {own}, the host expects {chain}: a library built here would not be this host's"
        );
        ctx.log(&format!(
            "stage 3 shaders: [RED] {why} -- not built on this device (an app and a host of the same engine are needed)"
        ));
        drop_previous_library(&work);
        return Err(PipelineError::failed(why));
    }
    // a DirectArchive image (DMROMFS2) is read through its sidecar from here on (the split, the GL / Vulkan layer); one that cannot be stops stage 3 by name
    if let Err(e) = prepare_romfs(ctx) {
        ctx.log(&format!("stage 3 shaders: [RED] {e}"));
        drop_previous_library(&work);
        return Err(e);
    }
    ctx.thermal.set_log(ctx.log.clone());
    let gate = Arc::new(ShaderMemoryGate::new(
        ctx.mem.clone(),
        ctx.log.clone(),
        Some(ctx.thermal.clone()),
        ctx.clock.clone(),
    ));
    let clock = Arc::new(ToolClock::default());
    let gated = clock.wrap(&tools).gated(&gate); // timed inside the gate: what the tools took, not what the gate held them back
    let cpus = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4);
    let shader_jobs = ctx.cfg.int_or("shader_jobs", 0).clamp(0, 256); // a negative or absurd value is not a thread count
    let auto_jobs = if cfg!(target_os = "macos") {
        crate::sys::qos::perf_core_count().max(6).min(cpus)
    } else {
        cpus.clamp(2, 6)
    };
    let mut jobs = if shader_jobs != 0 {
        shader_jobs as usize
    } else {
        auto_jobs
    };
    let (parallel, why) = shader_parallelism(ctx);
    let mut build_jobs = jobs;
    if parallel && shader_jobs == 0 {
        build_jobs = auto_jobs; // an explicit shader_jobs in the config still wins
    } else if !parallel && shader_jobs == 0 {
        build_jobs = 1;
    }
    // A work folder left behind is a translation that never finished: the process ended under it (iOS ended the app at 938 of 21,990 shaders on 2026-11-18, a memory kill: no signal in the
    // chain log). This one takes no chance. What that run finished is kept (ShaderResume): the same inputs resume, anything partial is done again.
    let stopped_marker = work.join(STOPPED_BY_USER);
    let kept_marker = work.join(KEPT_SPLIT);
    let by_user = is_file(&stopped_marker);
    let kept_split = is_file(&kept_marker);
    let user_stopped = by_user || kept_split;
    let left_behind = work_left_behind(&work) && !user_stopped; // a build a person stopped is not one the OS ended
    // Speed-up B1 (2026-11-22): a resume after ONE kill keeps half its threads (at least 2), not 1: the kill is as often the background time or a crash as memory, the Rust build peaks
    // near 1.1 GB on 6 threads where 6.4 GB are free, and the memory gate below (shader_jobs_for_memory, ShaderMemoryGate) still lowers the count when memory is short. Killed twice in a
    // row it is 1 thread, as before. A person's stop resets the count.
    let killed_path = work.join(KILLED_RUNS);
    if user_stopped {
        let _ = fs::remove_file(&killed_path);
    }
    if left_behind {
        let killed = fs::read_to_string(&killed_path)
            .ok()
            .and_then(|t| t.trim().parse::<u32>().ok())
            .unwrap_or(0)
            + 1;
        let _ = write_atomic(&killed_path, killed.to_string().as_bytes());
        if shader_jobs == 0 {
            if killed >= 2 {
                build_jobs = 1;
                jobs = 1;
                ctx.log(&format!("stage 3 shaders: [ORANGE] the shader build of {tid} was ended {killed} times in a row before it finished (its work folder was still there): this one reads and translates on 1 thread, slower but within memory"));
            } else {
                build_jobs = (build_jobs / 2).max(2);
                jobs = jobs.min(2);
                ctx.log(&format!("stage 3 shaders: [ORANGE] the previous shader build of {tid} never finished (its work folder was still there): this one reads on {jobs} and translates on {build_jobs} threads, half the usual (ended again, the next one uses 1)"));
            }
        }
    }
    if ctx.thermal.gentle() && shader_jobs == 0 {
        ctx.log("stage 3 shaders: Gentle background build mode is on: 1 worker at background QoS (pauses when iPhone gets serious/hot)");
        jobs = 1;
        build_jobs = 1;
    } else if ctx.thermal.read().1 && shader_jobs == 0 {
        // Low performance mode: at most 2 at once
        if std::cmp::max(jobs, build_jobs) > 2 {
            ctx.log("stage 3 shaders: Low performance mode is on: at most 2 jobs at once");
        }
        jobs = jobs.min(2);
        build_jobs = build_jobs.min(2);
    }
    // Reading: a worker can hold a whole archive (South Park: iOS ended the app at 483 of 499 files, the big ones last, six at a time); translating: a few hundred MB each (Grizzy: ended at 938 of 21,990 shaders).
    jobs = shader_jobs_for_memory(jobs, &*ctx.mem, &*ctx.log, 900 * MIB, "reading");
    // Reading holds whole archives and their extracted shaders; on the phone one reader is
    // enough (MotoGP23 was still killed reading on two, 0.3.30). Translation keeps its own count.
    if !cfg!(target_os = "macos") && shader_jobs == 0 && jobs > 1 {
        ctx.log(&format!(
            "stage 3 shaders: reading on 1 thread instead of {jobs} (memory)"
        ));
        jobs = 1;
    }
    if !cfg!(target_os = "macos") && shader_jobs == 0 && build_jobs > 2 {
        build_jobs = 2;
    }
    build_jobs = shader_jobs_for_memory(
        build_jobs,
        &*ctx.mem,
        &*ctx.log,
        SHADER_PER_JOB,
        "translation",
    );
    ctx.log(&format!("stage 3 shaders: parallel shader preparation {why}; the build finishes shaders on {build_jobs} thread{} (Rust threads: no interpreter lock)", if build_jobs == 1 { "" } else { "s" }));
    release_memory("before-shaders", &*ctx.log, &*ctx.mem);
    // the readers' revisions too: a work folder an older build left is not resumed by one whose readers changed (its memoised jobs would mix two splits)
    let split_ident = match ctx
        .adapters
        .shaders
        .as_ref()
        .and_then(|b| b.split_revisions())
    {
        Some(r) => {
            let mut v = split_ver.clone();
            for x in &r.readers {
                v.push_str(&format!(" {}={}", x.name, x.rev));
            }
            v
        }
        None => split_ver.clone(),
    };
    let sig = shader_work_signature(
        &split_ident,
        &tid,
        &chain,
        &dlc,
        &romfs,
        &main_nso,
        Some(&derived),
    );
    let mut resume = ShaderResume::new(&work, &sig);
    let resumed = resume.open();
    if by_user {
        let _ = fs::remove_file(&stopped_marker);
        ctx.log(&format!(
            "stage 3 shaders: the earlier run was stopped by the user: its work {}",
            if resumed { "is continued at full speed (nothing in it was lost: what it finished is not done again)" } else { "is dropped: the game, its DLC or this app changed since" }
        ));
    }
    if kept_split {
        let _ = fs::remove_file(&kept_marker);
        ctx.log(&format!(
            "stage 3 shaders: the earlier build kept its split (shader_cache_keep=1): {}",
            if resumed {
                "the same game, DLC and chain, so the shaders are not read again"
            } else {
                "the game, its DLC or this app changed since, so it is dropped"
            }
        ));
    }
    if left_behind {
        ctx.log(&format!(
            "stage 3 shaders: the earlier run's work {}",
            if resumed {
                "is kept: the same game, DLC and chain, so what it finished is not done again"
            } else {
                "is dropped: the game, its DLC or this app changed since"
            }
        ));
    }
    if ctx.cancelled() {
        keep_work_for_stop(ctx, &work, "before the game's shaders were read");
        return Err(PipelineError::Cancelled);
    }
    ctx.stats.clear();
    ctx.stats.set_int("resumed", resumed as i64);
    ctx.stats.set_int("read_jobs", jobs as i64);
    if let Some(l) = crate::sys::qos::log_line(3) {
        ctx.log(&l);
    }
    ctx.stats.set_int("jobs", build_jobs as i64);
    let t0 = Instant::now();
    write_stage(
        &ctx.docs,
        3,
        5,
        &format!(
            "shaders: reading the game's shaders ({tid}{})",
            if dlc.is_empty() {
                String::new()
            } else {
                format!(" and {} DLC", dlc.len())
            }
        ),
        Some(&*ctx.log),
    );
    if !dlc.is_empty() {
        ctx.log(&format!("stage 3 shaders: the DLC is read with the game ({dlc_sig}): its own shaders get a translation too"));
    }
    let n: usize;
    {
        let log_arc = ctx.log.clone();
        let mem_arc = ctx.mem.clone();
        let split_log = SplitLog {
            inner: &*log_arc,
            mem: &*mem_arc,
            last: Mutex::new(Instant::now()),
        };
        let done = if resumed { resume.split_done() } else { None };
        if let Some(d) = done {
            ctx.log(&format!("stage 3 shaders: the split of the earlier run is complete ({d} shaders): not read again"));
            ctx.stats.set_int("split_reused", 1);
            n = d;
        } else {
            let (pkg, tables, memo) = (work.join("pkg"), work.join("tables"), resume.jobs_dir());
            let make_req = |oodle: Option<crate::adapters::OodleDecodeFn>| SplitRequest {
                romfs: &romfs,
                main_nso: &main_nso,
                pkg_dir: &pkg,
                tables_dir: &tables,
                profile_dir: derived.parent().unwrap_or(Path::new("")),
                game_id: &tid,
                dlc: &dlc,
                jobs,
                memo_dir: &memo,
                gate: &gate,
                oodle,
            };
            let first = backend.split(&make_req(None), &split_log);
            let final_res = match first {
                Err(e) if is_oodle_split_err(&e) && ctx.adapters.oodle.is_some() => {
                    let provider = ctx.adapters.oodle.clone().unwrap();
                    ctx.log("stage 3 shaders: Oodle-compressed shaders detected — opening game's own Oodle decoder");
                    let modules_csv = ctx.cfg.modules().join(" ");
                    let session_res: Result<Box<dyn crate::adapters::OodleSession>> = if provider
                        .needs_framework()
                    {
                        // G-5.1: assemble and sign without stamping gameapp.framework yet — stage 3 has not finished
                        match crate::assemble::do_assemble_unstamped(ctx) {
                            Ok((fw, flat)) => {
                                ctx.preassembled = Some((fw.clone(), flat.clone()));
                                // the pre-assembly wrote stage 4's lines (assembling, signing): the reading through the game's decoder that follows is stage 3's, and
                                // the screen stayed on « étape 4 » for all of it (Hogwarts Legacy: minutes) until the translation wrote its own line
                                write_stage(
                                    &ctx.docs,
                                    3,
                                    5,
                                    &format!(
                                        "shaders: reading the game's shaders through its Oodle decoder ({tid})"
                                    ),
                                    Some(&*ctx.log),
                                );
                                if ctx.export_only {
                                    Err(PipelineError::failed(
                                        "Oodle-compressed shaders require a signing certificate (.p12) in this app to load the game's decoder on iOS",
                                    ))
                                } else {
                                    provider.open(&fw, &flat, &modules_csv, &*ctx.log)
                                }
                            }
                            Err(ae) => Err(ae),
                        }
                    } else {
                        let flat = Path::new(ctx.cfg.get_or("extract_out", "")).join("flat");
                        let patched = crate::rewrite::patched_dir(ctx);
                        let modules = ctx.cfg.modules();
                        crate::assemble::make_flat(&patched, &flat, &modules)
                            .and_then(|_| provider.open(&flat, &flat, &modules_csv, &*ctx.log))
                    };
                    match session_res {
                        Ok(session) => {
                            let res =
                                backend.split(&make_req(Some(session.decode_fn())), &split_log);
                            drop(session);
                            res
                        }
                        Err(se) => Err(se),
                    }
                }
                other => other,
            };
            match final_res {
                Ok(r) => {
                    if r.jobs_reused > 0 {
                        ctx.log(&format!("stage 3 shaders: {} split job(s) came from the earlier run, {} ran now", r.jobs_reused, r.jobs_ran));
                    }
                    ctx.stats.set_int("split_jobs_reused", r.jobs_reused as i64);
                    if r.shaders > 0 {
                        resume.mark_split(r.shaders);
                    }
                    n = r.shaders;
                }
                Err(e) => {
                    if ctx.cancelled() || is_cancelled_err(&e) {
                        ctx.log(&format!("stage 3 shaders: the split ended early ({e})"));
                        keep_work_for_stop(
                            ctx,
                            &work,
                            "during the split (the jobs it finished are in splitjobs/)",
                        );
                        return Err(PipelineError::Cancelled);
                    }
                    ctx.log(&format!("stage 3 shaders: [RED] the split failed: {e}"));
                    rmtree(&work);
                    return Err(PipelineError::failed(format!("the split failed: {e}")));
                }
            }
        }
    }
    ctx.stats.set_float("split_s", t0.elapsed().as_secs_f64());
    ctx.stats.set_int("shaders", n as i64);
    release_memory("after-split", &*ctx.log, &*ctx.mem); // the split's buffers go back before the translation starts
    ctx.log(&format!(
        "stage 3 shaders: {n} shaders found in {:.0} s",
        t0.elapsed().as_secs_f64()
    ));
    let record = work_record_rows(&work); // which readers the game needed (the split's record): kept with the library or the marker
    if n == 0 {
        // GL / Vulkan (crate::layers): a game that draws through the host's GL or Vulkan layer compiles GLSL / SPIR-V at run time; its layer library is made instead
        if let Some(p) = crate::layers::try_layers(
            ctx, &backend, &gated, &tid, &chain, &romfs, &main_nso, &dlc, &dlc_sig, &split_ver,
            &record, &work, build_jobs, &pack,
        ) {
            rmtree(&work);
            return Ok(Some(p));
        }
        ctx.log("stage 3 shaders: the game ships no shader this split reads (it may compile them at run time: a Mac capture is needed for such a game) -- nothing built");
        rmtree(&work); // the previous library with it
        let mut marker = format!(
            "the split found 0 shaders in RomFS.img and main\ndlc {dlc_sig}\nsplit {}\n",
            split_version(ctx)
        );
        for (k, v) in &record {
            marker.push_str(&format!("{k} {v}\n"));
        }
        marker.push_str(&crate::layers::none_line(&layer_version(ctx))); // GL / Vulkan (crate::layers): which layer version tried too
        if let Err(e) = write_atomic(&none_marker, marker.as_bytes()) {
            ctx.log(&format!(
                "stage 3 shaders: could not write {}: {e} (the next run splits again)",
                none_marker.display()
            ));
        }
        return Ok(None);
    }
    if ctx.cancelled() {
        keep_work_for_stop(ctx, &work, "after the split, before the translation");
        return Err(PipelineError::Cancelled);
    }
    rmtree(&work.join("profile")); // made again from the tables: a resumed run finds the last one's
    rmtree(&work.join("out")); // nothing in it is kept: the build's own work and image
    let prof = work_profile(&work, &tid);
    if let Err(e) = fs::create_dir_all(&prof) {
        ctx.log(&format!(
            "stage 3 shaders: [RED] the translation failed: {e}"
        ));
        rmtree(&work);
        return Err(PipelineError::failed(format!(
            "the translation failed: {e}"
        )));
    }
    for name in list_names(&derived) {
        // the table only (a registered game's folder in the bundle holds just game.tsv)
        if is_file(&derived.join(&name)) {
            let _ = fs::copy(derived.join(&name), prof.join(&name));
        }
    }
    for t in SHADER_TABLES {
        let src = work.join("tables").join(t);
        if is_file(&src) {
            let _ = fs::copy(&src, prof.join(t));
        }
    }
    write_stage(
        &ctx.docs,
        3,
        5,
        &format!("shaders: translating for this iPhone (0/{n} shaders)"),
        Some(&*ctx.log),
    );
    let out = work.join("out");
    let pulling = shader_pulling_wanted(&prof, &ctx.cfg);
    ctx.log(&format!(
        "stage 3 shaders: pulling libraries (Metal 4 pipelines) {}",
        if pulling { "built (the profile turns pso_mtl4 on)" } else { "skipped (pso_mtl4 off and the app has no Metal 4 switch: about a quarter of the image and of the build)" }
    ));
    let t_build = Instant::now();
    // B6: the previous library where the build looks for it: the one kept aside, or the pack in place that this build replaces
    let prev_src = [work.join(PREV_LIBRARY), pack.clone()]
        .into_iter()
        .find(|d| has_library_and_table(d, &chain));
    if let Some(bytes) = prev_src
        .as_ref()
        .and_then(|src| link_previous_library(src, &out, &chain))
    {
        ctx.log(&format!("stage 3 shaders: the previous library of chain {chain} ({}) stays until the new one is in place: the shaders that did not change are taken from it", gib_text(bytes as f64)));
    }
    // `shader_cache_keep` / `shader_tool_memo`: this build's entries are written packed and touched when they hit, and the tool memo is on (shaderpack.rs, "the kept translation cache")
    set_cache_keep(cache_keep_effective(ctx));
    set_tool_memo(tool_memo_wanted(ctx));
    // fast boot: the partial build keeps the cache and the split (`cache_keep_effective`), and the build that finds its partial pack completes it: every shader, fast boot off
    let fast_boot = if complete_partial {
        0
    } else {
        crate::shaderpack::fast_boot_wanted(ctx)
    };
    crate::shaderpack::set_complete_partial(complete_partial);
    crate::shaderpack::set_fast_boot_mode(fast_boot);
    if fast_boot != 0 && !crate::shaderpack::cache_keep_wanted(ctx) {
        ctx.log("stage 3 shaders: fast boot builds a partial library first: the translation cache and the split are kept (as shader_cache_keep=1 does) so that the next build completes it");
    }
    crate::shaderpack::set_msl_minify(crate::shaderpack::msl_minify_wanted(ctx));
    crate::shaderpack::set_lib_dedup(crate::shaderpack::lib_dedup_wanted(ctx));
    crate::shaderpack::set_single_file_cas(crate::shaderpack::single_file_cas_wanted(ctx));
    // AIR or .metal: passed to the build explicitly (`BuildRequest::air_emit`) and recorded in pack.txt from the same value, which the live translations of a play follow (`learn_shaders`)
    let air_emit = crate::shaderpack::air_emit_wanted(ctx);
    crate::shaderpack::set_lazy_variants(crate::shaderpack::lazy_variants_wanted(ctx));
    crate::shaderpack::set_pipelined_prep(crate::shaderpack::pipelined_prep_wanted(ctx));
    crate::shaderpack::set_fp16_fast(crate::shaderpack::fp16_fast_wanted(ctx));
    crate::shaderpack::set_pack_limit(cache_limit_bytes(ctx));
    let cas = shader_cache_folder(ctx, &chain, resumed).unwrap_or_else(|| {
        // no shared cache: the build's own, kept in the work folder, which is what a resumed run restores from
        let c = work.join("cas");
        let _ = fs::create_dir_all(&c);
        c
    });
    let cache_line: Mutex<Option<(u64, u64)>> = Mutex::new(None);
    let air_emit_summary: Mutex<Option<(u64, u64, Option<String>)>> = Mutex::new(None);
    let cpu0 = cpu_seconds();
    let t_wall = Instant::now();
    let img = {
        let last_mem = Mutex::new(Instant::now() - std::time::Duration::from_secs(60));
        let docs = ctx.docs.clone();
        let (log, mem) = (ctx.log.clone(), ctx.mem.clone());
        // the shader count in gameapp.stage: at most once a second (the app reads it once a second), the last count always (review r4 §6.3)
        let mut stage = crate::stage::StageThrottle::new(std::time::Duration::from_secs(1));
        let mut progress = |line: &str| {
            log.line(line);
            if let Some(c) = parse_cache_line(line) {
                *cache_line.lock().unwrap() = Some(c);
            }
            if let Some(a) = parse_air_emit_line(line) {
                *air_emit_summary.lock().unwrap() = Some(a);
            }
            if let Some((done, total)) = parse_progress(line) {
                stage.offer(
                    &docs,
                    3,
                    5,
                    format!("shaders: translating for this iPhone ({done}/{total} shaders)"),
                    done >= total,
                    Instant::now(),
                );
                let mut lm = last_mem.lock().unwrap();
                if lm.elapsed().as_secs() >= 15 {
                    // the memory as the translation goes: what a killed run leaves to read
                    *lm = Instant::now();
                    mem_line(&format!("shaders {done}/{total}"), &*log, &*mem);
                }
            }
        };
        let req = BuildRequest {
            pkg_dir: &work.join("pkg"),
            profile_dir: &work.join("profile"),
            game_id: &tid,
            out_dir: &out,
            chain: &chain,
            jobs: build_jobs,
            tables: ctx.cfg.get_or("shader_tables", "1") != "0",
            pulling,
            cas: &cas,
            tools: &gated,
            air_emit,
        };
        let built = backend.build(&req, &mut progress);
        stage.flush(&docs); // a count held back by the throttle: the last one lands, whatever the build's end
        built
    };
    // B2: where the build's time went, on the phone (the build's own report stays in the backend: the adapter hands back the image only)
    let wall = t_wall.elapsed().as_secs_f64();
    let ns = |a: &std::sync::atomic::AtomicU64| a.load(Ordering::Relaxed) as f64 / 1e9;
    let n_of = |a: &std::sync::atomic::AtomicU64| a.load(Ordering::Relaxed);
    let cache_text = match *cache_line.lock().unwrap() {
        Some((h, r)) => format!("; shader cache hit {h}, rebuilt {r}"),
        None => String::new(),
    };
    ctx.log(&format!(
        "stage 3 shaders: build {wall:.0} s: translator {:.0} s in {} calls, SPIRV-Cross {:.0} s in {} calls (summed over threads){cache_text}",
        ns(&clock.xlate_ns),
        n_of(&clock.xlate_calls),
        ns(&clock.cross_ns),
        n_of(&clock.cross_calls)
    ));
    let air_summary = air_emit_summary.lock().unwrap().clone();
    if let Some((emitted, fallback, top)) = &air_summary {
        let top_s = top
            .as_deref()
            .map(|t| format!("; top fallbacks: {t}"))
            .unwrap_or_default();
        ctx.log(&format!(
            "stage 3 shaders: air emit: {emitted} .metallib, {fallback} .metal fallback{top_s}"
        ));
    }
    if let (Some((u0, s0)), Some((u1, s1))) = (cpu0, cpu_seconds()) {
        let (u, s) = (u1 - u0, s1 - s0);
        ctx.log(&format!(
            "stage 3 shaders: CPU {u:.0} s user + {s:.0} s system in {wall:.0} s: {:.1} cores busy on average ({build_jobs} build threads)",
            if wall > 0.0 { (u + s) / wall } else { 0.0 }
        ));
    }
    if prev_src.is_some()
        && let Some(l) = previous_library_line(&out)
    {
        ctx.log(&l);
    }
    // this chain's cache folder inside the cache, and its size: measured once with the whole cache's for the line below, and said again when it is removed after the build (nothing
    // writes into the cache in between: it walked the 22,000-43,000 files twice; review r4 §6.3)
    let chain_cache = cas.join(crate::shaderpack::shader_cache_name(&chain));
    let keep_cache = cache_keep_effective(ctx);
    let chain_cache_bytes: u64;
    let img = match img {
        Ok(i) => {
            if keep_cache {
                let (total, in_chain) = cache_sizes(&cas, &chain_cache);
                chain_cache_bytes = in_chain;
                ctx.log(&format!(
                    "shader cache: {}, {} after this build",
                    cas.display(),
                    gib_text(total as f64)
                ));
            } else {
                chain_cache_bytes = 0;
            }
            i
        }
        Err(e) => {
            if ctx.cancelled() || is_cancelled_err(&e) {
                // the finished shaders are whole in the cache (each is renamed into place when it is done): the next build restores them
                keep_work_for_stop(
                    ctx,
                    &work,
                    &format!(
                        "during the translation ({e}); what finished is in the shader cache {}",
                        cas.display()
                    ),
                );
                return Err(PipelineError::Cancelled);
            }
            ctx.log(&format!(
                "stage 3 shaders: [RED] the translation failed: {e}"
            ));
            rmtree(&work);
            return Err(PipelineError::failed(format!(
                "the translation failed: {e}"
            )));
        }
    };
    crate::sys::mem::collect_shader_bridge_gc();
    release_memory("after-build", &*ctx.log, &*ctx.mem); // the translation's buffers go back before the pack is installed and the framework assembled
    ctx.stats
        .set_float("translate_s", t_build.elapsed().as_secs_f64());
    ctx.stats.set_float("cooldown_s", ctx.thermal.paused_s());
    ctx.stats
        .set_int("peak_mib", (ctx.mem.mem().peak / MIB) as i64);
    // The pack folder: the library, and the tables the host reads BESIDE the shader map (c1_full and cb_extent come out of the build's own profile copy).
    let tmp = with_ext(&pack, ".part");
    rmtree(&tmp);
    let assemble = || -> std::io::Result<()> {
        fs::create_dir_all(&tmp)?;
        fs::rename(&img, tmp.join(img.file_name().unwrap_or_default()))?;
        // B6: the library's digests table goes with it (a library without one is still whole: its rebuild translates every shader)
        let table = img.with_file_name(format!(
            "{}.digests",
            img.file_name().unwrap_or_default().to_string_lossy()
        ));
        if is_file(&table) {
            let _ = fs::rename(&table, tmp.join(table.file_name().unwrap_or_default()));
        }
        for name in list_names(&prof) {
            // and the gzipped seed list (v1.5.3 ships it so for 326 of 327 games): the host reads it before pso_manifest.tsv, beside the shader map
            if name.ends_with(".tsv") || name == crate::seedlist::SEED_GZ {
                fs::copy(prof.join(&name), tmp.join(&name))?;
            }
        }
        let built = out.join("_work").join("profile").join(&tid);
        for name in ["c1_full.tsv", "cb_extent.tsv"] {
            if is_file(&built.join(name)) {
                fs::copy(built.join(name), tmp.join(name))?;
            }
        }
        // partial: what the BUILD says (its `fast_boot.tsv`, written when it kept a subset of the map), not a guess from the sizes of two maps
        let fast_boot_rows = read_text(&built.join(FAST_BOOT_MARKER))
            .ok()
            .map(|t| pack_rows(&t));
        let is_partial = fast_boot_rows.is_some();
        if is_partial && is_file(&built.join("shader_map.tsv")) {
            fs::copy(built.join("shader_map.tsv"), tmp.join("shader_map.tsv"))?;
        }
        let mut txt = format!(
            "game\t{tid}\nchain\t{chain}\nmade\ton this device, {}\nshaders\t{n}\nsplit\t{split_ver}\ndlc\t{dlc_sig}\n",
            utc_now_iso()
        );
        if let Some(rows) = &fast_boot_rows {
            txt.push_str("partial\t1\n");
            for k in ["mode", "built", "total"] {
                if let Some(v) = rows.get(k) {
                    txt.push_str(&format!("fast_boot_{k}\t{v}\n"));
                }
            }
        }
        // what else shaped the library's bytes (all off by default): recorded so that the pack says how it was made
        for (row, on) in [
            ("msl_minify", crate::shaderpack::msl_minify()),
            ("lib_dedup", crate::shaderpack::lib_dedup()),
            ("single_file_cas", crate::shaderpack::single_file_cas()),
            ("air_emit", air_emit),
        ] {
            if on {
                txt.push_str(&format!("{row}\t1\n"));
            }
        }
        if air_emit
            && let Some(fp) = ctx
                .adapters
                .shaders
                .as_deref()
                .and_then(|s| s.air_compiler_fp())
        {
            txt.push_str(&format!("air_emit_fp\t{fp}\n"));
        }
        if let Some((emitted, fallback, top)) = &air_summary {
            txt.push_str(&format!(
                "air_emitted\t{emitted}\nair_fallback\t{fallback}\n"
            ));
            if let Some(t) = top {
                txt.push_str(&format!("air_fallback_top\t{t}\n"));
            }
        }
        for (k, v) in &record {
            txt.push_str(&format!("{k}\t{v}\n"));
        }
        // speed-up B9: the translator option the library was made with, so the live translations of a play match it whatever the setting says by then (`learn_shaders`)
        txt.push_str(&format!(
            "xlate_optimized\t{}\n",
            crate::sys::qos::xlate_optimized() as u8
        ));
        fs::write(tmp.join("pack.txt"), txt)?;
        if air_emit {
            // every reason a shader stayed `.metal` (the build's `air_fallback.tsv`): what the app's AIR report sends. A build that
            // translated nothing (all from the cache) counted nothing: the previous pack's file still says it
            let fresh = out.join(AIR_FALLBACK_TSV);
            let counted_nothing =
                read_text(&fresh).is_ok_and(|t| t.contains("\n# translated\t0\n"));
            let from = if counted_nothing && is_file(&pack.join(AIR_FALLBACK_TSV)) {
                pack.join(AIR_FALLBACK_TSV)
            } else {
                fresh
            };
            if is_file(&from) {
                let _ = fs::copy(&from, tmp.join(AIR_FALLBACK_TSV));
            }
        }
        install_pack(&tmp, &pack)
    };
    if let Err(e) = assemble() {
        rmtree(&tmp); // the half-made pack (a whole library: ~2.2 GB for Grizzy) is of no use; the old one, if any, is still in its place (install_pack)
        drop_previous_library(&work);
        ctx.log(&format!(
            "stage 3 shaders: [RED] the pack could not be installed: {e}"
        ));
        return Err(PipelineError::failed(format!(
            "the pack could not be installed: {e}"
        )));
    }
    if cache_keep_effective(ctx) {
        keep_split_only(ctx, &work);
    } else {
        rmtree(&work);
    }
    // The pack takes every .tsv of the game's derived folder; a registered game whose derived folder holds only game.tsv (after the heap check, which copies just that file) still gets the
    // small input tables the bundle carries for it
    top_up_pack(ctx, &tid, &pack);
    // The cache served this build (and would serve a resumed one); a FINISHED build has no use for it, and it is one small file per shader: 22,000 for Grizzy, 30,000 for Mario Kart 8, 43,000 for
    // Ocarina of Time, all under Documents. The app walks Documents to show its sizes and to draw its screens (device log, 2026-11-19: "launch: view built in" went from 173 ms to 2-3 s once two
    // games were built), so every walk of the phone's folders paid for them. `shader_cache_keep=1` keeps it (another game on the same chain would restore shared shaders from it).
    if !cache_keep_effective(ctx) {
        // the single-file cache (`shader_single_file_cas`) is the same cache: it goes too when the cache is not kept
        for ext in ["pack", "idx", "pack.tmp"] {
            let _ = fs::remove_file(cas.join(format!("cas-{chain}.{ext}")));
        }
        let dir = chain_cache;
        if dir.is_dir() {
            rmtree(&dir);
            if chain_cache_bytes > 0 {
                ctx.log(&format!("shader cache: {} removed after the build ({} freed, many small files): shader_cache_keep=1 keeps it", dir.display(), gib_text(chain_cache_bytes as f64)));
            } else {
                ctx.log(&format!(
                    "shader cache: {} removed after the build: shader_cache_keep=1 keeps it",
                    dir.display()
                ));
            }
        }
    } else {
        // kept: packed entries, bounded by `shader_cache_gib` (4 by default for a kept cache) with the least recently used entries going first
        let st = prune_lru(&chain_cache, cache_limit_bytes(ctx));
        let pack_cas_bytes = fs::metadata(cas.join(format!("cas-{chain}.pack")))
            .map(|m| m.len())
            .unwrap_or(0);
        let kept_bytes = (st.bytes - st.removed_bytes) + pack_cas_bytes;
        ctx.log(&format!(
            "shader cache: {} kept after the build ({} files, {} on the drive{}); shader_cache_gib bounds it",
            chain_cache.display(),
            st.files - st.removed_files,
            gib_text(kept_bytes as f64),
            if st.removed_files > 0 {
                format!(", the {} least recently used entries ({}) were removed", st.removed_files, gib_text(st.removed_bytes as f64))
            } else {
                String::new()
            }
        ));
    }
    let kind_desc = if air_emit {
        match &air_summary {
            Some((emitted, fallback, _)) if *fallback == 0 => {
                format!("AIR .metallib ({emitted} precompiled)")
            }
            Some((emitted, fallback, _)) => {
                format!("AIR .metallib ({emitted} precompiled, {fallback} .metal fallback)")
            }
            None => "AIR .metallib".to_string(),
        }
    } else {
        "Metal source: the host compiles each library at its first use".to_string()
    };
    ctx.log(&format!(
        "stage 3 shaders: Documents/shaders/{tid} built on this device in {:.0} s ({n} shaders, {kind_desc})",
        t0.elapsed().as_secs_f64()
    ));
    Ok(Some(pack))
}

/// Put the finished pack `tmp` (`<id>.part`) in the place of `pack`. The old pack is moved aside (`<id>.old`) first and removed only once the new one is in its place: a rename that fails
/// puts it back, so a failed install never costs the library the game had (review r3 §4.6). An `<id>.old` with no `<id>` beside it is the ONLY copy of the previous library (a kill between
/// the two renames of an earlier install that `recover_pack` could not put back): it is never removed before the new pack is in place (review r4 §4.1).
pub(crate) fn install_pack(tmp: &Path, pack: &Path) -> std::io::Result<()> {
    let old = with_ext(pack, ".old");
    if exists(pack) {
        // beside a pack in place, an `.old` is an earlier generation (an install that finished but for its last removal): the pack in place is the copy that counts
        remove_path(&old);
        fs::rename(pack, &old)?;
    }
    if let Err(e) = fs::rename(tmp, pack) {
        if exists(&old) && !exists(pack) {
            let _ = fs::rename(&old, pack);
        }
        return Err(e);
    }
    remove_path(&old);
    Ok(())
}

/// The folder that is `pack` once `recover_pack` has run (read-only): `<id>.old` when it is there and `<id>` is not, else `pack`.
fn recovered_pack(pack: &Path) -> PathBuf {
    let old = with_ext(pack, ".old");
    if exists(&old) && !exists(pack) {
        old
    } else {
        pack.to_path_buf()
    }
}

/// What an install that a kill cut short left behind (review r4 §4.1). `install_pack` moves the old pack aside (`<id>.old`) before it renames the new one into place: a kill between the two
/// renames leaves `<id>.old` and no `<id>`, and that is the game's only library: it is put back. An `<id>.old` beside an `<id>` is what an install that finished left before its last step:
/// the new pack is in place, and the old one goes (it holds a whole library's room). `None` when there is nothing to do; else what was done, for the log.
pub fn recover_pack(pack: &Path) -> Option<String> {
    let old = with_ext(pack, ".old");
    if !exists(&old) {
        return None;
    }
    if exists(pack) {
        remove_path(&old);
        return Some(format!(
            "{} removed: an install that finished had not removed it yet ({} is the library)",
            old.display(),
            pack.display()
        ));
    }
    Some(match fs::rename(&old, pack) {
        Ok(()) => format!(
            "{} put back as {}: an install was cut short between its two renames, and this was the game's library",
            old.display(),
            pack.display()
        ),
        Err(e) => format!(
            "{} could not be put back as {} ({e}): it is kept (an install never removes it before a new pack is in place)",
            old.display(),
            pack.display()
        ),
    })
}

/// The chain's start (before a boot reads a pack or a build decides whether one is there): `recover_pack` for every `<id>.old` of the shader packs folder, and every `<id>.part` removed
/// (the pack an install was making when the process died: never a valid one, and it holds a whole library's room; only the chain makes them, and no install runs at its start).
pub fn recover_interrupted_installs(ctx: &Ctx) {
    for name in list_names(&ctx.shader_packs) {
        if let Some(id) = name.strip_suffix(".old")
            && !id.is_empty()
            && let Some(what) = recover_pack(&ctx.shader_packs.join(id))
        {
            ctx.log(&format!("shader pack: {what}"));
        } else if name.len() > ".part".len() && name.ends_with(".part") {
            remove_path(&ctx.shader_packs.join(&name));
            ctx.log(&format!(
                "shader pack: {name} removed (an install the process died in: never a valid pack)"
            ));
        }
    }
}

fn exists(p: &Path) -> bool {
    fs::symlink_metadata(p).is_ok()
}

/// A folder with what is in it, or a file (`remove_dir_all` follows no link: a symlink is removed as a file).
fn remove_path(p: &Path) {
    match fs::symlink_metadata(p) {
        Ok(m) if m.is_dir() => rmtree(p),
        Ok(_) => {
            let _ = fs::remove_file(p);
        }
        Err(_) => {}
    }
}

/// `(folder_bytes(cas), folder_bytes(chain_dir))` in one walk, `chain_dir` being an entry of `cas` (this chain's cache folder): the same numbers, the same rules (a link is followed for its
/// size, never walked into), the big folder read once instead of twice. The chain's entry is found by its NAME (review r5 P17: comparing whole paths missed it when `cas` and `chain_dir` were
/// spelt differently, `a/../cas` against `cas`, and the line said 0 for it).
fn cache_sizes(cas: &Path, chain_dir: &Path) -> (u64, u64) {
    let (mut total, mut in_chain) = (0u64, 0u64);
    let Ok(rd) = fs::read_dir(cas) else {
        return (0, 0);
    };
    let chain_name = chain_dir.file_name();
    for e in rd.flatten() {
        let p = e.path();
        let n = match e.file_type() {
            Ok(t) if t.is_dir() => folder_bytes(&p),
            Ok(_) => crate::util::entry_bytes(&e),
            Err(_) => 0,
        };
        if chain_name == Some(e.file_name().as_os_str()) {
            in_chain = n;
        }
        total += n;
    }
    (total, in_chain)
}

fn is_oodle_split_err(e: &PipelineError) -> bool {
    let s = e.to_string();
    s.contains("Oodle") || s.contains("DM_OODLE_HOST") || s.contains("LZ5")
}

fn is_cancelled_err(e: &PipelineError) -> bool {
    e.to_string().trim().eq_ignore_ascii_case("cancelled")
}

/// Stage 3 ends early because a stop was asked for: what it finished stays (the work folder, the shader cache), the build's own folder goes, and the folder says a person stopped it.
fn keep_work_for_stop(ctx: &Ctx, work: &Path, what: &str) {
    rmtree(&work.join("out")); // the build's own work and image: nothing in it is kept (the next run makes them again)
    let kind = ctx.stop_kind();
    let label = if kind == stop::NONE {
        "pause"
    } else {
        stop::name(kind)
    };
    let text = format!("{label} {}\n", utc_now_iso());
    match write_atomic(&work.join(STOPPED_BY_USER), text.as_bytes()) {
        Ok(()) => ctx.log(&format!("[stop] stage 3 shaders: stopped {what}: {} is kept, a later run continues from it", work.display())),
        Err(e) => ctx.log(&format!("[stop] stage 3 shaders: stopped {what}; {} is kept but could not be marked ({e}): the next run reads and translates on one thread", work.display())),
    }
}

fn with_ext_dir(dir: &Path, name: &str) -> PathBuf {
    dir.join(name)
}

/// `do_shaders`: stage 3: the game's shaders for this host (`build_shaders_on_device`), or the engine's `finish()` rewrite sequence over a captured manifest when the config names one.
pub fn do_shaders(ctx: &mut Ctx) -> Result<Option<PathBuf>> {
    let manifest = ctx.cfg.get_or("shader_manifest", "").to_string();
    if manifest.is_empty() || !is_dir(Path::new(&manifest)) {
        return build_shaders(ctx);
    }
    write_stage(
        &ctx.docs,
        3,
        5,
        &format!("shader post-rewrites ({manifest})"),
        Some(&*ctx.log),
    );
    let out = ctx
        .cfg
        .get("shader_out")
        .map(PathBuf::from)
        .unwrap_or_else(|| Path::new(ctx.cfg.get_or("extract_out", "")).join("shader_out"));
    fs::create_dir_all(&out)
        .map_err(|e| PipelineError::io(format!("create {}", out.display()), e))?;
    let backend = ctx
        .adapters
        .shaders
        .clone()
        .ok_or_else(|| PipelineError::failed("no shader backend in this build"))?;
    let rc = backend.post_rewrite(Path::new(&manifest), &out, &*ctx.log)?;
    let keys = read_text(&Path::new(&manifest).join("keys.txt"))
        .map(|t| t.split_whitespace().count())
        .unwrap_or(0);
    ctx.log(&format!("stage 3 shaders: {keys} keys -> rc={rc}"));
    Ok(Some(out))
}

// ---- live shaders (paches/0008) -------------------------------------------------------------------------------------------------------------

pub const LEARNED: &str = "learned_shaders";

/// What the live thread needs of the context, owned (the thread outlives any borrow).
#[derive(Clone)]
pub struct LiveCtx {
    pub docs: Docs,
    pub shader_packs: PathBuf,
    pub bundle: PathBuf,
    pub backend: Arc<dyn ShaderBackend>,
    pub tools: ShaderTools,
    pub log: Arc<dyn Log>,
}

impl LiveCtx {
    pub fn from_ctx(ctx: &Ctx) -> Option<LiveCtx> {
        Some(LiveCtx {
            docs: ctx.docs.clone(),
            shader_packs: ctx.shader_packs.clone(),
            bundle: ctx.bundle.clone(),
            backend: ctx.adapters.shaders.clone()?,
            tools: ctx.adapters.tools.clone()?,
            log: ctx.log.clone(),
        })
    }
}

pub fn learned_dir(docs: &Docs, tid: &str, chain: &str) -> PathBuf {
    docs.game_dir(tid).join(LEARNED).join(format!("b-{chain}"))
}

pub fn learned_raw(docs: &Docs, tid: &str) -> PathBuf {
    docs.game_dir(tid).join(LEARNED).join("raw")
}

/// `learned_keys`: `{key: stage}` of the shaders translated while this game ran, for this chain (`learned_map.tsv`).
pub fn learned_keys(docs: &Docs, tid: &str, chain: &str) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    if let Ok(t) = read_text(&learned_dir(docs, tid, chain).join("learned_map.tsv")) {
        for line in t.lines() {
            let c: Vec<&str> = line.split('\t').collect();
            if c.len() > 3 && !line.starts_with('#') {
                out.insert(c[3].to_string(), c[2].to_string());
            }
        }
    }
    out
}

/// Whether the library in `pack` was built as AIR: its pack.txt says `air_emit 1` (stage 3 writes the row only when it was on). No pack.txt, no row (a pack made before
/// the row existed was `.metal`), or any other value: false.
/// The file of a `learned_shaders/b-<chain>/` folder that says in which translator mode its outputs were made (`1` AIR, `0` .metal).
pub const LEARNED_AIR_EMIT: &str = "air_emit.txt";

/// The translator mode the learned outputs of this folder were made in; None for a folder made before the mode was recorded (kept as it is: its
/// mode is then taken to be the pack's, and recorded by the next `learn_shaders`).
pub fn learned_air_emit(dir: &Path) -> Option<bool> {
    read_text(&dir.join(LEARNED_AIR_EMIT))
        .ok()
        .and_then(|t| crate::shaderpack::parse_air_emit(&t))
}

/// The learned outputs of `b-<chain>/` were made in one translator mode (AIR or .metal, `learned_air_emit`): once the pack is rebuilt in the other
/// mode (the AIR switch turned, `stale_air_emit`) they must not keep being served -- they are shaders the pack never has, so nothing would shadow
/// them.  The folder goes (its `raw/` bytes stay: `relearn_shaders` translates them again in the pack's mode).  Returns whether it went.
pub fn drop_learned_of_other_mode(lc: &LiveCtx, tid: &str, chain: &str, want: bool) -> bool {
    let dest = learned_dir(&lc.docs, tid, chain);
    match learned_air_emit(&dest) {
        Some(made) if made != want => {
            rmtree(&dest);
            lc.log.line(&format!(
                "learned shaders: b-{chain} removed (made as {}, the library is now {}): translated again from what the game used",
                if made { "AIR" } else { ".metal" },
                if want { "AIR" } else { ".metal" }
            ));
            true
        }
        _ => false,
    }
}

pub fn pack_air_emit(pack: &Path) -> bool {
    read_text(&pack.join("pack.txt"))
        .ok()
        .map(|t| pack_rows(&t))
        .and_then(|rows| rows.get("air_emit").cloned())
        .and_then(|v| crate::shaderpack::parse_air_emit(&v))
        .unwrap_or(false)
}

/// `learn_shaders`: translates shaders the game used that its library lacks (as the host hands them over, paches/0008) and keeps them for the next starts: the files the host reads go to
/// `learned_shaders/b-<chain>/` (each written aside and renamed, so the host never reads half a file), their rows to its `learned_map.tsv` (the host's DM_NVN_SHMAP_LEARNED), their
/// bytes to `raw/` (an app update with another chain translates them again, `relearn_shaders`). Returns `(key -> stage, key -> why refused)`.
pub fn learn_shaders(
    lc: &LiveCtx,
    entries: &[LiveEntry],
    tid: &str,
    chain: &str,
    pack: &Path,
    log: &dyn Log,
) -> Result<(BTreeMap<String, String>, BTreeMap<String, String>)> {
    let derived = crate::tsv::game_table_dir(&lc.docs.profile_derived(), &lc.bundle, tid);
    let Some(derived) = derived else {
        return Ok((
            BTreeMap::new(),
            entries
                .iter()
                .map(|e| (e.key.clone(), format!("no profile table for {tid}")))
                .collect(),
        ));
    };
    // speed-up B9: a live translation uses the translator option of the library it joins (pack.txt `xlate_optimized`; a library made before the row existed was made with DebugMode)
    let optimized = read_text(&pack.join("pack.txt"))
        .ok()
        .map(|t| pack_rows(&t))
        .and_then(|rows| rows.get("xlate_optimized").cloned())
        .is_some_and(|v| v.trim() == "1");
    crate::sys::qos::set_xlate_optimized(optimized);
    // as the translator option: AIR or .metal as the library was built (pack.txt `air_emit`), never the settings of now nor what an earlier stage 3 of another game chose
    let air_emit = pack_air_emit(pack);
    let work = lc.docs.game_dir(tid).join(LEARNED).join("work");
    let cache = lc.docs.shader_cache();
    let cas = if is_dir(&cache) {
        Some(cache.as_path())
    } else {
        None
    };
    let r = lc.backend.live_translate(
        &LiveRequest {
            entries,
            pack,
            derived: &derived,
            game_id: tid,
            work: &work,
            chain,
            tools: &lc.tools,
            cas,
            air_emit,
        },
        log,
    )?;
    let dest = learned_dir(&lc.docs, tid, chain);
    let raw = learned_raw(&lc.docs, tid);
    drop_learned_of_other_mode(lc, tid, chain, air_emit);
    fs::create_dir_all(&dest)?;
    fs::create_dir_all(&raw)?;
    if learned_air_emit(&dest).is_none() {
        fs::write(
            dest.join(LEARNED_AIR_EMIT),
            if air_emit { "1\n" } else { "0\n" },
        )?;
    }
    for (name, data) in &r.files {
        let tmp = dest.join(format!(".{name}.part"));
        fs::write(&tmp, data)?;
        fs::rename(&tmp, dest.join(name))?;
    }
    let have = learned_keys(&lc.docs, tid, chain);
    let stamp = utc_now_iso();
    {
        use std::io::Write;
        let mut f = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(dest.join("learned_map.tsv"))?;
        for (key, stage_name) in &r.ok {
            if !have.contains_key(key) {
                writeln!(f, "learned\t0\t{stage_name}\t{key}\tin play {stamp}")?;
            }
        }
    }
    for e in entries {
        if r.ok.contains_key(&e.key) {
            fs::write(raw.join(format!("{}.ctl", e.key)), &e.ctl)?;
            fs::write(raw.join(format!("{}.code", e.key)), &e.code)?;
        }
    }
    rmtree(&work);
    Ok((r.ok, r.bad))
}

/// `relearn_shaders`: before a boot: the shaders this game learned in play (`raw/`) that this chain has no translation of -- an app update moved the chain, or a session ended before
/// they were kept -- are translated now (a few seconds each at most), and the folders of other chains go. Returns how many were translated.
pub fn relearn_shaders(lc: &LiveCtx, tid: &str, chain: &str, pack: &Path) -> usize {
    let base = lc.docs.game_dir(tid).join(LEARNED);
    if !is_dir(&base) {
        return 0;
    }
    for name in list_names(&base) {
        if name.starts_with("b-") && name != format!("b-{chain}") {
            rmtree(&base.join(&name));
            lc.log.line(&format!(
                "learned shaders: {name} removed (another chain: this host takes b-{chain})"
            ));
        }
    }
    // outputs of the other translator mode go (`drop_learned_of_other_mode`) and are translated again below from `raw/` in the pack's mode
    drop_learned_of_other_mode(lc, tid, chain, pack_air_emit(pack));
    let raw = learned_raw(&lc.docs, tid);
    let have = learned_keys(&lc.docs, tid, chain);
    let mut keys: Vec<String> = list_names(&raw)
        .into_iter()
        .filter(|n| n.ends_with(".ctl"))
        .map(|n| n[..n.len() - 4].to_string())
        .filter(|k| !have.contains_key(k))
        .collect();
    keys.sort();
    keys.dedup();
    let mut entries = Vec::new();
    for k in keys {
        if let (Ok(ctl), Ok(code)) = (
            fs::read(raw.join(format!("{k}.ctl"))),
            fs::read(raw.join(format!("{k}.code"))),
        ) {
            entries.push(LiveEntry { key: k, ctl, code });
        }
    }
    if entries.is_empty() {
        return 0;
    }
    lc.log.line(&format!("learned shaders: {} learned in play have no translation of chain {chain} yet -- translating them now", entries.len()));
    match learn_shaders(lc, &entries, tid, chain, pack, &*lc.log) {
        Ok((ok, bad)) => {
            for (k, why) in bad {
                lc.log
                    .line(&format!("learned shaders: {k} refused ({why})"));
            }
            ok.len()
        }
        Err(e) => {
            lc.log.line(&format!("learned shaders: [RED] could not translate them ({e}): they are translated again when the game meets them"));
            0
        }
    }
}

/// The live translation thread of one boot (paches/0008): it takes the shaders the host queues (`LiveQueue::next`), translates them (`learn_shaders`) and answers (`done`).
/// `start` sets the host's switches; `stop` after the boot.
pub struct LiveShaders {
    thread: Option<std::thread::JoinHandle<()>>,
    count: Arc<[AtomicUsize; 2]>,
    queue: Arc<LiveQueue>,
    log: Arc<dyn Log>,
    env: Arc<dyn crate::env::Env>,
}

impl LiveShaders {
    pub fn start(ctx: &Ctx) -> LiveShaders {
        let count = Arc::new([AtomicUsize::new(0), AtomicUsize::new(0)]);
        let mut me = LiveShaders {
            thread: None,
            count: count.clone(),
            queue: ctx.live.clone(),
            log: ctx.log.clone(),
            env: ctx.env.clone(),
        };
        let log = ctx.log.clone();
        let tid = ctx.title_id();
        let chain = ctx.cfg.get_or("shader_chain", "").to_string();
        let mode = ctx
            .env
            .get("DM_LIVE_SHADERS")
            .filter(|m| !m.is_empty())
            .unwrap_or_else(|| "pause".to_string());
        let Some(lc) = LiveCtx::from_ctx(ctx) else {
            log.line("live shaders: this app has no live translation (no shader backend)");
            return me;
        };
        if mode == "off" {
            log.line("live shaders: off (the game's settings): a shader missing from the library is drawn without");
            return me;
        }
        let pack = tid
            .as_ref()
            .map(|t| ctx.shader_packs.join(t))
            .unwrap_or_default();
        let (Some(tid), false) = (tid, chain.is_empty()) else {
            log.line("live shaders: no library for this game yet (or no host chain in the config): nothing to complete");
            return me;
        };
        if !is_file(&pack.join("shader_map.tsv")) {
            log.line("live shaders: no library for this game yet (or no host chain in the config): nothing to complete");
            return me;
        }
        relearn_shaders(&lc, &tid, &chain, &pack);
        let dest = learned_dir(&ctx.docs, &tid, &chain);
        let _ = fs::create_dir_all(&dest);
        ctx.env.set("DM_MSL_LEARNED", &dest.to_string_lossy());
        ctx.env.set(
            "DM_NVN_SHMAP_LEARNED",
            &dest.join("learned_map.tsv").to_string_lossy(),
        );
        ctx.env.set("GAMEAPP_LIVE_THREAD", "1");
        let n = learned_keys(&ctx.docs, &tid, &chain).len();
        log.line(&format!(
            "live shaders: {mode} -- a shader missing from the library is translated while the game runs{}; {n} learned in earlier sessions",
            if mode == "pause" { " (the game pauses a moment for it)" } else { " (drawn a moment later)" }
        ));
        let queue = ctx.live.clone();
        let mem = ctx.mem.clone();
        let spawned = std::thread::Builder::new()
            .name("live-shaders".into())
            .spawn(move || {
                loop {
                    let Some(batch) = queue.next(1000) else {
                        return;
                    };
                    if batch.is_empty() {
                        continue;
                    }
                    let t0 = Instant::now();
                    let entries: Vec<LiveEntry> = batch
                        .into_iter()
                        .map(|(key, ctl, code)| LiveEntry { key, ctl, code })
                        .collect();
                    let (ok, bad) = match learn_shaders(
                        &lc,
                        &entries,
                        &tid,
                        &chain,
                        &pack,
                        &crate::log::NullLog,
                    ) {
                        Ok(r) => r,
                        Err(e) => (
                            BTreeMap::new(),
                            entries
                                .iter()
                                .map(|en| (en.key.clone(), format!("translation failed: {e}")))
                                .collect(),
                        ),
                    };
                    for (k, st) in &ok {
                        queue.done(k, Some(st));
                    }
                    for (k, why) in &bad {
                        queue.done(k, None);
                        lc.log
                            .line(&format!("live shaders: [RED] {k} refused: {why}"));
                    }
                    count[0].fetch_add(ok.len(), Ordering::SeqCst);
                    count[1].fetch_add(bad.len(), Ordering::SeqCst);
                    // The game needs the memory more: what the translation freed goes back
                    mem.trim();
                    lc.log.line(&format!(
                        "live shaders: {} translated in {:.1} s ({}){}",
                        ok.len(),
                        t0.elapsed().as_secs_f64(),
                        ok.iter()
                            .map(|(k, v)| format!("{k} {v}"))
                            .collect::<Vec<_>>()
                            .join(", "),
                        if bad.is_empty() {
                            String::new()
                        } else {
                            format!(", {} refused", bad.len())
                        }
                    ));
                }
            });
        match spawned {
            Ok(t) => me.thread = Some(t),
            // no thread: the host must not hand shaders to a queue nobody reads (`GAMEAPP_LIVE_THREAD` is what wires its hook); the boot goes on without (review r3 §5.8: a release build
            // aborts on a panic, so `expect` here ended the app over a missing convenience)
            Err(e) => {
                ctx.env.remove("GAMEAPP_LIVE_THREAD");
                log.line(&format!("live shaders: [RED] the live translation thread could not be started ({e}): a shader missing from the library is drawn without"));
            }
        }
        me
    }

    /// After the boot: no more live translation.
    pub fn stop(&mut self) {
        let Some(t) = self.thread.take() else { return };
        self.queue.stop();
        let t0 = Instant::now();
        while !t.is_finished() && t0.elapsed().as_secs() < 30 {
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        if t.is_finished() {
            let _ = t.join();
        }
        self.env.remove("GAMEAPP_LIVE_THREAD");
        self.log.line(&format!(
            "live shaders: this session translated {} shader(s) the library lacked ({} refused); they are kept for the next starts",
            self.count[0].load(Ordering::SeqCst),
            self.count[1].load(Ordering::SeqCst)
        ));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::log::MemLog;
    use crate::memory::FakeMem;
    use std::time::Duration;

    #[test]
    fn the_previous_library_stays_only_when_the_build_fits_beside_it() {
        const G: u64 = 1 << 30;
        assert_eq!(
            previous_library_fits(20 * G as i64, 8 * G, 2 * G),
            (true, 20 * G as i64)
        );
        assert_eq!(
            previous_library_fits(9 * G as i64, 8 * G, 2 * G),
            (false, 11 * G as i64),
            "it goes, and its room counts"
        );
        assert_eq!(
            previous_library_fits(5 * G as i64, 8 * G, 2 * G),
            (false, 7 * G as i64),
            "the gate then refuses with the room it would have had"
        );
        assert_eq!(
            previous_library_fits(-1, 8 * G, 2 * G),
            (true, -1),
            "free space unknown: the gate is skipped, the library stays"
        );
        assert_eq!(
            previous_library_fits(1, 8 * G, 0),
            (true, 1),
            "none: nothing changes"
        );
    }

    #[test]
    fn the_build_summary_lines_read() {
        assert_eq!(
            parse_cache_line("shader cache: hit 12, rebuilt 300"),
            Some((12, 300))
        );
        assert_eq!(
            parse_cache_line("shader cache: /x/y, 1.0 GB after this build"),
            None
        );
        let d = crate::testutil::TempDir::new("prev-line");
        let out = d.join("out");
        assert_eq!(previous_library_line(&out), None);
        crate::testutil::write(
            out.join(PREV_LIBRARY).join(PREV_REUSE),
            "state\tused\nentries\t50\nlooked\t51\nhits\t49\n",
        );
        assert_eq!(
            previous_library_line(&out).unwrap(),
            "stage 3 shaders: 49 of 51 shaders taken from the previous library (unchanged since it was built; it held 50)"
        );
        crate::testutil::write(
            out.join(PREV_LIBRARY).join(PREV_REUSE),
            "state\tnot used: no digests table\n",
        );
        assert!(
            previous_library_line(&out)
                .unwrap()
                .contains("was not used: no digests table: every shader is translated")
        );
    }

    /// B6: a stale pack's library is kept aside in the work folder, survives the work folder being started again for other inputs, does not make the folder look like a killed run's,
    /// and goes with `drop_previous_library` (the folder too when nothing else is in it)
    #[test]
    fn a_stale_pack_keeps_its_library_aside_in_the_work_folder() {
        let d = crate::testutil::TempDir::new("prev-aside");
        let (pack, work) = (d.join("T"), d.join("T.work"));
        crate::testutil::write(pack.join("b-x.img"), "OLD");
        crate::testutil::write(pack.join("b-x.img.digests"), "TABLE");
        crate::testutil::write(pack.join("shader_map.tsv"), "map");
        assert_eq!(set_aside_library(&pack, &work, "x"), Some(3));
        assert!(!pack.exists());
        assert_eq!(
            fs::read_to_string(work.join("prev/b-x.img")).unwrap(),
            "OLD"
        );
        assert!(
            !work_left_behind(&work),
            "a folder with only the previous library is no killed run's"
        );
        let mut r = ShaderResume::new(&work, "sig");
        assert!(!r.open());
        assert!(
            is_file(&work.join("prev/b-x.img.digests")),
            "starting the folder again keeps the previous library"
        );
        assert!(work_left_behind(&work));
        drop_previous_library(&work);
        assert!(!work.join(PREV_LIBRARY).exists() && work.exists());
        // a pack without a digests table (built before B6, or imported): it goes whole, nothing is kept
        let (pack2, work2) = (d.join("U"), d.join("U.work"));
        crate::testutil::write(pack2.join("b-x.img"), "OLD");
        assert_eq!(set_aside_library(&pack2, &work2, "x"), None);
        assert!(!pack2.exists() && !work2.exists());
        // only the previous library in the folder: dropping it removes the folder
        crate::testutil::write(work2.join("prev/b-x.img"), "OLD");
        drop_previous_library(&work2);
        assert!(!work2.exists());
    }

    fn lib(pack: &std::path::Path) -> Option<String> {
        fs::read_to_string(pack.join("b-x.img")).ok()
    }

    /// The pulling decision reads the game.tsv the build copies into `work/profile/<tid>`: a profile turning pso_mtl4 on gets its Metal 4 libraries (`work/profile` itself holds no
    /// game.tsv, and reading it there always said no).
    #[test]
    fn the_pulling_decision_reads_the_profile_the_build_copies() {
        let d = crate::testutil::TempDir::new("pull-profile");
        let work = d.join("work");
        let tid = "0100DFA027504000";
        crate::testutil::write(work_profile(&work, tid).join("game.tsv"), "pso_mtl4\ton\n");
        let cfg = crate::config::Config::new();
        assert!(shader_pulling_wanted(&work_profile(&work, tid), &cfg));
        let forced = crate::env::rust_option("IBUILDER_SHADER_PULL").as_deref() == Some("1");
        assert!(
            forced || !shader_pulling_wanted(&work.join("profile"), &cfg),
            "the parent holds no game.tsv"
        );
    }

    /// Review r3 §4.6: the old library stays until the new pack is in its place; a pack that cannot be put there leaves the old one as it was and nothing beside it.
    #[test]
    fn a_pack_that_cannot_be_put_in_place_leaves_the_old_library() {
        let d = crate::testutil::TempDir::new("install-pack");
        let pack = d.join("0100DFA027504000");
        crate::testutil::write(pack.join("b-x.img"), "OLD");
        let tmp = with_ext(&pack, ".part"); // never made: the rename fails
        assert!(install_pack(&tmp, &pack).is_err());
        assert_eq!(lib(&pack).as_deref(), Some("OLD"));
        assert_eq!(
            list_names(d.path()),
            ["0100DFA027504000"],
            "nothing left beside it"
        );
        // and a pack that is there replaces the old one, leaving nothing beside it
        crate::testutil::write(tmp.join("b-x.img"), "NEW");
        install_pack(&tmp, &pack).unwrap();
        assert_eq!(lib(&pack).as_deref(), Some("NEW"));
        assert_eq!(list_names(d.path()), ["0100DFA027504000"]);
        // a first install (no old pack)
        let pack2 = d.join("0100000000010000");
        let tmp2 = with_ext(&pack2, ".part");
        crate::testutil::write(tmp2.join("b-x.img"), "FIRST");
        install_pack(&tmp2, &pack2).unwrap();
        assert_eq!(lib(&pack2).as_deref(), Some("FIRST"));
        assert!(!tmp2.exists());
    }

    /// Review r4 §4.1: a kill between `install_pack`'s two renames leaves `<id>.old` and no `<id>`. That is the game's only library: `recover_pack` puts it back, and an install that
    /// comes first never removes it before the new pack is in place, nor when the new pack cannot be put there.
    #[test]
    fn the_only_copy_of_a_library_survives_a_kill_between_the_renames_and_a_second_failure() {
        let d = crate::testutil::TempDir::new("install-pack-old");
        let pack = d.join("0100DFA027504000");
        let old = with_ext(&pack, ".old");
        let tmp = with_ext(&pack, ".part");
        // the kill's state: the previous library aside, no pack
        crate::testutil::write(old.join("b-x.img"), "OLD");
        // a second install that fails (its pack is not there): the only copy is put back, not removed
        assert!(install_pack(&tmp, &pack).is_err());
        assert_eq!(
            lib(&pack).as_deref(),
            Some("OLD"),
            "the only copy is back in place"
        );
        assert_eq!(list_names(d.path()), ["0100DFA027504000"]);
        // the kill's state again, then an install that works: the new pack in place, the old one gone
        fs::rename(&pack, &old).unwrap();
        crate::testutil::write(tmp.join("b-x.img"), "NEW");
        install_pack(&tmp, &pack).unwrap();
        assert_eq!(lib(&pack).as_deref(), Some("NEW"));
        assert_eq!(list_names(d.path()), ["0100DFA027504000"]);
        // the next start after the kill: recover_pack puts the library back
        fs::rename(&pack, &old).unwrap();
        let what = recover_pack(&pack).expect("something to do");
        assert!(what.contains("put back"), "{what}");
        assert_eq!(lib(&pack).as_deref(), Some("NEW"));
        assert!(!old.exists());
        assert_eq!(recover_pack(&pack), None, "nothing to do the second time");
        // an `.old` beside a pack in place: an install that finished but for its last removal; the pack stays, the `.old` goes
        crate::testutil::write(old.join("b-x.img"), "OLDER");
        assert!(recover_pack(&pack).unwrap().contains("removed"));
        assert_eq!(lib(&pack).as_deref(), Some("NEW"));
        assert!(!old.exists());
        // and an install with an `.old` beside the pack: the earlier generation goes, the pack in place becomes the fallback until the new one is there
        crate::testutil::write(old.join("b-x.img"), "OLDER");
        crate::testutil::write(tmp.join("b-x.img"), "NEWER");
        install_pack(&tmp, &pack).unwrap();
        assert_eq!(lib(&pack).as_deref(), Some("NEWER"));
        assert_eq!(list_names(d.path()), ["0100DFA027504000"]);
    }

    /// The cache's size and its chain folder's size in one walk are what two `folder_bytes` walks said (a link is followed for its size, never walked into).
    #[test]
    fn the_cache_sizes_of_one_walk_are_those_of_two() {
        let d = crate::testutil::TempDir::new("cache-sizes");
        let cas = d.join("shadercache");
        let chain = cas.join("cas-abc.dmsb");
        for i in 0..40 {
            crate::testutil::write(
                chain
                    .join(format!("{:02x}", i % 7))
                    .join(format!("{i:064x}")),
                vec![b'x'; i * 13],
            );
        }
        crate::testutil::write(cas.join("loose.bin"), "12345");
        crate::testutil::write(cas.join("other/deep/f"), "abc");
        #[cfg(unix)]
        std::os::unix::fs::symlink(cas.join("loose.bin"), cas.join("link")).unwrap();
        assert_eq!(
            cache_sizes(&cas, &chain),
            (folder_bytes(&cas), folder_bytes(&chain))
        );
        assert!(folder_bytes(&chain) > 0);
        assert_eq!(cache_sizes(&d.join("none"), &chain), (0, 0));
        // review r5 P17: the same folders spelt another way (`x/../shadercache`, a trailing `.`) still find the chain's entry
        std::fs::create_dir_all(d.join("x")).unwrap();
        let other = d.join("x").join("..").join("shadercache");
        assert_eq!(
            cache_sizes(&other, &chain),
            (folder_bytes(&cas), folder_bytes(&chain))
        );
        assert_eq!(
            cache_sizes(&cas, &other.join("cas-abc.dmsb")),
            (folder_bytes(&cas), folder_bytes(&chain))
        );
    }

    /// The progress line of the split is forwarded at once, and the memory line it triggers at most every 15 s; the rate limiter's lock is not held while the app's log runs
    /// (a log that comes back into the limiter would otherwise wait for itself).
    #[test]
    fn the_split_log_forwards_every_line_and_the_memory_line_every_15_seconds() {
        let log = MemLog::default();
        let mem = FakeMem::default();
        let split = SplitLog {
            inner: &log,
            mem: &mem,
            last: Mutex::new(Instant::now() - Duration::from_secs(20)),
        };
        split.line("progress: 10/100");
        split.line("progress: 11/100");
        split.line("not a progress line");
        let lines = log.lines();
        assert_eq!(
            lines.iter().filter(|l| l.starts_with("progress:")).count(),
            2,
            "{lines:?}"
        );
        assert_eq!(
            lines
                .iter()
                .filter(|l| l.contains("[mem:reading 10/100]"))
                .count(),
            1,
            "{lines:?}"
        );
        assert!(lines.contains(&"not a progress line".to_string()));
        assert!(
            split.last.try_lock().is_ok(),
            "the limiter's lock is free after a line"
        );
    }

    #[test]
    fn stale_air_emit_upgrades_on_device_packs_only() {
        struct AirStub(&'static str);
        impl crate::adapters::ShaderBackend for AirStub {
            fn split_version(&self) -> String {
                "1".into()
            }
            fn air_compiler_fp(&self) -> Option<String> {
                Some(self.0.into())
            }
            fn split(
                &self,
                _: &crate::adapters::SplitRequest<'_>,
                _: &dyn crate::log::Log,
            ) -> crate::error::Result<crate::adapters::SplitResult> {
                unreachable!()
            }
            fn build(
                &self,
                _: &crate::adapters::BuildRequest<'_>,
                _: &mut dyn FnMut(&str),
            ) -> crate::error::Result<std::path::PathBuf> {
                unreachable!()
            }
            fn live_translate(
                &self,
                _: &crate::adapters::LiveRequest<'_>,
                _: &dyn crate::log::Log,
            ) -> crate::error::Result<crate::adapters::LiveResult> {
                unreachable!()
            }
        }
        let d = crate::testutil::TempDir::new("air-stale");
        let pack = d.path().join("pack");
        fs::create_dir_all(&pack).unwrap();
        let mut ctx = Ctx::builder(d.path()).build();
        crate::testutil::write(ctx.docs.app_settings(), "shader_air_emit\t1\n");
        ctx.adapters.shaders = Some(std::sync::Arc::new(AirStub("fp_new")));

        // On-device .metal pack -> stale
        crate::testutil::write(pack.join("pack.txt"), "made\ton this device, 2026\n");
        assert!(stale_air_emit(&ctx, &pack).is_some());

        // On-device AIR pack with old fp -> stale
        crate::testutil::write(
            pack.join("pack.txt"),
            "made\ton this device, 2026\nair_emit\t1\nair_emit_fp\tfp_old\n",
        );
        assert!(stale_air_emit(&ctx, &pack).is_some());

        // On-device AIR pack with matching fp -> current
        crate::testutil::write(
            pack.join("pack.txt"),
            "made\ton this device, 2026\nair_emit\t1\nair_emit_fp\tfp_new\n",
        );
        assert!(stale_air_emit(&ctx, &pack).is_none());

        // Imported Mac pack -> never invalidated
        crate::testutil::write(pack.join("pack.txt"), "made\ton a Mac, 2026\n");
        assert!(stale_air_emit(&ctx, &pack).is_none());
        // AIR switched off: the on-device AIR pack goes back to .metal, a .metal pack and an imported one stay
        crate::testutil::write(ctx.docs.app_settings(), "shader_air_emit\t0\n");
        crate::testutil::write(
            pack.join("pack.txt"),
            "made\ton this device, 2026\nair_emit\t1\nair_emit_fp\tfp_new\n",
        );
        assert!(stale_air_emit(&ctx, &pack).is_some());
        crate::testutil::write(pack.join("pack.txt"), "made\ton this device, 2026\n");
        assert!(stale_air_emit(&ctx, &pack).is_none());
        crate::testutil::write(pack.join("pack.txt"), "made\ton a Mac, 2026\nair_emit\t1\n");
        assert!(stale_air_emit(&ctx, &pack).is_none());
    }

    #[test]
    fn air_emit_wanted_defaults_on_and_respects_per_game_override() {
        let d = crate::testutil::TempDir::new("air-wanted-override");
        let tid = "0100111100000000";
        let prof_dir = d.path().join("profiles").join(tid);
        fs::create_dir_all(&prof_dir).unwrap();
        let prof_file = prof_dir.join("game.tsv");
        crate::testutil::write(&prof_file, "title_id\t0100111100000000\n");
        let ctx = Ctx::builder(d.path())
            .config(crate::config::Config::parse(&format!(
                "profile={}\n",
                prof_file.display()
            )))
            .build();
        assert_eq!(ctx.title_id().as_deref(), Some(tid));

        // Unset global defaults to true (AIR Auto)
        assert!(crate::shaderpack::air_emit_wanted(&ctx));

        // Per-game override forces .metal even when global is on
        let game_settings = ctx.docs.game_dir(tid).join("settings.tsv");
        crate::testutil::write(&game_settings, "air_emit\t0\n");
        assert!(!crate::shaderpack::air_emit_wanted(&ctx));

        // Global off can be overridden per-game to 1
        crate::testutil::write(ctx.docs.app_settings(), "shader_air_emit\t0\n");
        crate::testutil::write(&game_settings, "air_emit\t1\n");
        assert!(crate::shaderpack::air_emit_wanted(&ctx));
    }

    #[test]
    fn parse_air_emit_line_extracts_counts_and_top_fallbacks() {
        assert_eq!(
            parse_air_emit_line(
                "air emit: 120 .metallib (4 _bx, 1 _bf, 2 _bv), 35 .metal fallback"
            ),
            Some((120, 35, None))
        );
        assert_eq!(
            parse_air_emit_line(
                "air emit: 120 .metallib (0 _bx, 0 _bf, 0 _bv), 35 .metal fallback; top fallbacks: stage:gs=20, refl:entry_discard=15"
            ),
            Some((120, 35, Some("stage:gs=20, refl:entry_discard=15".into())))
        );
        assert_eq!(parse_air_emit_line("something else"), None);
    }
}

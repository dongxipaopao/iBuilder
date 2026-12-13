//! The boot's hook: RomFS files and cheats. Read at each boot, so changing them needs no rebuild.

use crate::chain::Log;
use crate::error::{ModsError, Result};
use crate::pyfmt::{self, os_error};
use crate::store::{enabled_mods, files, game_dir, mods_dir, read_state};
use crate::{CHEATS_DIR, STATE_NAME};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

/// The environment `apply_boot` writes to (`os.environ`, or the dict a test passes).
pub trait Environ {
    fn get(&self, name: &str) -> Option<String>;
    fn set(&mut self, name: &str, value: &str);
}

impl Environ for BTreeMap<String, String> {
    fn get(&self, name: &str) -> Option<String> {
        BTreeMap::get(self, name).cloned()
    }
    fn set(&mut self, name: &str, value: &str) {
        self.insert(name.to_string(), value.to_string());
    }
}

/// One line of a cheat file that is a `[section]` header: `^[ \t]*\[([^\]\r\n]+)\][ \t]*$` (re.M; the text has no `\n` inside a segment).
fn section_line(seg: &str) -> Option<(&str, &str, &str)> {
    let rest = seg.trim_start_matches([' ', '\t']);
    let lead = &seg[..seg.len() - rest.len()];
    let inner = rest.strip_prefix('[')?;
    let close = inner.find(']')?;
    let name = &inner[..close];
    if name.is_empty() || name.contains('\r') {
        return None;
    }
    let trail = &inner[close + 1..];
    if trail.chars().all(|c| c == ' ' || c == '\t') {
        Some((lead, name, trail))
    } else {
        None
    }
}

/// One line of a cheat file that is a `{Master}` header: `^[ \t]*\{([^\}\r\n]+)\}[ \t]*$` (always on, never listed in `cheat_sections`).
fn master_line(seg: &str) -> Option<(&str, &str, &str)> {
    let rest = seg.trim_start_matches([' ', '\t']);
    let lead = &seg[..seg.len() - rest.len()];
    let inner = rest.strip_prefix('{')?;
    let close = inner.find('}')?;
    let name = &inner[..close];
    if pyfmt::strip(name).is_empty() || name.contains('\r') {
        return None;
    }
    let trail = &inner[close + 1..];
    if trail.chars().all(|c| c == ' ' || c == '\t') {
        Some((lead, name, trail))
    } else {
        None
    }
}

/// `cheat_sections`: the names of a cheat file's `[toggle]` sections in file order (a `{Master}` is always on and not listed). A line of `[`...`]` only; the
/// engine reads the same text.
pub fn cheat_sections(text: &str) -> Vec<String> {
    text.split('\n')
        .filter_map(section_line)
        .map(|(_, n, _)| pyfmt::strip(n).to_string())
        .filter(|n| !n.is_empty())
        .collect()
}

fn split_cheat_sections(text: &str) -> Vec<String> {
    let mut sections: Vec<String> = Vec::new();
    let mut current: Vec<&str> = Vec::new();
    for line in text.split('\n') {
        if section_line(line).is_some() || master_line(line).is_some() {
            if !current.is_empty() {
                sections.push(current.join("\n"));
                current.clear();
            }
            current.push(line);
        } else if !current.is_empty() {
            current.push(line);
        }
    }
    if !current.is_empty() {
        sections.push(current.join("\n"));
    }
    sections
}

fn load_main_image(bytes: Vec<u8>) -> Vec<u8> {
    if bytes.starts_with(b"NSO0")
        && let Ok(m) = ibuilder_nso::load(&bytes, "main")
    {
        return m.image;
    }
    bytes
}

fn normalize_bid16(raw: &str) -> Option<String> {
    let s = raw.trim();
    if s.chars().count() >= 16 && pyfmt::hex_match(s) {
        Some(s.chars().take(16).collect::<String>().to_ascii_uppercase())
    } else {
        None
    }
}

fn read_current_main_bid(docs: &Path, tid: &str) -> Option<String> {
    let text = fs::read_to_string(game_dir(docs, tid).join(crate::BUILD_IDS_NAME)).ok()?;
    for line in text.lines() {
        let mut parts = line.split('\t');
        let module = parts.next()?.trim();
        let bid = parts.next()?.trim();
        if module == "main" {
            return normalize_bid16(bid);
        }
    }
    None
}

fn find_current_main_image(docs: &Path, tid: &str) -> Option<Vec<u8>> {
    let gdir = game_dir(docs, tid);
    let candidates = [
        docs.join("extract/ExeFS/main"),
        gdir.join("ExeFS/main"),
        gdir.join("main"),
    ];
    for p in candidates {
        if let Ok(bytes) = fs::read(&p) {
            return Some(load_main_image(bytes));
        }
    }
    None
}

/// `cheat_file_bid`: the first 16 hex digits (upper case) of a cheat file's name, which is its build id, or `None`.
pub fn cheat_file_bid(name: &str) -> Option<String> {
    normalize_bid16(pyfmt::splitext_stem(pyfmt::basename(name)))
}

fn os(e: std::io::Error, p: &Path) -> ModsError {
    ModsError::Os(os_error(&e, p))
}

/// `write_cheats_folder`: `Documents/games/<id>/cheats-run/`: for each build id the enabled mods have a cheat file for, one `<id>.txt` (their files joined; a
/// section name two mods share gets the mod's name added), `<id>.enabled` (the sections the player turned on, one per line: the engine's own state file) and
/// `<id>.origin.tsv` (name in the joined file, mod, name in the mod's file, for the in-game menu to write a toggle back to `mods.tsv`). Returns the folder, or
/// `None` when there is nothing to run.
pub fn write_cheats_folder(docs: &Path, tid: &str, log: Log) -> Result<Option<PathBuf>> {
    write_cheats_folder_with_relocation(docs, tid, None, None, None, log)
}

/// Like [`write_cheats_folder`], but when `current_main_bid`, `ref_main_img`, and `cur_main_img` are all `Some`, relocates mismatched `Main`-relative cheat
/// files from enabled mods that do not already provide an exact `<current_main_bid>.txt`.
pub fn write_cheats_folder_with_relocation(
    docs: &Path,
    tid: &str,
    current_main_bid: Option<&str>,
    ref_main_img: Option<&[u8]>,
    cur_main_img: Option<&[u8]>,
    log: Log,
) -> Result<Option<PathBuf>> {
    let state = read_state(&game_dir(docs, tid).join(STATE_NAME))?;
    let cur_bid = current_main_bid.and_then(normalize_bid16);
    let mut by_bid: Vec<(String, Vec<(String, String)>)> = Vec::new();
    let push_part = |by_bid: &mut Vec<(String, Vec<(String, String)>)>,
                     bid: String,
                     m: String,
                     text: String| {
        match by_bid.iter_mut().find(|(b, _)| *b == bid) {
            Some((_, parts)) => parts.push((m, text)),
            None => by_bid.push((bid, vec![(m, text)])),
        }
    };
    // what became of each cheat file (the mods sheet's badges): mod, file, its build id, status, sections kept, sections set aside
    let mut report: Vec<String> = Vec::new();
    for m in enabled_mods(docs, tid)? {
        let base = mods_dir(docs, tid).join(&m).join("cheats");
        let rels = if base.is_dir() { files(&base) } else { vec![] };
        let has_exact_cur_bid = cur_bid.as_deref().is_some_and(|cb| {
            rels.iter()
                .any(|r| cheat_file_bid(r).as_deref() == Some(cb))
        });
        for rel in rels {
            let Some(bid) = cheat_file_bid(&rel) else {
                log(&format!(
                    "mods: {m}/cheats/{rel} is not named by a build id: the engine cannot pick it"
                ));
                continue;
            };
            let path = base.join(&rel);
            let raw = fs::read(&path).map_err(|e| os(e, &path))?;
            let text = pyfmt::universal_newlines(&String::from_utf8_lossy(&raw));
            let mut status = match cur_bid.as_deref() {
                None => "unknown-build",
                Some(cb) if cb == bid => "exact",
                Some(_) if has_exact_cur_bid => "other-build",
                Some(_) => "no-reference",
            };
            let (mut kept, mut set_aside) = (split_cheat_sections(&text).len(), 0usize);
            if status != "exact" {
                kept = 0;
            }
            if let (Some(cb), Some(cur_img)) = (cur_bid.as_deref(), cur_main_img)
                && bid != cb
                && !has_exact_cur_bid
            {
                let per_bid_ref = game_dir(docs, tid)
                    .join("mods-ref")
                    .join(format!("{bid}.bin"));
                let loaded_ref = fs::read(&per_bid_ref).ok().map(load_main_image);
                let ref_img = loaded_ref.as_deref().or(ref_main_img);
                if let Some(ref_img) = ref_img {
                    let mut relocated = 0usize;
                    let mut ambiguous = 0usize;
                    let mut missing = 0usize;
                    let mut emitted_sections = Vec::new();
                    for sec in split_cheat_sections(&text) {
                        let rep = crate::cheat_anchor::relocate_cheats(&sec, ref_img, cur_img, cb);
                        let mut sec_reloc = 0usize;
                        let mut sec_ambig = 0usize;
                        let mut sec_miss = 0usize;
                        for o in &rep.outcomes {
                            match o {
                                crate::cheat_anchor::SiteOutcome::Relocated { .. } => {
                                    sec_reloc += 1
                                }
                                crate::cheat_anchor::SiteOutcome::Ambiguous { .. } => {
                                    sec_ambig += 1
                                }
                                crate::cheat_anchor::SiteOutcome::NotFound { .. } => sec_miss += 1,
                                crate::cheat_anchor::SiteOutcome::SkippedNonAddressForm => {}
                            }
                        }
                        sec_miss += rep.unrelocatable_main;
                        relocated += sec_reloc;
                        ambiguous += sec_ambig;
                        missing += sec_miss;
                        let is_master = sec
                            .split('\n')
                            .next()
                            .is_some_and(|l| master_line(l).is_some());
                        // Never emit a section with any Ambiguous, NotFound, or unrelocatable
                        // Main-relative opcode into `<cur_bid>.txt` to prevent stale old-build
                        // offsets from corrupting guest memory.
                        // A `{Master}` block with only non-Main opcodes (register/heap setup) or
                        // relocated sites is emitted whenever it has no failed site.
                        if (sec_reloc > 0 || is_master) && sec_ambig == 0 && sec_miss == 0 {
                            emitted_sections
                                .push(rep.relocated_text.trim_end_matches('\n').to_string());
                        } else if sec_ambig > 0 || sec_miss > 0 {
                            set_aside += 1;
                        }
                    }
                    status = "relocated";
                    kept = emitted_sections.len();
                    if !emitted_sections.is_empty() {
                        push_part(
                            &mut by_bid,
                            cb.to_string(),
                            m.clone(),
                            emitted_sections.join("\n"),
                        );
                    }
                    if relocated > 0 || ambiguous > 0 || missing > 0 {
                        log(&format!(
                            "mods: relocated {relocated} cheat site(s) from {bid} -> {cb} ({ambiguous} ambiguous, {missing} missing)"
                        ));
                    }
                }
            }
            let clean = |x: &str| x.replace(['\t', '\n', '\r'], " ");
            report.push(format!(
                "{}\t{}\t{bid}\t{status}\t{kept}\t{set_aside}",
                clean(&m),
                clean(&rel)
            ));
            push_part(&mut by_bid, bid, m.clone(), text);
        }
    }
    let report_path = game_dir(docs, tid).join(crate::CHEATS_REPORT_NAME);
    if report.is_empty() {
        let _ = fs::remove_file(&report_path);
    } else {
        let _ = fs::write(&report_path, report.join("\n") + "\n");
    }
    let out = game_dir(docs, tid).join(CHEATS_DIR);
    let _ = fs::remove_dir_all(&out);
    if by_bid.is_empty() {
        return Ok(None);
    }
    fs::create_dir(&out).map_err(|e| os(e, &out))?;
    for (bid, parts) in &by_bid {
        let mut counts: BTreeMap<String, usize> = BTreeMap::new();
        for (_m, text) in parts {
            let mut seen: Vec<String> = cheat_sections(text);
            seen.sort();
            seen.dedup();
            for n in seen {
                *counts.entry(n).or_insert(0) += 1;
            }
        }
        let (mut body, mut on, mut origin) = (Vec::new(), Vec::new(), Vec::new());
        for (m, text) in parts {
            let lines: Vec<String> = text
                .split('\n')
                .map(|seg| match section_line(seg) {
                    Some((lead, name, trail)) => {
                        let n = pyfmt::strip(name);
                        let new = if counts.get(n).copied().unwrap_or(0) > 1 {
                            format!("{n} ({m})")
                        } else {
                            n.to_string()
                        };
                        origin.push(format!("{new}\t{m}\t{n}"));
                        if state
                            .cheat
                            .get(&(m.clone(), n.to_string()))
                            .copied()
                            .unwrap_or(false)
                        {
                            on.push(new.clone());
                        }
                        format!("{lead}[{new}]{trail}")
                    }
                    None => seg.to_string(),
                })
                .collect();
            body.push(lines.join("\n"));
        }
        let w = |ext: &str, text: String| {
            fs::write(out.join(format!("{bid}.{ext}")), text)
                .map_err(|e| os(e, &out.join(format!("{bid}.{ext}"))))
        };
        w("txt", body.join("\n") + "\n")?;
        w("enabled", on.iter().map(|n| format!("{n}\n")).collect())?;
        w(
            "origin.tsv",
            origin.iter().map(|r| format!("{r}\n")).collect(),
        )?;
    }
    Ok(Some(out))
}

/// `romfs_overlays`: the enabled mods' `romfs/` folders, the first one winning a file two mods both have (the engine tries them in order).
pub fn romfs_overlays(docs: &Path, tid: &str) -> Result<Vec<PathBuf>> {
    let mut out = Vec::new();
    for m in enabled_mods(docs, tid)? {
        let d = mods_dir(docs, tid).join(&m).join("romfs");
        if d.is_dir() && !d.to_string_lossy().contains(':') {
            out.push(d); // the engine splits the list on ':'
        }
    }
    Ok(out)
}

/// `apply_boot`: set the engine's two switches for the enabled mods before the boot: `DM_ROMFS_OVERLAY` and `DM_CHEATS`. A switch the environment already
/// names wins (a harness, `Documents/env.txt`). Returns `{name: value}` set. An `OSError` is said and the game starts without the rest; anything else the
/// Python lets through ([`ModsError::Unhandled`]) is returned to the caller (the pipeline's `apply_mods` logs it).
pub fn apply_boot(
    docs: &Path,
    tid: &str,
    log: Log,
    env: &mut dyn Environ,
) -> Result<Vec<(String, String)>> {
    let mut out: Vec<(String, String)> = Vec::new();
    if tid.is_empty() {
        return Ok(out);
    }
    let mut run = |out: &mut Vec<(String, String)>| -> Result<()> {
        let dirs = romfs_overlays(docs, tid)?;
        if !dirs.is_empty() && env.get("DM_ROMFS_OVERLAY").is_none() {
            let v = dirs
                .iter()
                .map(|d| d.to_string_lossy().into_owned())
                .collect::<Vec<_>>()
                .join(":");
            env.set("DM_ROMFS_OVERLAY", &v);
            out.push(("DM_ROMFS_OVERLAY".into(), v));
            let n: usize = dirs.iter().map(|d| files(d).len()).sum();
            log(&format!(
                "mods: RomFS overlay: {n} file(s) from {} mod(s) read before the game's own",
                dirs.len()
            ));
        }
        let enabled = crate::store::enabled_mods(docs, tid).unwrap_or_default();
        log(&format!("mods: {} enabled mod(s) for {tid}", enabled.len()));
        let cur_bid = read_current_main_bid(docs, tid);
        let cur_img = cur_bid
            .as_deref()
            .and_then(|_| find_current_main_image(docs, tid));
        if let Some(folder) = write_cheats_folder_with_relocation(
            docs,
            tid,
            cur_bid.as_deref(),
            None,
            cur_img.as_deref(),
            log,
        )? && env.get("DM_CHEATS").is_none()
        {
            let v = folder.to_string_lossy().into_owned();
            env.set("DM_CHEATS", &v);
            out.push(("DM_CHEATS".into(), v.clone()));
            log(&format!(
                "mods: cheats: {v} (the engine picks the file by the game's build id)"
            ));
        }
        Ok(())
    };
    match run(&mut out) {
        Ok(()) => Ok(out),
        Err(ModsError::Os(e)) => {
            log(&format!(
                "mods: not applied at the boot ({e}) -- the game starts without them"
            ));
            Ok(out)
        }
        Err(e) => Err(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn enc_words(words: &[u32]) -> Vec<u8> {
        words.iter().flat_map(|w| w.to_le_bytes()).collect()
    }

    #[test]
    fn write_cheats_folder_relocates_mismatched_bid_into_cheats_run() {
        let root = std::env::temp_dir().join(format!(
            "ibuilder_mods_boot_reloc_test_{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&root);
        let tid = "0100000000010000";
        let gdir = game_dir(&root, tid);
        let cheat_dir = mods_dir(&root, tid).join("fps_mod").join("cheats");
        fs::create_dir_all(&cheat_dir).unwrap();
        fs::write(
            gdir.join(STATE_NAME),
            "mod\tfps_mod\t1\ncheat\tfps_mod\t60 FPS\t1\n",
        )
        .unwrap();

        let old_bid = "1111222233334444";
        let cur_bid = "AAAABBBBCCCCDDDD";
        fs::write(
            cheat_dir.join(format!("{old_bid}.txt")),
            "[60 FPS]\n04000000 00000030 52800780\n",
        )
        .unwrap();

        let old_fn = [
            0xD100_43FF,
            0x9000_0088,
            0x5280_0021,
            0x9100_4108,
            0x5280_03C0, // target at +0x10 (0x30)
            0x3400_0040,
            0xA8C1_7BFD,
            0xD65F_03C0,
        ];
        let mut ref_img = vec![0u8; 0x20];
        ref_img.extend_from_slice(&enc_words(&old_fn));

        let new_fn = [
            0xD100_43FF,
            0x9000_1208,
            0x5280_0021,
            0x9108_0108,
            0x5280_03C0, // target at +0x10 (0x50)
            0x3400_0120,
            0xA8C1_7BFD,
            0xD65F_03C0,
        ];
        let mut cur_img = vec![0u8; 0x40];
        cur_img.extend_from_slice(&enc_words(&new_fn));
        cur_img.resize(0x100, 0);

        let mut logs = Vec::new();
        let out = write_cheats_folder_with_relocation(
            &root,
            tid,
            Some(cur_bid),
            Some(&ref_img),
            Some(&cur_img),
            &mut |l| logs.push(l.to_string()),
        )
        .unwrap()
        .expect("cheats-run folder should be created");

        let relocated_txt = fs::read_to_string(out.join(format!("{cur_bid}.txt"))).unwrap();
        assert_eq!(
            relocated_txt.trim_end_matches('\n'),
            "[60 FPS]\n04000000 00000050 52800780"
        );
        let enabled = fs::read_to_string(out.join(format!("{cur_bid}.enabled"))).unwrap();
        assert_eq!(enabled, "60 FPS\n");
        assert!(
            logs.iter().any(|l| l.contains(&format!(
                "mods: relocated 1 cheat site(s) from {old_bid} -> {cur_bid} (0 ambiguous, 0 missing)"
            ))),
            "unexpected logs: {logs:?}"
        );
        // the sheet's report: one file, relocated, one section kept, none set aside
        let report = fs::read_to_string(gdir.join(crate::CHEATS_REPORT_NAME)).unwrap();
        let row: Vec<&str> = report.trim_end().split('\t').collect();
        assert_eq!(
            (row[0], row[2], row[3], row[4], row[5]),
            ("fps_mod", old_bid, "relocated", "1", "0"),
            "{report}"
        );

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn partial_section_relocation_skips_incomplete_section_and_emits_resolved_section() {
        let root = std::env::temp_dir().join(format!(
            "ibuilder_mods_boot_partial_sec_test_{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&root);
        let tid = "0100000000010000";
        let gdir = game_dir(&root, tid);
        let cheat_dir = mods_dir(&root, tid).join("fps_mod").join("cheats");
        fs::create_dir_all(&cheat_dir).unwrap();
        fs::create_dir_all(gdir.join("mods-ref")).unwrap();
        fs::create_dir_all(root.join("extract/ExeFS")).unwrap();
        fs::write(
            gdir.join(STATE_NAME),
            "mod\tfps_mod\t1\ncheat\tfps_mod\tGood Section\t1\ncheat\tfps_mod\tPartial Section\t1\n",
        )
        .unwrap();

        let old_bid = "1111222233334444";
        let cur_bid = "AAAABBBBCCCCDDDD";
        fs::write(
            gdir.join(crate::BUILD_IDS_NAME),
            format!("main\t{cur_bid}\n"),
        )
        .unwrap();

        // Good Section: 1 site at 0x30 (resolved in cur_img at 0x50).
        // Partial Section: 1 site at 0x30 (resolved) + 1 site at 0x90 (not present in cur_img -> NotFound).
        fs::write(
            cheat_dir.join(format!("{old_bid}.txt")),
            "[Good Section]\n04000000 00000030 52800780\n[Partial Section]\n04000000 00000030 52800780\n04000000 00000090 52800780\n",
        )
        .unwrap();

        let old_fn = [
            0xD100_43FF,
            0x9000_0088,
            0x5280_0021,
            0x9100_4108,
            0x5280_03C0, // target at +0x10 (0x30)
            0x3400_0040,
            0xA8C1_7BFD,
            0xD65F_03C0,
        ];
        let mut ref_img = vec![0u8; 0x20];
        ref_img.extend_from_slice(&enc_words(&old_fn));
        // Second distinct function at 0x80..0xA0 for site 0x90 that won't exist in cur_img.
        ref_img.resize(0x80, 0);
        let missing_fn = [
            0xD100_83FF,
            0x9000_0109,
            0x5280_0042,
            0x9100_8129,
            0x5280_07E0, // at 0x90
            0x3400_0080,
            0xA8C2_7BFD,
            0xD65F_03C0,
        ];
        ref_img.extend_from_slice(&enc_words(&missing_fn));
        fs::write(
            gdir.join("mods-ref").join(format!("{old_bid}.bin")),
            &ref_img,
        )
        .unwrap();

        let new_fn = [
            0xD100_43FF,
            0x9000_1208,
            0x5280_0021,
            0x9108_0108,
            0x5280_03C0, // target at +0x10 (0x50)
            0x3400_0120,
            0xA8C1_7BFD,
            0xD65F_03C0,
        ];
        let mut cur_img = vec![0u8; 0x40];
        cur_img.extend_from_slice(&enc_words(&new_fn));
        cur_img.resize(0x100, 0);
        fs::write(root.join("extract/ExeFS/main"), &cur_img).unwrap();

        let mut env = BTreeMap::new();
        let mut logs = Vec::new();
        let applied = apply_boot(&root, tid, &mut |l| logs.push(l.to_string()), &mut env).unwrap();
        assert!(applied.iter().any(|(k, _)| k == "DM_CHEATS"));

        let out = gdir.join(CHEATS_DIR);
        let relocated_txt = fs::read_to_string(out.join(format!("{cur_bid}.txt"))).unwrap();
        assert_eq!(
            relocated_txt.trim_end_matches('\n'),
            "[Good Section]\n04000000 00000050 52800780"
        );
        assert!(
            !relocated_txt.contains("Partial Section"),
            "incomplete section must not be emitted: {relocated_txt}"
        );
        assert!(
            !relocated_txt.contains("00000090"),
            "stale offset must not be emitted: {relocated_txt}"
        );
        let enabled = fs::read_to_string(out.join(format!("{cur_bid}.enabled"))).unwrap();
        assert_eq!(enabled, "Good Section\n");
        // one section kept, the incomplete one set aside: the sheet says so
        let report = fs::read_to_string(gdir.join(crate::CHEATS_REPORT_NAME)).unwrap();
        let row: Vec<&str> = report.trim_end().split('\t').collect();
        assert_eq!(
            (row[3], row[4], row[5]),
            ("relocated", "1", "1"),
            "{report}"
        );

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn full_64_hex_build_ids_txt_matches_16_hex_cheat_and_relocates_to_16_hex() {
        let root = std::env::temp_dir().join(format!(
            "ibuilder_mods_boot_64hex_bid_test_{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&root);
        let tid = "0100000000010000";
        let gdir = game_dir(&root, tid);
        let cheat_dir = mods_dir(&root, tid).join("fps_mod").join("cheats");
        fs::create_dir_all(&cheat_dir).unwrap();
        fs::write(
            gdir.join(STATE_NAME),
            "mod\tfps_mod\t1\ncheat\tfps_mod\t60 FPS\t1\n",
        )
        .unwrap();

        // chain.rs writes 64-hex (32-byte) NSO build ids to build_ids.txt.
        let full_bid = "aaaabbbbccccdddd1111222233334444555566667777888899990000abcdef12";
        let short_bid = "AAAABBBBCCCCDDDD";
        fs::write(
            gdir.join(crate::BUILD_IDS_NAME),
            format!("main\t{full_bid}\n"),
        )
        .unwrap();
        assert_eq!(
            read_current_main_bid(&root, tid).as_deref(),
            Some(short_bid)
        );

        // Exact match: 16-hex cheat file matches the 64-hex build_ids.txt entry.
        fs::write(
            cheat_dir.join(format!("{short_bid}.txt")),
            "[60 FPS]\n04000000 00000030 52800780\n",
        )
        .unwrap();
        let mut env = BTreeMap::new();
        let mut logs = Vec::new();
        let applied = apply_boot(&root, tid, &mut |l| logs.push(l.to_string()), &mut env).unwrap();
        assert!(applied.iter().any(|(k, _)| k == "DM_CHEATS"));
        let report = fs::read_to_string(gdir.join(crate::CHEATS_REPORT_NAME)).unwrap();
        let row: Vec<&str> = report.trim_end().split('\t').collect();
        assert_eq!(
            (row[0], row[2], row[3], row[4], row[5]),
            ("fps_mod", short_bid, "exact", "1", "0"),
            "64-hex build_ids.txt must match 16-hex cheat file as exact: {report}"
        );

        // Passing a 64-hex current_main_bid directly also normalizes to 16 hex for relocation output.
        fs::remove_file(cheat_dir.join(format!("{short_bid}.txt"))).unwrap();
        let old_bid = "1111222233334444";
        fs::write(
            cheat_dir.join(format!("{old_bid}.txt")),
            "[60 FPS]\n04000000 00000030 52800780\n",
        )
        .unwrap();
        let old_fn = [
            0xD100_43FF,
            0x9000_0088,
            0x5280_0021,
            0x9100_4108,
            0x5280_03C0,
            0x3400_0040,
            0xA8C1_7BFD,
            0xD65F_03C0,
        ];
        let mut ref_img = vec![0u8; 0x20];
        ref_img.extend_from_slice(&enc_words(&old_fn));
        let new_fn = [
            0xD100_43FF,
            0x9000_1208,
            0x5280_0021,
            0x9108_0108,
            0x5280_03C0,
            0x3400_0120,
            0xA8C1_7BFD,
            0xD65F_03C0,
        ];
        let mut cur_img = vec![0u8; 0x40];
        cur_img.extend_from_slice(&enc_words(&new_fn));
        cur_img.resize(0x100, 0);

        let out = write_cheats_folder_with_relocation(
            &root,
            tid,
            Some(full_bid),
            Some(&ref_img),
            Some(&cur_img),
            &mut |_| {},
        )
        .unwrap()
        .expect("cheats-run folder should be created");
        assert!(
            out.join(format!("{short_bid}.txt")).is_file(),
            "relocated cheat file must be named with 16 uppercase hex digits"
        );
        assert!(
            !out.join(format!("{}.txt", full_bid.to_ascii_uppercase()))
                .exists(),
            "must not emit a 64-hex cheat filename"
        );

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn relocation_preserves_master_sections_and_isolates_failures() {
        // G-4.2: `{Master}` blocks are section boundaries in `split_cheat_sections`,
        // kept when they have no failed site (even with only non-address opcodes),
        // relocated when they contain Main-relative sites, and never merged with adjacent `[toggle]` sections.
        let text =
            "{Master Code}\n40000000 00000000 00000001\n[60 FPS]\n04000000 00000030 52800780\n";
        let parts = split_cheat_sections(text);
        assert_eq!(
            parts,
            vec![
                "{Master Code}\n40000000 00000000 00000001",
                "[60 FPS]\n04000000 00000030 52800780\n",
            ],
            "leading {{Master}} must not be dropped by split_cheat_sections"
        );
        assert_eq!(
            cheat_sections(text),
            vec!["60 FPS"],
            "cheat_sections must still list only [toggle] sections, never {{Master}}"
        );

        let root = std::env::temp_dir().join(format!(
            "ibuilder_mods_boot_master_reloc_test_{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&root);
        let tid = "0100000000010000";
        let gdir = game_dir(&root, tid);
        let cheat_dir = mods_dir(&root, tid).join("fps_mod").join("cheats");
        fs::create_dir_all(&cheat_dir).unwrap();
        fs::write(
            gdir.join(STATE_NAME),
            "mod\tfps_mod\t1\ncheat\tfps_mod\t60 FPS\t1\n",
        )
        .unwrap();

        let old_bid = "1111222233334444";
        let cur_bid = "AAAABBBBCCCCDDDD";
        // Case 1: leading non-address {Master Code} + relocatable [60 FPS] + trailing broken {Broken Master}
        fs::write(
            cheat_dir.join(format!("{old_bid}.txt")),
            concat!(
                "{Master Code}\n",
                "40000000 00000000 00000001\n",
                "{Master Patch}\n",
                "04000000 00000030 52800780\n",
                "[60 FPS]\n",
                "04000000 00000030 52800780\n",
                "{Broken Master}\n",
                "04000000 00000090 52800780\n",
            ),
        )
        .unwrap();

        let old_fn = [
            0xD100_43FF,
            0x9000_0088,
            0x5280_0021,
            0x9100_4108,
            0x5280_03C0, // target at +0x10 (0x30)
            0x3400_0040,
            0xA8C1_7BFD,
            0xD65F_03C0,
        ];
        let mut ref_img = vec![0u8; 0x20];
        ref_img.extend_from_slice(&enc_words(&old_fn));
        ref_img.resize(0x80, 0);
        let missing_fn = [
            0xD100_83FF,
            0x9000_0109,
            0x5280_0042,
            0x9100_8129,
            0x5280_07E0, // at 0x90 (missing in cur_img)
            0x3400_0080,
            0xA8C2_7BFD,
            0xD65F_03C0,
        ];
        ref_img.extend_from_slice(&enc_words(&missing_fn));

        let new_fn = [
            0xD100_43FF,
            0x9000_1208,
            0x5280_0021,
            0x9108_0108,
            0x5280_03C0, // target at +0x10 (0x50)
            0x3400_0120,
            0xA8C1_7BFD,
            0xD65F_03C0,
        ];
        let mut cur_img = vec![0u8; 0x40];
        cur_img.extend_from_slice(&enc_words(&new_fn));
        cur_img.resize(0x100, 0);

        let out = write_cheats_folder_with_relocation(
            &root,
            tid,
            Some(cur_bid),
            Some(&ref_img),
            Some(&cur_img),
            &mut |_| {},
        )
        .unwrap()
        .expect("cheats-run folder should be created");

        let relocated_txt = fs::read_to_string(out.join(format!("{cur_bid}.txt"))).unwrap();
        assert_eq!(
            relocated_txt.trim_end_matches('\n'),
            concat!(
                "{Master Code}\n",
                "40000000 00000000 00000001\n",
                "{Master Patch}\n",
                "04000000 00000050 52800780\n",
                "[60 FPS]\n",
                "04000000 00000050 52800780",
            )
        );
        assert!(
            !relocated_txt.contains("Broken Master") && !relocated_txt.contains("00000090"),
            "failed {{Master}} block must be set aside without poisoning [60 FPS]: {relocated_txt}"
        );
        let enabled = fs::read_to_string(out.join(format!("{cur_bid}.enabled"))).unwrap();
        assert_eq!(enabled, "60 FPS\n");
        let origin = fs::read_to_string(out.join(format!("{cur_bid}.origin.tsv"))).unwrap();
        assert_eq!(origin, "60 FPS\tfps_mod\t60 FPS\n");
        let report = fs::read_to_string(gdir.join(crate::CHEATS_REPORT_NAME)).unwrap();
        let row: Vec<&str> = report.trim_end().split('\t').collect();
        assert_eq!(
            (row[3], row[4], row[5]),
            ("relocated", "3", "1"),
            "3 kept (2 master + 1 toggle), 1 broken master set aside: {report}"
        );

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn unrelocatable_main_opcodes_set_aside_master_and_toggle_sections() {
        let root = std::env::temp_dir().join(format!(
            "ibuilder_mods_boot_unreloc_main_test_{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&root);
        let tid = "0100000000010001";
        let gdir = game_dir(&root, tid);
        let cheat_dir = mods_dir(&root, tid).join("ptr_mod").join("cheats");
        fs::create_dir_all(&cheat_dir).unwrap();
        fs::write(
            gdir.join(STATE_NAME),
            "mod\tptr_mod\t1\ncheat\tptr_mod\tMixed Toggle\t1\ncheat\tptr_mod\t60 FPS\t1\n",
        )
        .unwrap();

        let old_bid = "1111222233334444";
        let cur_bid = "AAAABBBBCCCCDDDD";
        fs::write(
            cheat_dir.join(format!("{old_bid}.txt")),
            concat!(
                "{Master Ptr}\n",
                "580F0000 00000030\n",
                "640F0000 00000000 00000001\n",
                "{Master Heap}\n",
                "581F0000 00000030\n",
                "640F0000 00000000 00000001\n",
                "[Mixed Toggle]\n",
                "04000000 00000030 52800780\n",
                "580F0000 00000030\n",
                "[60 FPS]\n",
                "04000000 00000030 52800780\n",
            ),
        )
        .unwrap();

        let old_fn = [
            0xD100_43FF,
            0x9000_0088,
            0x5280_0021,
            0x9100_4108,
            0x5280_03C0, // target at +0x10 (0x30)
            0x3400_0040,
            0xA8C1_7BFD,
            0xD65F_03C0,
        ];
        let mut ref_img = vec![0u8; 0x20];
        ref_img.extend_from_slice(&enc_words(&old_fn));
        ref_img.resize(0x80, 0);

        let new_fn = [
            0xD100_43FF,
            0x9000_1208,
            0x5280_0021,
            0x9108_0108,
            0x5280_03C0, // target at +0x10 (0x50)
            0x3400_0120,
            0xA8C1_7BFD,
            0xD65F_03C0,
        ];
        let mut cur_img = vec![0u8; 0x40];
        cur_img.extend_from_slice(&enc_words(&new_fn));
        cur_img.resize(0x100, 0);

        let mut logs = Vec::new();
        let out = write_cheats_folder_with_relocation(
            &root,
            tid,
            Some(cur_bid),
            Some(&ref_img),
            Some(&cur_img),
            &mut |line| logs.push(line.to_string()),
        )
        .unwrap()
        .expect("cheats-run folder should be created");

        let relocated_txt = fs::read_to_string(out.join(format!("{cur_bid}.txt"))).unwrap();
        assert_eq!(
            relocated_txt.trim_end_matches('\n'),
            concat!(
                "{Master Heap}\n",
                "581F0000 00000030\n",
                "640F0000 00000000 00000001\n",
                "[60 FPS]\n",
                "04000000 00000050 52800780",
            )
        );
        assert!(
            !relocated_txt.contains("580F0000")
                && !relocated_txt.contains("Master Ptr")
                && !relocated_txt.contains("Mixed Toggle"),
            "sections with unrelocatable Main opcodes must not be emitted: {relocated_txt}"
        );
        let report = fs::read_to_string(gdir.join(crate::CHEATS_REPORT_NAME)).unwrap();
        let row: Vec<&str> = report.trim_end().split('\t').collect();
        assert_eq!(
            (row[3], row[4], row[5]),
            ("relocated", "2", "2"),
            "2 kept (Master Heap + 60 FPS), 2 set aside (Master Ptr + Mixed Toggle): {report}"
        );
        assert!(
            logs.iter().any(|l| l.contains("2 missing")),
            "relocation log must count unrelocatable Main sites as missing: {logs:?}"
        );

        let _ = fs::remove_dir_all(&root);
    }
}

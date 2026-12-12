import Foundation
import UIKit

/// Everything the app asks of the Rust core, and nothing else: the FFI in
/// crates/ibuilder-ffi/include/ibuilder.h is the only door.  No game logic lives here.
enum Engine {
    static let fm = FileManager.default

    // MARK: - Where the chain works

    /// The writable root every chain file lives under. On a TV there is no Documents
    /// directory: `.documentDirectory` there is not a place the app can rely on writing
    /// (the exported player wrote `gameapp.config` through it and the chain still
    /// returned rc=2, "no extract_out", on device), so a TV uses Caches explicitly --
    /// the one writable directory tvOS guarantees. iOS is unchanged.
    static var documents: URL {
        if DeviceCompat.isTV {
            return fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        }
        return fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// Every root a `gameapp.config` may be looked for under, the primary first:
    /// `documents`, then Caches and the raw `.documentDirectory` when they differ.
    /// The config is mirrored to all of them (ChainRunner.writeConfig) and the C shim
    /// probes them in the same spirit, so writer and reader cannot disagree about
    /// where the config is on any platform.
    static var configRoots: [URL] {
        var roots: [URL] = []
        for url in [documents,
                    fm.urls(for: .cachesDirectory, in: .userDomainMask)[0],
                    fm.urls(for: .documentDirectory, in: .userDomainMask)[0]]
        where !roots.contains(where: { $0.path == url.path }) {
            roots.append(url)
        }
        return roots
    }

    static var gamesDir: URL { documents.appendingPathComponent("games", isDirectory: true) }
    static var importsDir: URL { documents.appendingPathComponent("imports", isDirectory: true) }
    /// The folder the user can drop games into from the Files app when a picker refuses the type.
    /// The user-visible drop folder is the one that already existed: `Documents/games/` also holds the
    /// built probes as `<TitleID>/` subfolders, so a dump dropped at its root and a built game live
    /// side by side, in a single place.  (A second folder differing only by case would be invisible
    /// from inside the sandbox on a case-sensitive volume.)
    static var gamesRootDir: URL { gamesDir }
    static var keysURL: URL { documents.appendingPathComponent("prod.keys") }
    static var keysPresent: Bool { fm.fileExists(atPath: keysURL.path) }

    /// `prod.keys` as far as the UI needs it: how many keys the file holds and its size.  The parsing
    /// that matters (case-insensitive names, generation derivation) lives in `crates/hc-keys`; this is
    /// only a status line, so it counts the `name = hex` lines and says nothing about them.
    static var keyCount: Int {
        guard let text = try? String(contentsOf: keysURL, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n").reduce(into: 0) { count, line in
            let body = line.split(separator: "#", maxSplits: 1).first ?? ""
            guard let (name, value) = body.split(separator: "=", maxSplits: 1).first.map({ ($0, body) }),
                  !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            let hex = value.split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""
            let clean = hex.trimmingCharacters(in: .whitespaces)
            if (clean.count == 32 || clean.count == 64), clean.allSatisfy({ $0.isHexDigit }) { count += 1 }
        }
    }

    /// Whether `ibuilder_direct_set_keys` took `Documents/prod.keys` in this process.
    static let prodKeysDidChange = Notification.Name("ibuildernx.prodKeysDidChange")
    private static let keysLock = NSLock()
    private static var directKeysLoaded = false
    /// The (size, mtime) of the `prod.keys` that `ibuilder_direct_set_keys` took: another one (replaced through Files) is loaded again.
    private static var directKeysStamp: KeysStamp?
    private static var nroDirsSet = false

    struct KeysStamp: Equatable {
        let size: Int64
        let mtime: TimeInterval
    }

    /// `prod.keys`' (size, mtime), nil when there is none.
    static func keysStamp() -> KeysStamp? {
        guard let a = try? fm.attributesOfItem(atPath: keysURL.path) else { return nil }
        return KeysStamp(size: (a[.size] as? NSNumber)?.int64Value ?? 0,
                         mtime: (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
    }

    /// DirectArchive for `.nsp`/`.xci` (docs/DIRECT-ARCHIVE.md): the host reads a game's RomFS out of
    /// its container through the app's seam (`ibuilder_hyper_fs_ops`), and those mounts decrypt with
    /// these keys, held in the Rust heap only.  Loaded once per launch, before any build or boot; asked
    /// again while it has not succeeded (a `prod.keys` dropped in after the launch) and when the file is not the
    /// one loaded (another size or date: replaced through Files).  The log names the file, never a key.
    @discardableResult
    static func loadDirectKeys(reason: String, force: Bool = false) -> Bool {
        keysLock.lock()
        defer { keysLock.unlock() }
        // where the host finds a game's pre-compiled .nro modules: needs no key, so it is set once, before the guard below (a .nup game has no keys)
        if !nroDirsSet {
            nroDirsSet = true
            _ = documents.path.withCString { docs in
                Bundle.main.bundlePath.withCString { bundle in
                    ibuilder_direct_set_nro_dirs(docs, bundle)
                }
            }
        }
        // a prod.keys replaced since it was loaded is loaded again; one deleted leaves the loaded keys in place
        let stamp = keysStamp()
        if force || (stamp != nil && stamp != directKeysStamp) { directKeysLoaded = false }
        if directKeysLoaded { return true }
        guard keysPresent else {
            NSLog("[DirectArchive] %@: no Documents/prod.keys yet: a .nsp/.xci game mounted in place cannot be read until it is there", reason)
            return false
        }
        let rc = keysURL.path.withCString { ibuilder_direct_set_keys($0) }
        if rc == 0 {
            directKeysLoaded = true
            directKeysStamp = stamp
            NSLog("[DirectArchive] %@: keys loaded from Documents/prod.keys (for the mounts of this process; never logged, never written)", reason)
        } else {
            NSLog("[DirectArchive] %@: ibuilder_direct_set_keys failed (%d): %@", reason, rc, lastError())
        }
        return directKeysLoaded
    }

    /// The in-app import of a `prod.keys` (Réglages, the exported game's player): `data` replaces `Documents/prod.keys` only once
    /// the engine has taken it.  It is written to `prod.keys.part` beside it and loaded from there (`Keys::parse` refuses a whole
    /// file for one bad line, a truncated last line or a line without `=`, and `ibuilder_direct_set_keys` then keeps the keys it
    /// had), then renamed over the old file.  Refused: the old file and its keys stay, and the error says so.
    static func installProdKeys(_ data: Data, reason: String) throws {
        let part = documents.appendingPathComponent("prod.keys.part")
        defer { try? fm.removeItem(at: part) }
        var rc: Int32 = -1
        var renameErrno: Int32 = 0
        do {
            keysLock.lock()
            defer { keysLock.unlock() }
            try? fm.removeItem(at: part)
            try data.write(to: part)
            rc = part.path.withCString { ibuilder_direct_set_keys($0) }
            if rc == 0, rename(part.path, keysURL.path) != 0 { renameErrno = errno }
        }
        guard rc == 0 else {
            NSLog("[DirectArchive] %@: prod.keys refused (%d), the previous file and keys stay: %@", reason, rc, lastError())
            throw NSError(domain: "ProdKeys", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: String(localized: "prod.keys refusé par le moteur : vérifie le fichier et réessaie.")])
        }
        // the engine holds the new keys: loaded again from their final place (and its stamp kept), or from the old file when the rename failed
        loadDirectKeys(reason: reason, force: true)
        if renameErrno != 0 { throw POSIXError(POSIXErrorCode(rawValue: renameErrno) ?? .EIO) }
    }

    /// Documents in the Files app: where `prod.keys` goes (a file with no in-app importer by design,
    /// so nothing is ever copied twice for a 2 KB file).
    static func openDocumentsInFiles() {
        let path = documents.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? documents.path
        if let deep = URL(string: "shareddocuments://\(path)"), UIApplication.shared.canOpenURL(deep) {
            UIApplication.shared.open(deep)
        } else if let root = URL(string: "shareddocuments://") {
            UIApplication.shared.open(root)
        }
    }

    static func prepareDocuments() {
        for d in [gamesDir, importsDir, gamesRootDir] {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        // Verrou #27: the keys and the builds must not be re-keyed when the screen locks.
        try? fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: documents.path)
    }

    /// What `enterDocuments` found, kept for the `.diag` trace `EnvFile` writes.
    static var cwdReport = "cwd: not initialised"

    /// `chdir(Documents)`.  On a non-jailbroken iOS the process starts with cwd `/` (read-only) and
    /// the engine's C parser resolves neither `$HOME` nor `~`: a relative path would fail.  Must run
    /// before the first call into the engine (and before `EnvFile.apply`).
    @discardableResult
    static func enterDocuments() -> Bool {
        let before = fm.currentDirectoryPath
        let ok = fm.changeCurrentDirectoryPath(documents.path)
        let after = fm.currentDirectoryPath
        NSLog("[env] chdir Documents: %@ (cwd %@ -> %@)", ok ? "ok" : "ECHEC", before, after)
        cwdReport = "cwd: \(after) (chdir \(ok ? "ok" : "ECHEC"), before: \(before))"
        return ok
    }

    // MARK: - Identity of the library

    static var version: String { String(cString: ibuilder_version()) }
    static var abi: UInt32 { ibuilder_abi_version() }

    static var memoryLine: String {
        text { ibuilder_mem_line(documents.path, $0, $1) }
    }

    static var freeBytes: Int64 { ibuilder_free_bytes(documents.path) }

    // MARK: - HyperExperimentalFlags (per game, owned by the Rust core)

    /// What the app may say about a flag: the three states of `hc_flags::Verdict`, and nothing else.
    /// "Écarté" is a dated decision with a reason, not a promise postponed.
    enum FlagState: Hashable {
        /// The flag sets at least one switch the engine reads.
        case wired
        /// No switch exists yet: the engine still has to grow one.
        case pending
        /// Closed, with the sentence to print (a second cache for 76 000 shaders; NVN draws already
        /// covered).  It sets no switch, now or later.
        case discarded(String)

        var label: String {
            switch self {
            case .wired: String(localized: "câblé")
            case .pending: String(localized: "à câbler")
            case .discarded: String(localized: "écarté")
            }
        }

        var isDiscarded: Bool {
            if case .discarded = self { return true }
            return false
        }
    }

    struct Toggle: Identifiable, Hashable {
        let bit: UInt32
        let name: String
        var state: FlagState = .pending
        var id: UInt32 { bit }

        var title: String {
            switch name {
            case "HYPER_EXP_MEMORYLESS_2FRAME": "Memoryless (2 frames)"
            case "HYPER_EXP_METALFX_UPSCALER": "MetalFX spatial"
            case "HYPER_EXP_SMART_MIP_DROP_8GB": String(localized: "Smart mip-drop (8 Go)")
            case "HYPER_EXP_BYPASS_NEURAL_UPSCALE": String(localized: "Remplacer l'upscaler neural")
            case "HYPER_EXP_FUNC_CONST_FOLDING": "Function constants"
            case "HYPER_EXP_UMA_ZERO_COPY_64K": String(localized: "UMA zéro-copie (64 Kio)")
            case "HYPER_EXP_VM_REMAP_16K_ONLY": String(localized: "vm_remap 16 Kio")
            case "HYPER_EXP_MTL_BINDLESS_TIER2": "Bindless tier 2"
            case "HYPER_EXP_NV2MSL_COMPILER": String(localized: "Compilateur hc-nv2msl")
            case "HYPER_EXP_INDIRECT_CMD_BUFFER": "Indirect command buffers"
            default: name
            }
        }

        var detail: String {
            switch name {
            case "HYPER_EXP_MEMORYLESS_2FRAME": String(localized: "Cibles de profondeur sans mémoire RAM et fusion MSAA (DM_NVN_MEMLESS=1, DM_NVN_MS_FUSE=1).")
            case "HYPER_EXP_METALFX_UPSCALER": String(localized: "Agrandit l'image avec MetalFX au plus près de l'écran ; si la surface ne suit pas, repasse par un chemin indirect.")
            case "HYPER_EXP_SMART_MIP_DROP_8GB": String(localized: "Saute le niveau mip 0 des grandes textures pour économiser la RAM GPU (DM_NVN_TEX_MIP_SKIP=1).")
            case "HYPER_EXP_BYPASS_NEURAL_UPSCALE": String(localized: "Remplace l'upscaler neuronal du jeu (NDSR) par MetalFX spatial (DM_UPSCALER=metalfx).")
            case "HYPER_EXP_FUNC_CONST_FOLDING": String(localized: "Replie l'état de pipeline dans les constantes Metal.")
            case "HYPER_EXP_UMA_ZERO_COPY_64K": String(localized: "bytesNoCopy ≥ 64 Kio + quarantaine MTLSharedEvent.")
            case "HYPER_EXP_VM_REMAP_16K_ONLY": String(localized: "vm_remap seulement si src/dst/taille sont alignés 16 Kio.")
            case "HYPER_EXP_MTL_BINDLESS_TIER2": String(localized: "Argument buffers tier 2 et second cache de shaders (bindless_v1).")
            case "HYPER_EXP_NV2MSL_COMPILER": String(localized: "Décodeur Rust optionnel de NVN2 en MSL.")
            case "HYPER_EXP_INDIRECT_CMD_BUFFER": String(localized: "ICB GPU-driven, à la place des draws indirects actuels.")
            default: ""
            }
        }

        /// The one line under a flag that says what it is worth *today*: the switches it sets, or the
        /// reason it was closed.  The Build screen prints it verbatim, so the UI cannot drift from
        /// `hc_flags::ENGINE_ENV` / `DISCARDED`.
        var statusLine: String {
            switch state {
            case .wired:
                let env = Engine.engineEnv(word: bit).map { "\($0.0)=\($0.1)" }.joined(separator: " ")
                let switches = env.isEmpty ? String(localized: "commutateur inchangé") : env
                return String(localized: "câblé · \(switches)")
            case .pending:
                return String(localized: "à câbler · aucun commutateur moteur ne lit ce drapeau")
            case .discarded(let why):
                return String(localized: "écarté · \(why)")
            }
        }
    }

    /// The toggles, each with the verdict the Rust core owns (`hc_flags::verdict`).  The app never
    /// infers "wired" from a switch name: `ibuilder_flags_statuses` is the only source.
    static var flagsCatalogue: [Toggle] {
        let raw = text { ibuilder_flags_statuses($0, $1) }
        return raw.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count == 4,
                  let bit = UInt32(parts[0].dropFirst(2), radix: 16) else { return nil }
            let name = String(parts[1])
            guard name != "HYPER_EXP_DEFAULT" else { return nil }
            let reason = String(parts[3])
            let state: FlagState
            switch parts[2] {
            case "wired": state = .wired
            case "discarded": state = .discarded(reason)
            default: state = .pending
            }
            return Toggle(bit: bit, name: name, state: state)
        }
    }

    static func gameDir(_ titleId: String) -> URL {
        gamesDir.appendingPathComponent(titleId, isDirectory: true)
    }

    static func flags(titleId: String) -> UInt32 {
        var word: UInt32 = 0
        let rc = gameDir(titleId).path.withCString { ibuilder_flags_load($0, &word) }
        return rc == 0 ? word : 0
    }

    @discardableResult
    static func setFlags(titleId: String, word: UInt32) -> Int32 {
        gameDir(titleId).path.withCString { ibuilder_flags_save($0, word) }
    }

    /// Which switch of the engine a flag actually drives — and nothing else.  The table lives in
    /// Rust (`hc_flags::ENGINE_ENV`, with tests), so the app, the FFI and the documentation cannot
    /// drift; a flag whose switch does not exist yet yields nothing here rather than being mapped
    /// onto something that looks similar (`docs/ENGINE-ACCEL.md`).
    static func engineEnv(word: UInt32) -> [(String, String)] {
        text { ibuilder_flags_engine_env(word, $0, $1) }
            .split(separator: "\n")
            .compactMap { line in
                guard let eq = line.firstIndex(of: "=") else { return nil }
                let name = String(line[line.startIndex..<eq])
                let value = String(line[line.index(after: eq)...])
                return name.isEmpty ? nil : (name, value)
            }
    }

    /// The flags that are still waiting for an engine switch, by name: the app must not pretend
    /// otherwise.  A **closed** flag is not here — it is not waiting for anything (see
    /// `discardedFlags`), and `hc_flags::verdict` is what tells the two apart.
    static func unwiredFlags(word: UInt32) -> [String] {
        // `toggle.bit` is the mask itself, not an index.
        flagsCatalogue
            .filter { word & $0.bit != 0 && $0.state == .pending }
            .map(\.name)
    }

    /// The flags whose accelerator was decided against, with the reason to print, for the flags this
    /// game actually has on.  Turning one on is inert — the reason says why — and never "bientôt".
    static func discardedFlags(word: UInt32) -> [(name: String, reason: String)] {
        flagsCatalogue.compactMap { toggle in
            guard word & toggle.bit != 0, case .discarded(let why) = toggle.state else { return nil }
            return (toggle.name, why)
        }
    }

    /// Whether this flag word asks for MetalFX's present scaler.  It is the condition of the run's
    /// present path: A1 keeps the drawable `framebufferOnly`, A2 needs it readable.
    static func metalFXActive(word: UInt32, gameID: String? = nil) -> Bool {
        // MetalFX does not exist on tvOS: never ask the host for its present scaler there,
        // whatever the game's settings or flags say.
        if DeviceCompat.isTV { return false }
        if let gid = gameID, !gid.isEmpty {
            if let up = GameSettingsFile.effective(gid, "upscaler")?.value {
                return up.hasPrefix("metalfx_")
            }
            if let fg = GameSettingsFile.effective(gid, "framegen")?.value, fg == "perf" || fg == "ultra" {
                return true
            }
        }
        guard let toggle = flagsCatalogue.first(where: { $0.name == "HYPER_EXP_METALFX_UPSCALER" }),
              word & toggle.bit != 0 else { return false }
        return toggle.state == .wired
            && engineEnv(word: toggle.bit).contains { $0.0 == "DM_PRESENT_UPSCALE" && $0.1 == "metalfx" }
    }

    /// The mode a run asks for, before the surface has a say: `off` when the flag is not on, else
    /// `-mfxMode a1|a2|off` / `IBUILDER_MFX_MODE`, defaulting to A1 (the recommended geometry).
    /// The surface can still demote A2 to A1 (`GameLayerRegistry.refresh(for:)`), never the reverse.
    static func metalFXRequestedMode(word: UInt32, gameID: String? = nil) -> MetalFXMode {
        guard metalFXActive(word: word, gameID: gameID) else { return .off }
        return MetalFXMode.fromProcess()
    }

    /// The switches a run must set, with the present path's geometry explicit: A1 writes the private
    /// `mfxOutTex` and adds `DM_FX_DIRECT=0` (the present pass after the scaler), A2 writes the
    /// drawable and adds `DM_FX_DIRECT=1`.  `DM_NVN_MFX_DIRECT` stays 1 — it selects the scaler's
    /// *input* format, not where its output goes, and A1 no longer demotes it (that was the old
    /// fallback, which conflated the two).
    /// `journal: false` asks the same question without the run log's two MetalFX lines (the Médecin automatique asks it of each flag while no
    /// run is under way: System/FlagDoctor.swift).
    @MainActor
    static func engineEnvForRun(word: UInt32, gameID: String? = nil, journal: Bool = true) -> [(String, String)] {
        let env = engineEnv(word: word)
        guard metalFXActive(word: word, gameID: gameID) else { return env }
        let plan = GameLayerRegistry.resolvedPlan(word: word, gameID: gameID)
        guard plan.mode != .off else {
            if journal { RunJournal.app("MetalFX : refusé — \(plan.reason)") }
            return env.filter { $0.0 != "DM_PRESENT_UPSCALE" }
        }
        if journal { RunJournal.app("MetalFX : \(plan.mode.label) — \(plan.reason)") }
        let overridden = Set(plan.engineEnv.map(\.0))
        var out = env.filter { !overridden.contains($0.0) }
        out.append(contentsOf: plan.engineEnv)
        return out
    }

    /// The row of the game's settings (`settings.tsv`, or the profile's value for it) that decides each switch a flag can set.
    /// The core applies « the environment already names it: it wins » (`apply_game_settings`, `apply_preset`, `apply_env_files`), and the flags' switches are in the
    /// environment before the core runs: a flag would silently beat the player's explicit row, their profile and `env.txt`.  A flag is only a default, so it stands down
    /// for any switch one of those has an opinion about.
    private static let settingsRowsOfSwitch: [String: [String]] = [
        "DM_NVN_MEMLESS": ["memless"],
        "DM_NVN_MS_FUSE": ["memless"],
        "DM_NVN_TEX_MIP_SKIP": ["mip_skip"],
        "DM_PRESENT_UPSCALE": ["upscaler"],
        "DM_UPSCALER": ["upscaler"],
    ]

    /// `engineEnvForRun`, minus what the player (a settings row, the game's profile) or `env.txt` already decided.  `skipped` names each dropped switch and who decided it.
    @MainActor
    static func acceleratorEnvForRun(word: UInt32, gameID: String? = nil, journal: Bool = true) -> (env: [(String, String)], skipped: [String]) {
        let envFile = Set(EnvFile.read().map(\.name))
        var kept: [(String, String)] = []
        var skipped: [String] = []
        for (name, value) in engineEnvForRun(word: word, gameID: gameID, journal: journal) {
            if envFile.contains(name) {
                skipped.append("\(name) (env.txt)")
            } else if let gid = gameID, !gid.isEmpty,
                      let hit = (settingsRowsOfSwitch[name] ?? []).lazy.compactMap({ row in GameSettingsFile.effective(gid, row).map { (row, $0) } }).first {
                skipped.append("\(name) (\(hit.1.fromProfile ? "profil" : "réglage") \(hit.0)=\(hit.1.value))")
            } else {
                kept.append((name, value))
            }
        }
        return (kept, skipped)
    }

    /// One line at launch: what each flag would set in the engine, which ones are still waiting, and
    /// which ones were decided against — with the reason.  `NSLog` so a simulator run
    /// (`-startTab Réglages`, no game needed) shows the truth in `xcrun simctl spawn booted log
    /// stream` — the check scripts/verify-ipa.sh cannot make.
    static func logAccelerators() {
        let catalogue = flagsCatalogue
        let wired = catalogue.compactMap { t -> String? in
            guard t.state == .wired else { return nil }
            let env = engineEnv(word: t.bit)
            return "\(t.name) -> " + env.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
        }
        let pending = catalogue.filter { $0.state == .pending }.map(\.name)
        let closed = catalogue.compactMap { t -> String? in
            guard case .discarded(let why) = t.state else { return nil }
            return "\(t.name) (\(why))"
        }
        NSLog("[accel] flags wired to engine switches: %@", wired.isEmpty ? "none" : wired.joined(separator: " | "))
        NSLog("[accel] flags with no engine switch yet: %@", pending.isEmpty ? "none" : pending.joined(separator: " "))
        NSLog("[accel] écarté : %@", closed.isEmpty ? "none" : closed.joined(separator: " | "))
        for toggle in catalogue where toggle.state.isDiscarded {
            NSLog("[accel] %@ is closed and sets no switch: %@", toggle.name, toggle.statusLine)
        }
    }

    static func cacheDir(word: UInt32) -> String {
        text { ibuilder_flags_cache_dir(word, $0, $1) }
    }

    // MARK: - A Switch 2 package's cover, read from the head of the file (no build, no keys)

    struct NupHead {
        let titleId: UInt64
        let icon: Data?
    }

    static func readNupHead(path: String) -> NupHead? {
        var titleId: UInt64 = 0
        let needed = path.withCString { ibuilder_nup_icon($0, nil, 0, &titleId) }
        guard needed >= 0 else { return nil }
        guard needed > 0 else { return NupHead(titleId: titleId, icon: nil) }
        var data = Data(count: Int(needed))
        let got = data.withUnsafeMutableBytes { raw -> Int32 in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return path.withCString { ibuilder_nup_icon($0, p, Int32(needed), &titleId) }
        }
        guard got == Int32(needed) else { return NupHead(titleId: titleId, icon: nil) }
        return NupHead(titleId: titleId, icon: data)
    }

    // MARK: - What a .nsp / .xci says it is (its content metas), read from its headers with the keys of loadDirectKeys

    /// The content metas of `path` (`ibuilder_content_meta`): container and NCA headers and the small meta sections only.  nil when the keys are not
    /// loaded or the file is not a readable container; an empty list when no meta could be decrypted.  Blocking: call it off the main thread.
    static func readContentMetas(path: String) -> [PackageMeta]? {
        var rc: Int32 = 0
        let out = path.withCString { p in text { buf, cap in rc = ibuilder_content_meta(p, buf, cap); return rc } }
        guard rc >= 0 else { return nil }
        return PackageMetaLogic.parse(out)
    }

    // MARK: - The buf/cap protocol of ibuilder.h, in one place

    static func text(_ call: (UnsafeMutablePointer<CChar>, Int32) -> Int32) -> String {
        var small = [CChar](repeating: 0, count: 512)
        let needed = small.withUnsafeMutableBufferPointer { call($0.baseAddress!, Int32($0.count)) }
        guard needed >= small.count else { return String(cString: small) }
        var big = [CChar](repeating: 0, count: Int(needed) + 1)
        _ = big.withUnsafeMutableBufferPointer { call($0.baseAddress!, Int32($0.count)) }
        return String(cString: big)
    }

    static func lastError() -> String {
        text { ibuilder_last_error($0, $1) }
    }

    /// The player's Quit.  By default the host tears itself down in this process (`ibuilder_quit_game_in_process`: audio, graphics, the guest's threads and its
    /// address space) and the player is back in the app: `onBackInApp` runs on the main actor once that is done.  The old way, the process ends
    /// (`quitGameGracefully`), when the player asked for it (Réglages › « Fermer l'app en quittant un jeu »), when this host has no teardown or no game is running
    /// here, or when the teardown has not come back in 20 s (a stuck teardown must not leave the player on a frozen game).
    @MainActor
    static func quitGame(onBackInApp: @escaping @MainActor () -> Void) {
        // the game screen's lifecycle events stop telling the host anything: its save flush and teardown below must not meet a background's save_sync_flush
        GameLifecycle.quitInProgress = true
        guard !UIPrefs.quitClosesApp else { quitGameGracefully(); return }
        // a second Quit (a double tap, the gear menu then the alert) while the first one tears down: the first one brings the player back
        guard inProcessQuit == nil else {
            RunJournal.app("partie quittée : un arrêt est déjà en cours, ce second Quitter ne fait rien")
            return
        }
        PerfMeter.shared.flushSessionSnapshot(sync: true)
        // The perf meter's 1 s timer and the scale governor call the host through pointers they cached: they stop before the host goes, not when the chain comes back after it
        PerfMeter.shared.stop()
        // The host's touch screen, motion and controllers stop first, on the main thread, as the engine's own quit does before its teardown
        // (`dm_gamepad_teardown` touches UIKit; the host's teardown does not do it, and the screen's views would keep reading a gone game).
        if let p = "dm_gamepad_teardown".withCString({ ibuilder_host_symbol($0) }) {
            unsafeBitCast(p, to: (@convention(c) () -> Void).self)()
        }
        let docs = documents.path
        let token = UUID()
        inProcessQuit = token
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(20))
            guard inProcessQuit == token else { return }
            RunJournal.app("le jeu ne s'est pas arrêté en 20 s dans l'app : l'app se ferme elle-même")
            if RunJournal.running { RunJournal.finish() }
            _exit(0)
        }
        Task.detached(priority: .userInitiated) {
            // the host's own save upload first, while it is still there (as « Appliquer et quitter » does)
            LiveSaveCopy.flushHostSaves(timeoutMs: 5_000)
            let rc = docs.withCString { ibuilder_quit_game_in_process($0) }
            await MainActor.run {
                guard inProcessQuit == token else { return }
                inProcessQuit = nil
                if rc == 0 {
                    RunJournal.app("partie quittée : moteur arrêté dans l'app, retour à iBuilderNX")
                    onBackInApp()
                } else {
                    RunJournal.app("partie quittée : ce moteur ne sait pas s'arrêter dans l'app, l'app se ferme")
                    quitGameGracefully()
                }
            }
        }
    }

    /// The Quit confirmation's words: what Quit does depends on Réglages › « Fermer l'app en quittant un jeu ».
    static var quitAlertTitle: String {
        UIPrefs.quitClosesApp ? String(localized: "Quitter ferme l'app") : String(localized: "Quitter le jeu")
    }
    static var quitAlertMessage: String {
        UIPrefs.quitClosesApp
            ? String(localized: "Le jeu s'arrête et l'app se ferme : iOS ne laisse pas une app se relancer seule. Un nouveau lancement repart du build déjà fait.")
            : String(localized: "Le jeu s'arrête et tu reviens dans iBuilderNX. Pour lancer un autre jeu ensuite, il faudra fermer puis rouvrir l'app.")
    }

    /// The in-process quit under way (its watchdog stands down when this changes).
    @MainActor private static var inProcessQuit: UUID?

    /// A game ran in this process: its host is spent (the player's Quit tore it down, or its entry point returned), and the engine cannot start
    /// another one until the app is opened again (the core refuses that boot too).
    static var engineSpentInProcess: Bool { ibuilder_host_spent() != 0 }

    /// The player's in-process Quit tore the host down (`Engine.quitGame`): a game that ended, not a failure.
    static var hostTornDownInProcess: Bool { ibuilder_host_torn_down() != 0 }

    /// Stops the running game via the host's graceful quit path and guarantees process termination
    /// after 12.0 s (strictly past `DM_QUIT_ARCH_MS + EXIT_LATE_MS = 10.5 s`) without dismissing the
    /// game cover.
    static func quitGameGracefully() {
        PerfMeter.shared.flushSessionSnapshot(sync: true)
        ibuilder_quit_game(documents.path)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12.0) {
            // the app ends the process itself: the game's run marker goes, or the next launch would judge this quit a kill
            // (« Appliquer et quitter » would then refuse its relaunch as a crash loop)
            if RunJournal.running {
                RunJournal.app("le jeu n'a pas quitté en 12 s : l'app se ferme elle-même")
                RunJournal.finish()
            }
            _exit(0)
        }
    }
}

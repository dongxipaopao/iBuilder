import Foundation
import SwiftUI

/// Runs the Rust chain (`ibuilder_run_chain`) on a thread of its own and streams its log lines.
///
/// This is the whole build driver: the app writes `gameapp.config` (the same keys the C# app
/// wrote), hands the library the callbacks it needs, and lets it run profile → rewrite → shaders →
/// assemble → sign. No stage is re-implemented here.
///
/// The translator callback is the NativeAOT bridge (`ShaderBridge.translate`, same contract as
/// `ibuilder_tool_fn`). SPIRV-Cross is not registered yet: until the shim is linked (next step)
/// stage 3 can convert Switch code to SPIR-V but not finish the MSL, and the chain says so.
@MainActor
final class ChainRunner: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var lines: [String] = []
    @Published private(set) var stageText = ""
    @Published private(set) var stageFraction: Double = 0
    @Published private(set) var stageIndex = 0
    @Published private(set) var stageCount = 0
    @Published private(set) var lastResult = ""
    @Published private(set) var lastRC: Int32?
    @Published private(set) var lastRunLog: String = ""
    /// Why the last « Jouer » ended without a game on screen, in plain French (nil while it is under way, and when the game booted): the boot overlay shows it instead of its spinner.
    @Published private(set) var playFailure: String?
    /// The file name of the container the current (or last) build reads: the Library and the Build tab
    /// match their rows on it.  `pausedContainer` is set while that build is paused (rc 131).
    @Published private(set) var currentContainer: String?
    @Published private(set) var pausedContainer: String?
    /// Which game the last run (a build, a hot re-assembly or a play) was for, kept after it ends: the title id (upper case) when known, and the container's file
    /// name.  The Crash Doctor only speaks about the game that failed.
    private(set) var lastRunGameID: String?
    private(set) var lastRunContainer: String?
    /// Counts the builds/boots that ended: the queue and the notification wait on it.  A hot re-assembly of the host is not a build (it has no container and
    /// must not end a queued or paused item): it moves `reassembleCount` instead.  Views that only refresh after any run observe `runEndCount`.
    @Published private(set) var finishCount = 0 {
        // the run that just ended, as it ended: a resume iOS's pause asked for (`BackgroundBuild`) can start the next run before SwiftUI
        // delivers `finishCount`'s change, and `start` clears `lastRC` / sets `currentContainer` (the build queue read rc nil: « failed »)
        didSet { endedRC = lastRC; endedContainer = currentContainer; endedAutoResumes = false }
    }
    /// `lastRC` / `currentContainer` of the run `finishCount` last counted, and whether it resumes by itself (a pause iOS imposed): what `BuildQueue.chainEnded` is given.
    private(set) var endedRC: Int32?
    private(set) var endedContainer: String?
    private(set) var endedAutoResumes = false
    /// Counts the hot re-assemblies of the host that ended (`reassembleHost`).
    @Published private(set) var reassembleCount = 0
    /// Moves after any run ended, a build or a re-assembly.
    var runEndCount: Int { finishCount + reassembleCount }
    /// A build (or a boot) is running, not a hot re-assembly: what shows a game as « building » (the container is still the last build's during a
    /// re-assembly, which has none).
    var buildRunning: Bool { running && !lastRunWasReassembly }
    /// Whether the last run started was a hot re-assembly of the host (its `lastRC` is not a build's: the build banner and the queue ignore it).
    @Published private(set) var lastRunWasReassembly = false
    /// Whether the last run started was a « Jouer » (a boot of the built game), not a build: the Médecin automatique only reads a play's failure.
    @Published private(set) var lastRunWasPlay = false
    /// The last build used a provisional profile while Réglages › Profils en ligne was off: the Build tab offers the switch (it stays off until the person turns it on).
    @Published private(set) var provisionalWithUpstreamOff = false
    @Published private(set) var stopRequest = 0
    private var onReassembleFinished: ((Int32) -> Void)?
    /// Rolling pace tracker for shader translation/build progress, immune to initial cache skips and mid-build thermal shifts.
    struct ShaderPace {
        private(set) var total: Int = 0
        private(set) var originDone: Int = 0
        private(set) var originAt: Date?
        private(set) var samples: [(at: Date, done: Int)] = []

        mutating func reset() {
            total = 0
            originDone = 0
            originAt = nil
            samples.removeAll(keepingCapacity: true)
        }

        mutating func record(done: Int, total: Int, at now: Date = Date()) {
            guard total > 0, done >= 0 else { return }
            if self.total != total || done < (samples.last?.done ?? 0) {
                self.total = total
                originDone = done
                originAt = now
                samples = [(now, done)]
                return
            }
            if let last = samples.last {
                // Rebase when a fast cache/resume burst (> 200 sh/s) transitions to real shader compilation (< 100 sh/s).
                if let originAt, samples.count >= 2 {
                    let prev = samples[samples.count - 2]
                    let prevDt = last.at.timeIntervalSince(prev.at)
                    let curDt = now.timeIntervalSince(last.at)
                    let prevRate = prevDt > 0.05 ? Double(last.done - prev.done) / prevDt : 0
                    let curRate = curDt > 0.2 ? Double(done - last.done) / curDt : 0
                    let totalElapsed = last.at.timeIntervalSince(originAt)
                    let overallRate = totalElapsed > 0.05 ? Double(last.done - originDone) / totalElapsed : 0
                    if (prevRate > 200 || overallRate > 200), curRate > 0, curRate < 100 {
                        originDone = last.done
                        self.originAt = last.at
                        samples = [last, (now, done)]
                        return
                    }
                }
                if now.timeIntervalSince(last.at) >= 1.0 || done > last.done {
                    samples.append((now, done))
                }
            } else {
                originDone = done
                originAt = now
                samples.append((now, done))
            }
            let cutoff = now.addingTimeInterval(-60)
            while samples.count > 2, samples[1].at < cutoff {
                samples.removeFirst()
            }
        }

        func estimate(done: Int, total: Int, now: Date = Date()) -> (remaining: TimeInterval, ratePerSec: Double)? {
            guard total > done, done >= 0 else { return nil }
            let anchor: (at: Date, done: Int)? = samples.first(where: {
                now.timeIntervalSince($0.at) >= 5.0 && (done - $0.done) >= 5
            }) ?? originAt.flatMap { t0 in
                (now.timeIntervalSince(t0) >= 5.0 && (done - originDone) >= 5) ? (t0, originDone) : nil
            }
            guard let anchor else { return nil }
            let dt = now.timeIntervalSince(anchor.at)
            let dd = done - anchor.done
            guard dt >= 5.0, dd >= 5 else { return nil }
            let rate = Double(dd) / dt
            guard rate > 0 else { return nil }
            return (Double(total - done) / rate, rate)
        }
    }

    /// When the run started and when each stage was first seen (1...5): the build screen's clock and its time left.
    private(set) var startedAt: Date?
    private(set) var stageStarts: [Int: Date] = [:]
    private(set) var shaderPace = ShaderPace()
    /// The last stage text the chain reported, kept after the run ends (a paused build's `(1234/5009 shaders)`).
    private(set) var lastProgressText = ""

    private var stopping = false
    /// Set by `stop`: ends the NAS shader-pack fetch that runs before the chain exists (the chain itself hears `ibuilder_request_stop`).
    private var preChainStop: CancelFlag?
    private var configPath: String = ""
    private let session = BuildSession()
    private var beatTask: Task<Void, Never>?

    var configURL: URL { Engine.documents.appendingPathComponent("gameapp.config") }
    var statusURL: URL { Engine.documents.appendingPathComponent("gameapp.chain.log") }

    // MARK: - The config the chain reads

    /// The identity `scripts/bundle-data.sh` wrote into the bundle: the same keys the reference app
    /// stamped (`app_build`, `framework_id`, `shader_chain`).
    private var buildInfo: [String: String] {
        guard let url = Bundle.main.url(forResource: "HyperBuild", withExtension: "plist"),
              let dict = NSDictionary(contentsOf: url) as? [String: String]
        else { return [:] }
        return dict
    }

    /// What the chain's stage 1 reads a container as: `nup=` for a Switch 2 package, `nsp=` (+ `keys=`)
    /// for a `.nsp` / `.xci` / `.nsz` — the container is detected by the chain, the extension only
    /// picks the key (`crates/ibuilder-cli/src/adapters.rs`, `RustNup` / `RustNsp`).
    static func configKey(for container: URL) -> String? {
        switch container.pathExtension.lowercased() {
        case "nup": return "nup"
        case "nsp", "xci", "nsz", "xcz": return "nsp"
        default: return nil
        }
    }

    /// Builds an `UpdateSelectionLogic.Candidate` for a local file, reading its CNMT patch version when requested and keys are present.
    static func updateCandidate(for url: URL, metaVersion: UInt32? = nil, readMeta: Bool = true) -> UpdateSelectionLogic.Candidate {
        let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = vals?.fileSize.map(Int64.init) ?? 0
        let mod = vals?.contentModificationDate
        let ver: UInt32? = metaVersion ?? {
            guard readMeta, Engine.keysPresent,
                  let metas = Engine.readContentMetas(path: url.path),
                  let primary = PackageMetaLogic.primary(metas),
                  primary.kind == .patch else { return nil }
            return primary.version
        }()
        return UpdateSelectionLogic.Candidate(path: url.path, name: url.lastPathComponent, metaVersion: ver, size: size, modifiedAt: mod)
    }

    /// Selects the newest update for `titleId` across `passed` (e.g. an external bookmark or caller-chosen file)
    /// and local update containers in `games/`, `imports/`, and `Documents/`.
    static func resolveNewestUpdate(
        for titleId: String?,
        container: URL?,
        passed: URL?,
        in dirs: [URL] = [Engine.gamesDir, Engine.importsDir, Engine.documents]
    ) -> UpdateSelectionLogic.Candidate? {
        let fm = FileManager.default
        let containerStd = container?.standardizedFileURL.path
        var seen = Set<String>()
        var candidates: [UpdateSelectionLogic.Candidate] = []

        if let passed, fm.fileExists(atPath: passed.path) {
            let std = passed.standardizedFileURL.path
            if seen.insert(std).inserted {
                candidates.append(updateCandidate(for: passed))
            }
        }
        if let base = titleId?.uppercased(), !base.isEmpty {
            let keysReady = Engine.keysPresent
            for dir in dirs {
                guard let entries = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }
                for u in entries {
                    let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    guard !isDir else { continue }
                    guard ["nsp", "xci", "nsz", "xcz"].contains(u.pathExtension.lowercased()) else { continue }
                    let std = u.standardizedFileURL.path
                    if std == containerStd || !seen.insert(std).inserted { continue }
                    var metaVersion: UInt32?
                    if keysReady,
                       let metas = Engine.readContentMetas(path: u.path),
                       let primary = PackageMetaLogic.primary(metas) {
                        switch primary.kind {
                        case .patch:
                            guard primary.applicationHex == base else { continue }
                            metaVersion = primary.version
                        case .application, .addOn:
                            continue
                        case .other:
                            guard let tid = FolderScan.titleId(in: u.lastPathComponent),
                                  case .update(let of) = ContentKind.of(titleId: tid),
                                  of == base else { continue }
                        }
                    } else {
                        guard let tid = FolderScan.titleId(in: u.lastPathComponent),
                              case .update(let of) = ContentKind.of(titleId: tid),
                              of == base else { continue }
                    }
                    candidates.append(updateCandidate(for: u, metaVersion: metaVersion, readMeta: false))
                }
            }
        }
        return UpdateSelectionLogic.selectNewest(candidates)
    }

    /// Mirrors `GameAppMain.ConfigText` of the reference app: same keys, same order, same paths.
    /// `container` is what lets the chain read the game itself, with no extractor: a `.nup` as `nup=`,
    /// a `.nsp`/`.xci`/`.nsz` as `nsp=` with `keys=` (Documents/prod.keys) and, when given, the update
    /// to superpose as `nsp_update=`.  With `IBUILDER_ROMFS_SOURCE=1` (set by `startInner`) a
    /// `.nsp`/`.xci` under Documents (games/ is) gets a DirectArchive descriptor instead of a multi-GB
    /// RomFS.img; one outside it (opened in place) is extracted in full, the log says why.
    func writeConfig(game: GameEntry?, container: URL?, update: URL? = nil, titleId: String? = nil, extraDLCs: [URL] = []) -> URL {
        let docs = Engine.documents
        let extract = docs.appendingPathComponent("extract")
        try? FileManager.default.createDirectory(at: extract, withIntermediateDirectories: true)

        var lines: [String] = [
            "extract_out=\(extract.path)",
            "exe_dir=\(extract.appendingPathComponent("ExeFS").path)",
            "modules=main subsdk0 sdk",
            "patched_dir=\(extract.appendingPathComponent("rewrite").path)",
            // the engine host the game is grafted onto: the bundled one, or the OTA one Réglages › Avancé › Moteur made active
            // (the core re-checks it against this app and falls back to the bundled one by itself: docs/HOST-OTA.md)
            "host_dylib=\(HostStore.resolveHostPath())",
            // an exported IPA boots the game from its bundle (every installer signs Frameworks/)
            "framework_out=\(ExportedGame.isPlayer ? ExportedGame.frameworkURL.path : docs.appendingPathComponent("DmGameProbe.framework/DmGameProbe").path)",
            "profile=\(docs.appendingPathComponent("profile.tsv").path)",
            "romfs=\(extract.appendingPathComponent("RomFS.img").path)",
            "shader_manifest=\(docs.appendingPathComponent("shader_manifest").path)",
            // Verrou #29: the pack the chain builds and reads lives under the profile the game's flags
            // select, so toggling bindless never reuses a Metal binary built for the other emission.
            "shader_packs=\(docs.appendingPathComponent("shaders").appendingPathComponent(Engine.cacheDir(word: game?.flags ?? 0)).path)",
            "boot_seconds=0",
            "boot_after_build=0",
            "keep_exefs=0",
            "boot_floor_mib=\(DeviceCompat.isTV ? 0 : 2500)",
        ]
        let info = buildInfo
        lines.append("app_build=\(info["app_build"] ?? "dev")")
        // the app's framework id with the active host folded in: a game built with another host is rebuilt (assembled and signed again, shaders kept)
        lines.append("framework_id=\(HostStore.frameworkId(base: info["framework_id"] ?? "dev"))")
        lines.append("shader_chain=\(info["shader_chain"] ?? "")")
        // Réglages › Profils en ligne: may the profile stage ask seedds/nxnative for a game no bundled table knows
        // (docs/UPSTREAM-PROFILES.md)?  Off: no request; a profile already in Documents/profiles-cache still serves.
        lines.append("profile_upstream=\(UpstreamProfiles.enabled ? 1 : 0)")
        lines.append("game=\(container?.lastPathComponent ?? "")")
        // the DLC attached on the game's page (Library/DLCSheet.swift), by the game's id: its title when it has been built, else the item's or the one in the file's name
        let dlcID = game?.id ?? titleId ?? container.flatMap { FolderScan.titleId(in: $0.lastPathComponent) }
        let dlc = DLCStore.configValue(for: dlcID, extra: extraDLCs)
        let dlcURLs = dlc.isEmpty ? [] : dlc.split(separator: "|").map { URL(fileURLWithPath: String($0)) }
        lines.append("content=\(UpdateSelectionLogic.contentSignature(update: update, dlcs: dlcURLs))")
        if let container, let key = Self.configKey(for: container) {
            lines.append("\(key)=\(container.path)")
            if key == "nsp" {
                lines.append("keys=\(Engine.keysURL.path)")
                if let update { lines.append("nsp_update=\(update.path)") }
                // a collection of several games in one file: the game this build is for (a rebuild keeps its game), its own update merged (PackageMetaLogic.buildTitle)
                if let t = PackageMetaLogic.buildTitle(metas: Engine.readContentMetas(path: container.path) ?? [], titleId: titleId) {
                    lines.append("nsp_title=\(t)")
                }
                // each file is paired with the game by title id by stage 1 (docs/DLC.md); `|` separates them
                if !dlc.isEmpty { lines.append("nsp_dlc=\(dlc)") }
            }
        }
        let text = lines.joined(separator: "\n") + "\n"
        // The config must EXIST where the chain reads it, with extract_out in it: a silent
        // write failure here is exactly the rc=2 ("no extract_out") the TV player showed.
        // Write it to every candidate root (documents / Caches / raw documentDirectory --
        // one place on iOS, possibly three on tvOS), atomically with a plain-write
        // fallback, then read the primary back and journal what actually landed.
        var landed: [String] = []
        for root in Engine.configRoots {
            let url = root.appendingPathComponent("gameapp.config")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                landed.append(url.path)
            } catch {
                do {
                    try text.write(to: url, atomically: false, encoding: .utf8)
                    landed.append(url.path)
                } catch {
                    RunJournal.app("gameapp.config : écriture impossible à \(url.path) (\(error.localizedDescription))")
                }
            }
        }
        let readBack = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""
        Self.lastConfigDiag = "docs=\(Engine.documents.path) config=\(configURL.path) "
            + "exists=\(FileManager.default.fileExists(atPath: configURL.path)) "
            + "extract_out=\(readBack.contains("extract_out=")) written=\(landed.count)/\(Engine.configRoots.count)"
        RunJournal.app("gameapp.config : \(Self.lastConfigDiag)")
        return configURL
    }

    /// Where the config was last written and whether it read back with extract_out:
    /// shown under the rc=2 failure so a screenshot names the broken path.
    nonisolated(unsafe) static var lastConfigDiag = ""

    // MARK: - Running

    /// `external` is a game opened in place: its bookmark is resolved and its security scope is held
    /// for the whole run (the chain reads the container; nothing is copied).
    func start(game: GameEntry?, container: URL?, update: URL? = nil, external: ExternalGame? = nil, titleId: String? = nil, externalUpdate: ExternalGame? = nil, externalDLCs: [ExternalGame] = []) {
        guard !running else { return }
        lastStartParams = (game, container, update, external, titleId, externalUpdate, externalDLCs)
        func resolve(_ ext: ExternalGame) -> URL? {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: ext.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
                if url.startAccessingSecurityScopedResource() { heldScopes.append(url) }
                if stale { PickerLog.shared.add("bookmark périmé, résolu quand même : \(ext.name)") }
                return url
            } else {
                PickerLog.shared.add("bookmark irrésolvable : \(ext.name)")
                return nil
            }
        }
        let runURL = external.flatMap(resolve) ?? container
        let resolvedUpdate = update ?? externalUpdate.flatMap(resolve)
        let resolvedDLCs = externalDLCs.compactMap(resolve)
        startInner(game: game, container: runURL, update: resolvedUpdate, titleId: titleId ?? external?.titleId, extraDLCs: resolvedDLCs)
    }

    private var heldScopes: [URL] = []
    private var lastStartParams: (game: GameEntry?, container: URL?, update: URL?, external: ExternalGame?, titleId: String?, externalUpdate: ExternalGame?, externalDLCs: [ExternalGame])?
    /// The flag word of the run being played, kept between `play()` and `bootNow()`.
    private var playWord: UInt32 = 0
    /// The game being played (used to regenerate `gameapp.config` in exported standalone players).
    private var playGame: GameEntry?
    /// Environment keys set by `setAccelerators` during the previous run, so turning a flag off
    /// genuinely clears them instead of leaving stale `DM_*` switches in the process environment.
    private var activeAcceleratorKeys: Set<String> = []
    private nonisolated let logLock = NSLock()
    private nonisolated(unsafe) var pendingLines: [String] = []
    private nonisolated(unsafe) var flushScheduled = false
    /// The stop asked for this run (1 pause, 2 cancel; under `logLock`).  `ibuilder_run_chain` withdraws a request made before it started
    /// (`stop::clear`), so one asked during the shader quiesce or the NAS download would be lost: the chain's callbacks ask it again.
    private nonisolated(unsafe) var stopWanted: Int32 = 0

    private func resetStopWanted() {
        logLock.lock()
        stopWanted = 0
        logLock.unlock()
    }

    /// From the chain's callbacks (any thread): a stop asked before the chain started is asked again, now that the chain runs.  Idempotent.
    nonisolated fileprivate func reapplyStop() {
        logLock.lock()
        let want = stopWanted
        logLock.unlock()
        if want > 0 { _ = ibuilder_request_stop(want) }
    }

    private func cleanupBuildResources(success: Bool) {
        flushPendingLinesNow()
        beatTask?.cancel()
        beatTask = nil
        RunJournal.finish()
        session.release()
        endedAutoResumes = BackgroundBuild.shared.end(success: success)
        for scope in heldScopes { scope.stopAccessingSecurityScopedResource() }
        heldScopes.removeAll()
    }

    private func clearPendingLines() {
        logLock.lock()
        pendingLines.removeAll()
        logLock.unlock()
    }

    private func startInner(game: GameEntry?, container: URL?, update: URL?, titleId: String? = nil, extraDLCs: [URL] = []) {
        // An exported player (`ExportedGame.isPlayer`) plays its one game and builds nothing: the only way into the chain is `play()`.
        guard !running, !ExportedGame.isPlayer else {
            if ExportedGame.isPlayer { RunJournal.app("lecteur exporté : une construction est refusée") }
            return
        }
        running = true
        stopping = false
        stopRequest = 0
        resetStopWanted()
        lastRunWasReassembly = false
        lastRunWasPlay = false
        lastRunGameID = (game?.id ?? titleId ?? container.flatMap { FolderScan.titleId(in: $0.lastPathComponent) })?.uppercased()
        lastRunContainer = container?.lastPathComponent
        currentContainer = container?.lastPathComponent
        pausedContainer = nil
        startedAt = Date()
        stageStarts = [:]
        shaderPace.reset()
        lastProgressText = ""
        clearPendingLines()
        lines = []
        provisionalWithUpstreamOff = false
        stageText = String(localized: "démarrage…")
        stageFraction = 0
        stageIndex = 0
        stageCount = 0
        lastResult = ""
        lastRC = nil
        // `setenv` / `unsetenv` while another thread calls `getenv` is undefined behaviour, and the shader preparation's workers (Metal compiles, the core) read the environment:
        // they are stopped for real (cancelled and joined, not merely asked to pause) before the switches below are written.
        Task { @MainActor in
            guard await ShaderPrep.shared.quiesceForEnvironmentChange() else {
                // the preparation's workers still run: the environment is not written (undefined behaviour), the build does not start
                self.stageText = String(localized: "la préparation des shaders ne s'arrête pas : réessaie dans un instant")
                self.lastResult = String(localized: "la préparation des shaders n'a pas pu être arrêtée à temps")
                self.lastRC = 1
                self.finishCount += 1
                RunJournal.app("construction refusée : la préparation des shaders ne s'est pas arrêtée en 2 minutes")
                self.cleanupBuildResources(success: false)
                self.running = false
                return
            }
            self.startAfterQuiesce(game: game, container: container, update: update, titleId: titleId, extraDLCs: extraDLCs)
        }
    }

    /// The second half of `startInner`: the engine's switches, the config, the chain.  Runs only once the shader preparation is stopped.
    private func startAfterQuiesce(game: GameEntry?, container: URL?, update: URL?, titleId: String? = nil, extraDLCs: [URL] = []) {
        // DirectArchive: the container's RomFS is mounted, not unpacked (the host must be the patched
        // one; an unpatched host refuses a DMROMFS2 image outright, it never serves zeros).
        let gentleBg = AppSettings.bool("build_gentle_bg", default: false)
        ibuilder_set_gentle_build(gentleBg ? 1 : 0)
        // Rust-internal build switches go through typed in-memory FFI (never POSIX setenv).
        var buildOpts = ibuilder_build_options()
        buildOpts.struct_size = UInt32(MemoryLayout<ibuilder_build_options>.size)
        buildOpts.romfs_source = 1
        buildOpts.build_gentle = gentleBg ? 1 : 0
        buildOpts.build_gentle_live = 1
        buildOpts.adaptive_thermal = (gentleBg || AppSettings.bool("adaptive_thermal", default: false)) ? 1 : 0
        switch AppSettings.string("fast_boot_shaders") ?? "off" {
        case "seen": buildOpts.fast_boot = UInt8(IBUILDER_FAST_BOOT_SEEN)
        case "no_effects": buildOpts.fast_boot = UInt8(IBUILDER_FAST_BOOT_NO_EFFECTS)
        default: buildOpts.fast_boot = UInt8(IBUILDER_FAST_BOOT_OFF)
        }
        // the shader split's carving fallback (crates/ibuilder-shadersplit/src/carve.rs): automatic fallback when no known shader format matches, or forced on every game when enabled
        buildOpts.shader_carve = UInt8(AppSettings.bool("shader_carve", default: false) ? IBUILDER_SHADER_CARVE_ON : IBUILDER_SHADER_CARVE_FALLBACK)
        buildOpts.msl_minify = AppSettings.bool("shader_minify", default: false) ? 1 : 0
        buildOpts.lib_dedup = AppSettings.bool("shader_dedup", default: false) ? 1 : 0
        buildOpts.single_file_cas = AppSettings.bool("shader_single_file_cas", default: true) ? 1 : 0
        buildOpts.air_emit = Int8(IBUILDER_AIR_EMIT_UNSET)
        buildOpts.shader_pull = AppSettings.bool("shader_pull", default: false) ? 1 : 0
        buildOpts.apple_silicon_turbo = AppSettings.bool("apple_silicon_turbo", default: false) ? 1 : 0
        _ = ibuilder_set_build_options(&buildOpts)
        // ... and the keys its .nsp/.xci mounts decrypt with (a no-op once loaded this launch).
        Engine.loadDirectKeys(reason: "chaîne")
        // Always pick the newest update for this title across `passed` and local `games/`/`imports/`/`Documents/`,
        // so a newer update (even a smaller `.nsz`) wins over an older one regardless of caller ordering.
        let effectiveID: String? = (game?.id ?? titleId ?? container.flatMap { FolderScan.titleId(in: $0.lastPathComponent) })?.uppercased()
            ?? container.flatMap { Engine.readContentMetas(path: $0.path).flatMap(PackageMetaLogic.primary)?.applicationHex }
        let selectedUpdate: UpdateSelectionLogic.Candidate? = (container.flatMap(Self.configKey(for:)) == "nsp")
            ? Self.resolveNewestUpdate(for: effectiveID, container: container, passed: update)
            : nil
        let effectiveUpdateURL = selectedUpdate.map { URL(fileURLWithPath: $0.path) } ?? update
        // Host-consumed pre-launch env vars (DM_*/MTL_*): set here strictly before ibuilder_run_chain / boot,
        // after ShaderPrep has quiesced, and never mutated once a game is running.
        setAccelerators(word: game?.flags ?? 0, gameID: game?.id)
        let config = writeConfig(game: game, container: container, update: effectiveUpdateURL, titleId: effectiveID, extraDLCs: extraDLCs)
        if let container {
            lines.append("entrée : \(container.lastPathComponent) → \(Self.configKey(for: container).map { "\($0)=" } ?? "type inconnu")")
        }
        configPath = config.path
        // The marker + the screen assertion: the next launch can say why this run stopped, and iOS
        // is asked to keep the process alive while it builds.
        // the marker names the container's FILE (what `gameapp.config`'s `game=` says): the resume after a kill looks it up
        RunJournal.begin(game: container?.lastPathComponent ?? game?.name)
        session.hold("build")
        // iOS 26: the build goes on in the background with the system's progress UI; elsewhere this says so in the journal and changes nothing
        BackgroundBuild.shared.begin(
            title: game?.name ?? container.map { Shelf.clean($0.deletingPathExtension().lastPathComponent) } ?? String(localized: "jeu"),
            provider: { [weak self] in
                guard let self else { return .init(fraction: 0, stageIndex: 0, stageCount: 0, text: "") }
                return .init(fraction: self.stageFraction, stageIndex: self.stageIndex, stageCount: self.stageCount, text: self.stageText)
            },
            onResume: { [weak self] in
                guard let self, !self.running, self.lastRC == 131, let p = self.lastStartParams else { return }
                self.start(game: p.game, container: p.container, update: p.update, external: p.external, titleId: p.titleId, externalUpdate: p.externalUpdate, externalDLCs: p.externalDLCs)
            }
        )
        beatTask?.cancel()
        beatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if Task.isCancelled { break }
                await MainActor.run {
                    RunJournal.beat(self?.stageText ?? "")
                    RunJournal.rotateLogs()
                }
            }
        }

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let docsPath = Engine.documents.path
        let bundlePath = Bundle.main.bundlePath
        let mirrorTID = lastRunGameID
        let mirrorChain = buildInfo["shader_chain"] ?? ""
        let mirrorFlags = game?.flags ?? 0
        let nasStop = CancelFlag()
        preChainStop = nasStop
        // Pause / Annuler pressed during the quiesce above: the downloads stop at once (the chain is asked again by `reapplyStop`)
        if stopRequest > 0 { nasStop.set() }
        Task.detached(priority: gentleBg ? .background : .userInitiated) {
            let ctxAny = UnsafeMutableRawPointer(ctx)
            // the user's NAS first (opt-in, best effort, bounded): a pack this device's key and newer than the local one waits in Documents for stage 3
            if let mirrorTID, !mirrorChain.isEmpty {
                _ = await ShaderPackSync.pullBeforeBuild(titleID: mirrorTID, chain: mirrorChain, flags: mirrorFlags, stop: nasStop) { line in
                    Task { @MainActor in self.appendLine(line) }
                }
            }
            // Pause / Annuler pressed meanwhile: no mirror download either (the chain is asked again by `reapplyStop`)
            if let mirrorTID, !mirrorChain.isEmpty, !nasStop.isSet,
               !ShaderPackTransfer.hasInstalledPack(titleID: mirrorTID, flags: mirrorFlags) {
                _ = await ShaderPackTransfer.tryDownloadFromMirror(titleID: mirrorTID, chain: mirrorChain) { line in
                    Task { @MainActor in self.appendLine(line) }
                }
            }
            // the game now in Documents is about to be rewritten by this build: its slot is refreshed first (a no-op when Documents holds no finished build)
            BuildSlots.captureActive()

            var err: Int32 = 0
            let handle: OpaquePointer? = docsPath.withCString { docsCStr in
                bundlePath.withCString { bundleCStr in
                    var opts = ibuilder_options()
                    opts.struct_size = UInt32(MemoryLayout<ibuilder_options>.size)
                    opts.documents_dir = docsCStr
                    opts.bundle_dir = bundleCStr
                    opts.log = chainLog
                    opts.log_user = ctxAny
                    opts.progress = chainProgress
                    opts.progress_user = ctxAny
                    // The C shim: zsign + OpenSSL (the user's .p12, else ad hoc), SPIRV-Cross and glslang.
                    opts.sign = gameapp_sign
                    opts.sign_adhoc = gameapp_sign_adhoc
                    opts.spirv_cross = gameapp_spirv_cross
                    opts.glslang = gameapp_glslang
                    // The translator is the NativeAOT bridge, registered both ways: in the options and in the
                    // shim's own registry (its gameapp_run_chain path reads that one).
                    opts.xlate = ShaderBridge.shared.toolPointer
                    if let xlate = ShaderBridge.shared.toolPointer { gameapp_set_xlate(xlate) }
                    ibuilder_set_xlate_mem(ShaderBridge.shared.memToolPointer)
                    ibuilder_set_spirv_cross_mem(gameapp_spirv_cross_mem)
                    opts.flags = 0
                    if gameapp_gpu_bc_textures() == 0 { opts.flags |= UInt32(IBUILDER_FLAG_GPU_NO_BC) }
                    // Upstream game profiles: the core asks through URLSession only when the switch is on.
                    if UpstreamProfiles.enabled { opts.fetch = upstreamFetch }
                    return ibuilder_create(&opts, &err)
                }
            }

            guard let handle else {
                var m = [CChar](repeating: 0, count: 512)
                _ = ibuilder_last_error(&m, 512)
                let msg = "ibuilder_create a échoué (\(err)) : \(String(cString: m))"
                let shown = String(localized: "ibuilder_create a échoué (\(err)) : \(String(cString: m))")
                await MainActor.run {
                    self.lines.append(msg)
                    self.lastResult = shown
                    self.lastRC = err != 0 ? err : 1
                    self.finishCount += 1
                    self.running = false
                    self.cleanupBuildResources(success: false)
                }
                return
            }

            // stage 3 compacts and appends the CAS translation cache: no NAS delta export or import meanwhile (G-2.8)
            await ShaderDeltaSyncLogic.CasAccess.shared.acquire()
            let rc = config.path.withCString { ibuilder_run_chain(handle, $0) }
            await ShaderDeltaSyncLogic.CasAccess.shared.release()
            await MainActor.run { RunJournal.app("ibuilder_run_chain -> \(rc)") }
            var status = [CChar](repeating: 0, count: 1024)
            _ = ibuilder_chain_status(handle, &status, 1024)
            ibuilder_destroy(handle)
            // A build that finished is kept as its game's slot BEFORE the run is declared over, so that the next build of the queue cannot start while the files are being cloned.
            if rc == 0 { BuildSlots.captureActive() }
            let builtTid = rc == 0 ? BuildSlots.owner()?.uppercased() : nil

            let statusText = String(cString: status)
            await MainActor.run {
                let resolvedGid = (builtTid?.isEmpty == false ? builtTid : self.lastRunGameID)?.uppercased()
                if rc == 0, let gid = resolvedGid, !gid.isEmpty {
                    self.lastRunGameID = gid
                    UpdateSelectionLogic.BuiltUpdateStamp.record(gameDir: Engine.gameDir(gid), update: selectedUpdate)
                    ShaderPrep.shared.invalidatePlans()
                    // the pack this build made or topped up goes to the user's NAS (opt-in; in the background, only when newer than the NAS's)
                    if !mirrorChain.isEmpty { ShaderPackSync.pushAfterBuild(titleID: gid, chain: mirrorChain, flags: mirrorFlags) }
                    let coldName = game?.name ?? self.currentContainer.map { Shelf.clean(URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent) } ?? gid
                    if AppSettings.bool("auto_shader_prep", default: true) {
                        Task { @MainActor in
                            let plan = await ShaderPrep.shared.planNow(gid)
                            if plan.total > 0 && !ShaderPrep.shared.isComplete(plan) {
                                let scope = ShaderPrep.shared.defaultScope(plan)
                                ShaderPrep.shared.enqueue(gid, name: coldName, scope: scope)
                            }
                        }
                    } else {
                        ShaderPrep.shared.refreshPlan(gid, force: true)
                        ShaderPrep.shared.scheduleColdChargerIfEnabled(gameID: gid, name: coldName)
                    }
                } else if rc == 0 {
                    ShaderPrep.shared.invalidatePlans()
                }
                self.lastRC = rc
                self.pausedContainer = (rc == 131 || rc == 75) ? self.currentContainer : nil
                if rc != 131 && rc != 75 { self.lastStartParams = nil }
                self.finishCount += 1
                self.lastResult = rc == 75
                    ? String(localized: "étape 2 terminée : prêt pour la suite (shaders)")
                    : (statusText.isEmpty ? String(localized: "code \(rc)") : String(localized: "code \(rc) · \(statusText.replacingOccurrences(of: "\n", with: " "))"))
                self.stageText = rc == 0 ? String(localized: "terminé") : rc == 75 ? String(localized: "prêt à continuer") : String(localized: "arrêté")
                self.running = false
                self.cleanupBuildResources(success: rc == 0)
                self.lastRunLog = RunJournal.tail(RunJournal.chainLog, bytes: 64 * 1024)
            }
        }
    }

    /// Plays the framework this app built (`Documents/DmGameProbe.framework`).  The boot runs inside
    /// `gameapp_run_chain` (the shim's own options: in-process boot, zsign, SPIRV-Cross, the bridge);
    /// the game view must already have handed its CAMetalLayer over.
    ///
    /// `game` is what the flag word belongs to: the accelerators are set here too, because a fresh
    /// launch goes straight to a boot with no build before it, and a flag that only reached the
    /// engine during a build would do nothing on that path.
    func play(game: GameEntry? = nil) {
        guard !running else { return }
        running = true
        lastRunWasReassembly = false
        lastRunWasPlay = true
        lines = []
        lastRunGameID = game?.id.uppercased()
        lastRunContainer = nil
        playGame = game
        playFailure = nil
        stageText = String(localized: "démarrage du jeu…")
        LaunchBreadcrumb.markPlay("play-chain")
        // A fresh launch can go straight to a boot: the RomFS mounts need the keys before it.
        Engine.loadDirectKeys(reason: "jeu")
        LaunchBreadcrumb.markPlay("play-keys")
        let word = game?.flags ?? 0
        playWord = word
        // The two numbers the run is judged on, journalled while the game draws.
        PerfMeter.shared.start(metalFX: Engine.metalFXActive(word: word, gameID: game?.id), gameID: game?.id)
        // The boot draws into the layer the view registered; wait for it before the chain starts,
        // otherwise the first frames go to a surface nothing displays (a black screen that the log
        // reports as frames presented).
        Task { @MainActor in
            LaunchBreadcrumb.markPlay("play-wait-layer")
            guard await GameLayerRegistry.attach() else {
                LaunchBreadcrumb.markPlay("play-no-layer")
                PerfMeter.shared.stop()
                self.stageText = String(localized: "surface Metal absente : le jeu n'a pas démarré")
                self.lastResult = String(localized: "aucune couche à l'écran")
                self.playFailure = String(localized: "Aucune surface d'affichage n'est prête : ferme cet écran et relance le jeu.")
                self.running = false
                return
            }
            LaunchBreadcrumb.markPlay("play-layer-attached")
            await self.bootNow()
        }
    }

    /// Re-assembles and re-signs only the host framework (the extracted game, the NROs and the shaders are kept), with the engine host that is active now:
    /// the config is written again first (the trusted OTA host and the framework id are resolved from `HostStore`), and the run is journalled and held like a build.
    func reassembleHost(for titleID: String, onComplete: ((Int32) -> Void)? = nil) {
        guard !running, !ExportedGame.isPlayer else {
            onComplete?(1)
            return
        }
        onReassembleFinished = onComplete
        let tid = titleID.uppercased()
        running = true
        lastRunWasReassembly = true
        lastRunWasPlay = false
        stopping = false
        stopRequest = 0
        resetStopWanted()
        clearPendingLines()
        lines = []
        stageText = String(localized: "préparation du jeu…")
        stageFraction = 0.1
        lastResult = ""
        lastRC = nil
        lastRunGameID = tid
        lastRunContainer = nil
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let docsPath = Engine.documents.path
        let bundlePath = Bundle.main.bundlePath
        Task { @MainActor in
            guard await ShaderPrep.shared.quiesceForEnvironmentChange() else {
                self.finishReassemble(rc: 1, text: String(localized: "échec réassemblage"),
                                      result: String(localized: "la préparation des shaders ne s'est pas arrêtée à temps"),
                                      extra: nil, ranJournal: false)
                return
            }
            Task.detached(priority: .userInitiated) {
                let ctxAny = UnsafeMutableRawPointer(ctx)
                // the game must be the one in Documents (off the main thread: a swap of clones)
                if case .failed(let why) = BuildSlots.activate(titleID: tid) {
                    await MainActor.run { self.finishReassemble(rc: 1, text: String(localized: "échec réassemblage"), result: why, extra: nil, ranJournal: false) }
                    return
                }
                let configPath: String = await MainActor.run {
                    let game = GameEntry(id: tid, name: tid, icon: nil, built: true, flags: Engine.flags(titleId: tid))
                    let path = self.writeConfig(game: game, container: nil).path
                    RunJournal.begin(game: nil)
                    self.session.hold("réassemblage")
                    self.stageText = String(localized: "réassemblage à chaud de l'hôte…")
                    self.stageFraction = 0.2
                    return path
                }
                var err: Int32 = 0
                let handle: OpaquePointer? = docsPath.withCString { docsCStr in
                    bundlePath.withCString { bundleCStr in
                        var opts = ibuilder_options()
                        opts.struct_size = UInt32(MemoryLayout<ibuilder_options>.size)
                        opts.documents_dir = docsCStr
                        opts.bundle_dir = bundleCStr
                        opts.log = chainLog
                        opts.log_user = ctxAny
                        opts.progress = chainProgress
                        opts.progress_user = ctxAny
                        opts.sign = gameapp_sign
                        opts.sign_adhoc = gameapp_sign_adhoc
                        opts.spirv_cross = gameapp_spirv_cross
                        opts.glslang = gameapp_glslang
                        opts.xlate = ShaderBridge.shared.toolPointer
                        opts.flags = gameapp_gpu_bc_textures() == 0 ? UInt32(IBUILDER_FLAG_GPU_NO_BC) : 0
                        return ibuilder_create(&opts, &err)
                    }
                }
                guard let handle else {
                    var m = [CChar](repeating: 0, count: 512)
                    _ = ibuilder_last_error(&m, 512)
                    let msg = "ibuilder_create a échoué (\(err)) : \(String(cString: m))"
                    let code: Int32 = err != 0 ? err : 1
                    let shown = String(localized: "ibuilder_create a échoué (\(code)) : \(String(cString: m))")
                    await MainActor.run { self.finishReassemble(rc: code, text: String(localized: "échec réassemblage"), result: shown, extra: msg, ranJournal: true) }
                    return
                }
                let rc = configPath.withCString { ibuilder_reassemble_host(handle, $0) }
                var status = [CChar](repeating: 0, count: 1024)
                _ = ibuilder_chain_status(handle, &status, 1024)
                ibuilder_destroy(handle)
                let msg = String(cString: status)
                // kept as the game's slot before the run is over (nothing else may start meanwhile)
                if rc == 0 { BuildSlots.captureActive() }
                await MainActor.run {
                    if rc == 0 { ShaderPrep.shared.invalidatePlans() }
                    self.finishReassemble(rc: rc, text: rc == 0 ? String(localized: "hôte réassemblé") : String(localized: "échec réassemblage"),
                                          result: rc == 0 ? String(localized: "réassemblage à chaud réussi") : (msg.isEmpty ? String(localized: "code \(rc)") : msg), extra: msg.isEmpty ? nil : msg, ranJournal: true)
                }
            }
        }
    }

    private func finishReassemble(rc: Int32, text: String, result: String, extra: String?, ranJournal: Bool) {
        flushPendingLinesNow()
        lastRC = rc
        stageFraction = 1
        stageText = text
        lastResult = result
        if let extra { lines.append(extra) } else if rc != 0 { lines.append(result) }
        if ranJournal {
            RunJournal.finish()
            session.release()
        }
        running = false
        reassembleCount += 1
        RunJournal.app("réassemblage de l'hôte (\(lastRunGameID ?? "?")) -> \(rc)")
        let callback = onReassembleFinished
        onReassembleFinished = nil
        callback?(rc)
    }

    /// Sets exactly the switches the flags name — and says, in the run log, which flags wait for an
    /// engine switch and which were decided against (with the reason).  No "bientôt" anywhere.
    private func setAccelerators(word: UInt32, gameID: String?) {
        let (env, skipped) = Engine.acceleratorEnvForRun(word: word, gameID: gameID)
        let nextKeys = Set(env.map(\.0))
        for stale in activeAcceleratorKeys where !nextKeys.contains(stale) {
            unsetenv(stale)
        }
        for (name, value) in env { setenv(name, value, 1) }
        activeAcceleratorKeys = nextKeys
        if !skipped.isEmpty {
            lines.append("drapeau laissé au réglage du joueur : " + skipped.joined(separator: " · "))
        }
        if !env.isEmpty {
            lines.append("moteur : " + env.map { "\($0.0)=\($0.1)" }.joined(separator: " · "))
        }
        let pending = Engine.unwiredFlags(word: word)
        if !pending.isEmpty {
            lines.append("à câbler (aucun commutateur moteur) : " + pending.joined(separator: ", "))
        }
        let closed = Engine.discardedFlags(word: word)
        if !closed.isEmpty {
            lines.append("écarté : " + closed.map { "\($0.name) — \($0.reason)" }.joined(separator: " · "))
        }
    }

    /// The config the last build wrote, brought to this app and to the game being played before the boot reads it (`PlayConfigLogic`): the app's identity and chain (an app
    /// update or an engine switch since that build), the game's shader pack folder (a game of its slot, of other flags than the last build's).
    private func refreshPlayConfig(game: GameEntry?) {
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else { return }
        let info = buildInfo
        let packs = game.map { Engine.documents.appendingPathComponent("shaders").appendingPathComponent(Engine.cacheDir(word: $0.flags)).path }
        let values = PlayConfigLogic.playValues(appBuild: info["app_build"] ?? "dev",
                                                frameworkId: HostStore.frameworkId(base: info["framework_id"] ?? "dev"),
                                                shaderChain: info["shader_chain"] ?? "", packs: packs)
        guard let out = PlayConfigLogic.updated(text, values: values) else { return }
        try? out.write(to: configURL, atomically: true, encoding: .utf8)
        RunJournal.app("gameapp.config : l'identité de l'app et le dossier des shaders du jeu sont mis à jour pour ce lancement")
    }

    private func bootNow() async {
        LaunchBreadcrumb.markPlay("play-boot-now")
        // the engine's switches are written below: no shader-preparation worker may be reading the environment meanwhile
        LaunchBreadcrumb.markPlay("play-quiesce-shaders")
        guard await ShaderPrep.shared.quiesceForEnvironmentChange() else {
            LaunchBreadcrumb.markPlay("play-shaders-not-stopped")
            PerfMeter.shared.stop()
            stageText = String(localized: "la préparation des shaders ne s'arrête pas : réessaie dans un instant")
            lastResult = String(localized: "la préparation des shaders n'a pas pu être arrêtée à temps")
            RunJournal.app("démarrage refusé : la préparation des shaders ne s'est pas arrêtée en 2 minutes")
            playFailure = String(localized: "La préparation des shaders ne s'arrête pas : ferme cet écran et réessaie dans un instant.")
            running = false
            return
        }
        clearPendingLines()
        lines = []
        // After the reset above: the run log must open on the switches, never on a stale list.
        setAccelerators(word: playWord, gameID: lastRunGameID)
        DynamicScaleGovernor.shared.prepareBootEnvironment(gameID: lastRunGameID)
        stageText = String(localized: "démarrage du jeu…")
        stageFraction = 0
        lastResult = ""
        lastRC = nil
        // The app may have been reinstalled or updated since the build: its containers have new names, and `gameapp.config` (written at build time) still has the old ones.
        // The paths are made current BEFORE the chain reads them (the core rebases what it loads too: ibuilder-pipeline rebase.rs; this makes the file itself right, and the
        // shim's DM_PROFILE with it).
        LaunchBreadcrumb.markPlay("play-write-config")
        if ExportedGame.isPlayer {
            _ = writeConfig(game: playGame ?? ExportedGame.entry, container: nil)
        } else {
            refreshPlayConfig(game: playGame)
        }
        StoredPaths.refreshConfig()
        // A game already ran in this process (quit without closing the app, or its entry point returned): its engine cannot start a second one (iOS keeps
        // the loaded host, its state included), so the player is told to reopen the app instead of a boot the core refuses — before the flag doctor
        // counts this boot as one of its tests.
        LaunchBreadcrumb.markPlay("play-check-spent")
        if Engine.engineSpentInProcess {
            LaunchBreadcrumb.markPlay("play-engine-spent")
            PerfMeter.shared.stop()
            RunJournal.app("démarrage refusé : un jeu a déjà tourné dans cette session (moteur arrêté dans l'app)")
            stageText = String(localized: "arrêté")
            lastResult = Self.reopenToPlayText
            lastRC = nil
            playFailure = Self.reopenToPlayText
            running = false
            return
        }
        // The game must be where the boot will look for it: otherwise this launch has nothing to boot, and saying so now beats a chain that fails behind a spinner.
        LaunchBreadcrumb.markPlay("play-check-framework")
        if let why = Self.nothingToBoot(frameworkBuilt: frameworkBuilt, hasConfig: ExportedGame.isPlayer || FileManager.default.fileExists(atPath: configURL.path)) {
            LaunchBreadcrumb.markPlay("play-nothing-to-boot")
            PerfMeter.shared.stop()
            RunJournal.app("démarrage refusé : \(why.journal)")
            stageText = String(localized: "arrêté")
            lastResult = why.text
            lastRC = 3
            playFailure = why.text
            running = false
            return
        }
        // « Médecin automatique » (System/FlagDoctor.swift): a test boot of its search gets its time limit in the config the chain reads now.
        FlagDoctor.shared.bootWillStart(gameID: lastRunGameID, configURL: configURL)
        // The launch state machine the chain reads: a boot request, not a build.
        try? "boot the framework that is already built and signed\n".write(
            to: Engine.documents.appendingPathComponent("gameapp.boot-only"),
            atomically: true, encoding: .utf8)
        // The interrupted-run marker: a game killed while it plays (Jetsam, the watchdog) is read at the next launch (`RunJournal.previousRun`);
        // without it that launch saw no run at all, and the flag doctor's test boot and the engine host on trial had no verdict.
        RunJournal.begin(game: lastRunGameID, bootOnly: true)
        // tvOS memory: the guest pool + host margin cannot fit the ~2 GB per-app footprint
        // cap anonymously — the host must back guest memory with sparse files (its
        // DM_GUEST_FILE path), or jetsam kills the app on Play with no dialog. Force it on a
        // TV, point it at Caches (writable and purgeable there, unlike Documents), and lower
        // the free-space floor from the iPhone default 2 GB, which a TV full of apps may not
        // have. A value the player set in env.txt (already in the environment) wins.
        if DeviceCompat.isTV {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("guest-mem", isDirectory: true)
            try? FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
            // Unconditional on a TV: env.txt was applied at launch and may carry
            // DM_GUEST_FILE=0 (an iPhone tuning), which would silently undo the
            // file backing and let jetsam kill the game at the ~2 GB cap.
            setenv("IBUILDER_TV", "1", 1)
            setenv("DM_GUEST_FILE", "1", 1)
            // Clear a stale DM_AS_AT from env.txt (an address from another process
            // would make the host MAP_FIXED over whatever lives there now). The
            // guest VA block itself is still reserved by the chain right after the
            // framework dlopen: PROT_NONE address space costs no footprint, and the
            // host maps its sparse files over that block. Without it the host
            // mmap'd 5 GiB at nnosInitialize into the 3.96 GiB hole the framework's
            // 2.04 GiB span left in the TV's one 6 GiB hole and died (errno 12).
            unsetenv("DM_AS_AT")
            unsetenv("DM_AS_SIZE")
            setenv("DM_GUEST_FILE_DIR", caches.path, 1)
            setenv("DM_GUEST_FILE_MIN_FREE", "268435456", 1)
            // iOS-only host features stay off on a TV, whatever env.txt or the game's
            // settings carried over from the phone: MetalFX (no MetalFX framework on
            // tvOS -- the present's scaler would weak-bind its classes to zero) and
            // phone/touch haptics (no taptic engine, no touch pad). Controller
            // rumble is the physical pad's own and is not touched here.
            setenv("DM_PRESENT_UPSCALE", "off", 1)
            setenv("DM_PHONE_HAPTICS", "0", 1)
            setenv("DM_TOUCH_HAPTICS", "0", 1)
            LaunchBreadcrumb.markPlay("play-guest-file-env")
        }
        setenv("IBUILDER_DOCS_ROOT", Engine.documents.path, 1)
        LaunchBreadcrumb.markPlay("play-run-chain")
        // Heartbeat during the boot too (builds already had one): if jetsam or the
        // watchdog kills the game, the chain log's last beat names the stage, the
        // memory line and the thermal state at the kill.
        beatTask?.cancel()
        beatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if Task.isCancelled { break }
                await MainActor.run { RunJournal.beat(self?.stageText ?? "") }
            }
        }
        Task.detached(priority: .userInitiated) {
            let rc = gameapp_run_chain()
            LaunchBreadcrumb.markPlay("play-chain-returned-\(rc)")
            await MainActor.run {
                self.beatTask?.cancel()
                self.beatTask = nil
                // the chain came back, so this process was not killed: the marker goes even on a path of the chain that left it
                if RunJournal.running { RunJournal.finish() }
                PerfMeter.shared.stop()
                self.lastRC = rc
                self.lastResult = String(localized: "jeu : code \(rc)")
                self.stageText = rc == 0 ? String(localized: "terminé") : String(localized: "arrêté")
                // the player's Quit tore the host down in this process (`Engine.quitGame`): a game that ended, not a failure to report
                let quitByPlayer = rc == 0 && Engine.hostTornDownInProcess
                // the core refused this boot before loading anything (a spent host, a framework image already loaded): no game ran
                let reloadRefused = ibuilder_boot_refused_reload() != 0
                // the host is spent (the player's quit tore it down, or its entry point returned): the accelerator switches set for this run leave the process environment
                // (a build or a shader preparation that follows would read them)
                if ibuilder_host_spent() != 0 {
                    for key in self.activeAcceleratorKeys { unsetenv(key) }
                    self.activeAcceleratorKeys = []
                }
                // the chain came back: the game is not starting any more, so the overlay must not keep saying it is
                // Stage 5 records dlopen/dlsym failures verbatim in .diag/boot-error.txt:
                // surface the dlerror text itself, never a bare code the player cannot act on.
                let bootError = LaunchBreadcrumb.bootError
                self.playFailure = quitByPlayer ? nil
                    : reloadRefused ? Self.reopenToPlayText
                    : Self.bootFailureText(rc: rc) + (bootError.map { "\n\($0)" } ?? "")
                self.running = false
                FlagDoctor.shared.bootReturned(gameID: self.lastRunGameID, rc: rc, playerQuit: quitByPlayer, reloadRefused: reloadRefused)
            }
        }
    }

    /// What the player is told when a game already ran (and was quit) in this session: the engine is loaded once per process.
    nonisolated static var reopenToPlayText: String {
        String(localized: "Un jeu a déjà tourné dans cette session : ferme iBuilderNX puis rouvre-le pour lancer un jeu.")
    }

    /// What the player is told when the chain's run ended without a game (`gameapp_run_chain` returned `rc`; the library's own codes, `IBUILDER_RC_*`).
    nonisolated static func bootFailureText(rc: Int32) -> String {
        switch rc {
        case 3: return String(localized: "Le jeu construit est introuvable : relance un build.")
        case 4: return String(localized: "Ce jeu n'a pas de bibliothèque de shaders : prépare les shaders, puis relance le jeu.")
        case 5: return String(localized: "Le build n'a pas produit de jeu jouable : relance un build.")
        case 2:
            let base = String(localized: "Le moteur n'a pas pu démarrer (code 2 : configuration du jeu introuvable) : relance le jeu, ou un build si cela continue.")
            return lastConfigDiag.isEmpty ? base : base + "\n" + lastConfigDiag
        case 130, 131: return String(localized: "Le démarrage a été interrompu.")
        case 0: return String(localized: "Le jeu s'est arrêté avant d'afficher une image.")
        default: return String(localized: "Le jeu n'a pas pu démarrer (code \(rc)) : relance un build si cela se répète.")
        }
    }

    /// Why a launch has nothing to boot, before the chain is asked to: the player's text and the journal's. nil when the framework and the config are there.
    nonisolated static func nothingToBoot(frameworkBuilt: Bool, hasConfig: Bool) -> (text: String, journal: String)? {
        if !frameworkBuilt {
            return (String(localized: "Le jeu construit est introuvable : relance un build."), "pas de framework construit dans le conteneur actuel")
        }
        if !hasConfig {
            return (String(localized: "Le jeu construit est introuvable : relance un build."), "pas de gameapp.config : aucun build n'a été fait ici")
        }
        return nil
    }

    var frameworkPath: URL { ExportedGame.isPlayer ? ExportedGame.frameworkURL : Engine.documents.appendingPathComponent("DmGameProbe.framework/DmGameProbe") }
    var frameworkBuilt: Bool { FileManager.default.fileExists(atPath: frameworkPath.path) }

    /// `-demoBuild running|paused|failed` (a launch argument, for screenshots only): puts the published state of a build in front of the screens WITHOUT running the
    /// chain, so the build screen can be looked at on a simulator that has no game to build.  Nothing is started, nothing is written, the marker is untouched.
    func applyDemo(_ mode: String, container: String) {
        guard !running else { return }
        let now = Date()
        currentContainer = container
        startedAt = now.addingTimeInterval(-125)
        stageStarts = [1: now.addingTimeInterval(-120), 2: now.addingTimeInterval(-96), 3: now.addingTimeInterval(-61), 4: now.addingTimeInterval(-38)]
        shaderPace.reset()
        shaderPace.record(done: 450, total: 5009, at: now.addingTimeInterval(-38))
        shaderPace.record(done: 1204, total: 5009, at: now)
        stageIndex = 4
        stageCount = 5
        stageText = "translating the shaders (1204/5009 shaders)"
        lastProgressText = stageText
        stageFraction = 0.52
        lines = ["stage 1/5: reading the container", "stage 2/5: rewriting the modules (main, subsdk0, sdk)", "stage 3/5: profile ready",
                 "stage 4/5: translating the shaders (1204/5009 shaders)", "progress: 1204/5009", "shader 1204: ok (0.04 s)",
                 "[ORANGE] shader 1187: texture type not handled, a fallback is used"]
        switch mode {
        case "paused": running = false; pausedContainer = container; lastRC = 131; stageText = String(localized: "arrêté")
        case "failed": running = false; pausedContainer = nil; lastRC = 1; stageText = String(localized: "arrêté")
        default: running = true; pausedContainer = nil; lastRC = nil
        }
    }

    /// « Écarter le build partiel »: the paused build is no longer one.
    func forgetPause() {
        pausedContainer = nil
        lastStartParams = nil
    }

    func stop(cancel: Bool) {
        let want = cancel ? 2 : 1
        guard running, want > stopRequest else { return }
        stopping = true
        preChainStop?.set()
        stopRequest = Int(ibuilder_request_stop(Int32(want)))
        logLock.lock()
        stopWanted = max(stopWanted, Int32(want))
        logLock.unlock()
        appendLine("[app] arrêt demandé (\(cancel ? "annuler" : "pause"))")
    }

    // MARK: - Callbacks from the library (any thread)

    nonisolated fileprivate func appendLine(_ line: String) {
        let text = line.trimmingCharacters(in: .newlines)
        guard !text.isEmpty else { return }
        print("[chain] \(text)")
        let said = Self.profileSourceLine(text)
        var scheduleFlush = false
        logLock.lock()
        pendingLines.append(text)
        if let said { pendingLines.append(said) }
        if !flushScheduled {
            flushScheduled = true
            scheduleFlush = true
        }
        logLock.unlock()
        if scheduleFlush {
            Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(nanoseconds: 150_000_000)
                await self?.flushPendingLinesNow()
            }
        }
    }

    private func flushPendingLinesNow() {
        logLock.lock()
        let batch = pendingLines
        pendingLines.removeAll(keepingCapacity: true)
        flushScheduled = false
        logLock.unlock()
        guard !batch.isEmpty else { return }
        if batch.contains(Self.provisionalUpstreamOffLine) { provisionalWithUpstreamOff = true }
        lines.append(contentsOf: batch)
        if lines.count > 400 { lines.removeFirst(lines.count - 400) }
    }

    /// The profile stage's last line (`profile source: ...`, ibuilder_profile::derive) said in French in the Build log.
    nonisolated static let provisionalUpstreamOffLine = "profil : provisoire (déduit du jeu) — Réglages › Profils en ligne pourrait en trouver un"

    nonisolated static func profileSourceLine(_ text: String) -> String? {
        guard text.hasPrefix("profile source: ") else { return nil }
        let rest = text.dropFirst("profile source: ".count)
        if rest.hasPrefix("registered") { return "profil : table embarquée dans l'app (jeu connu)" }
        if rest.hasPrefix("upstream cache") { return "profil : seedds/nxnative, servi par le cache (aucune requête)" }
        if rest.hasPrefix("upstream fetched") { return "profil : seedds/nxnative, téléchargé et vérifié" }
        if rest.hasPrefix("provisional") {
            return rest.contains("profile_upstream=0") ? provisionalUpstreamOffLine : "profil : provisoire (déduit du jeu)"
        }
        return nil
    }

    nonisolated fileprivate func progress(k: Int, n: Int, text: String, fraction: Double) {
        Task { @MainActor in
            if k > 0, self.stageStarts[k] == nil { self.stageStarts[k] = Date() }
            self.stageIndex = k
            self.stageCount = n
            self.stageText = text
            self.lastProgressText = text
            self.stageFraction = fraction
            if let c = BuildClock.shaderCounter(text) {
                self.shaderPace.record(done: c.done, total: c.total, at: Date())
            }
        }
    }
}

// The C function pointers cannot capture, so they recover the runner from `user`.
private let chainLog: @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?) -> Void = { user, _, line in
    guard let user, let line else { return }
    let runner = Unmanaged<ChainRunner>.fromOpaque(user).takeUnretainedValue()
    runner.reapplyStop()
    runner.appendLine(String(cString: line))
}

private let chainProgress: @convention(c) (UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, Double) -> Void = { user, k, n, text, fraction in
    guard let user else { return }
    let runner = Unmanaged<ChainRunner>.fromOpaque(user).takeUnretainedValue()
    runner.reapplyStop()
    runner.progress(k: Int(k), n: Int(n), text: text.map { String(cString: $0) } ?? "", fraction: fraction)
}

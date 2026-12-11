import Combine
import Foundation
import Metal
import UIKit

/// Per-frame GPU cost and thermal state: the two numbers the accelerator decisions of 2026-11-28 are
/// judged on (bindless Tier 2 closed on cache cost, ICB closed because the indirect draw arguments
/// already exist, MetalFX spatial direct kept as an option with a 3 ms budget).
///
/// GPU time is `([commandBuffer GPUEndTime] - [commandBuffer GPUStartTime]) * 1000`, the formula the
/// engine uses for its own per-frame column.  Two sources feed the meter and every line says which:
///
///   * `app`    — a command buffer this app encoded itself (`record(_:)`);
///   * `engine` — a playing game's frames.  The command buffers there belong to the engine, which
///                tags each of them and exports `mtl_gpu_ms(frame)` (the same subtraction, summed
///                over the frame's buffers) plus `dm_nvn_frame_count()`.  The app samples them once
///                a second; `mtl_gpu_ms` answers −1 until every buffer of the frame has completed,
///                and those frames are retried, never counted as zero.
///
/// `mean`/`p95` are `nil` until a source has produced a number: the journal then writes
/// `"gpu_ms": null`, never a 0 that a reader would take for "this frame was free".
///
/// The journal is `Documents/.diag/perf.jsonl`, one line per second and one at start and at stop, so
/// a run with MetalFX on and the same run with it off can be diffed line for line.
/// Not actor-isolated on purpose: `record` is called from whichever thread completed a command
/// buffer, so the sample ring is behind a lock and everything that publishes or writes the journal
/// is driven from the main run loop.
final class PerfMeter: ObservableObject {
    static let shared = PerfMeter()

    /// The scaler's own budget: above it MetalFX costs more than it buys on this device.
    static let metalFXBudgetMs = 3.0
    /// The rolling window: 300 frames ≈ 5 s at 60 fps.
    static let window = 300

    @Published private(set) var mean: Double?
    @Published private(set) var p95: Double?
    @Published private(set) var liveFps: Double?
    @Published private(set) var liveFrameMs: [Double] = []
    @Published private(set) var count = 0
    @Published private(set) var thermal: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    @Published private(set) var warning: String?
    /// the same warning in French, as the JSONL has always had it (the UI shows `warning`, localized)
    private var warningLog: String?
    /// Where the numbers come from: `app`, `engine`, `app+engine`, or `none`.
    @Published private(set) var source = "none"
    /// Whether the run being measured asked for MetalFX.
    private(set) var metalFX = false
    /// Game ID of the currently running session (nil when stopped).
    private(set) var activeGameID: String?
    /// Game ID of the most recently started session (kept after `stop()` so QualityAdvisor can inspect it).
    private(set) var lastGameID: String?

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "perf-log-io", qos: .utility)
    private var samples = [Double](repeating: 0, count: PerfMeter.window)
    private var sampleWriteIdx = 0
    private var sampleCount = 0
    private var sources: Set<String> = []
    private var sampledThrough: UInt64 = 0
    private var ingestedAhead: Set<UInt64> = []
    private var timer: Timer?
    private var thermalObserver: NSObjectProtocol?
    private(set) var started = false
    private var warned = false
    private var appliedLink120 = false
    private var sessionStart = Date()
    private var sessionPoints: [SessionPoint] = []
    /// what the session runs with, taken at its start for the « réglages mesurés » history (`SessionHistory`)
    private var sessionContext: SessionSummary?
    private var lastFrameCount: UInt64 = 0
    private var lastFrameTick = Date()
    private var ticksSinceSave = 0
    private var lastPlaytimeAccountedSec = 0

    // MARK: - The journal

    static var file: URL {
        Engine.documents.appendingPathComponent(".diag", isDirectory: true)
            .appendingPathComponent("perf.jsonl")
    }

    // MARK: - Lifecycle

    /// Called when a game's run starts (before the boot, so the MetalFX flag is already known).
    func start(metalFX: Bool, gameID: String? = nil) {
        stopTimer()
        self.metalFX = metalFX
        self.activeGameID = gameID
        self.lastGameID = gameID
        started = true
        warned = false
        appliedLink120 = false
        sessionStart = Date()
        sessionPoints.removeAll()
        lastFrameCount = 0
        lastFrameTick = sessionStart
        ticksSinceSave = 0
        lastPlaytimeAccountedSec = 0
        liveFps = nil
        liveFrameMs = []
        ingestedAhead.removeAll()
        DynamicScaleGovernor.shared.configure(gameID: gameID)
        sessionContext = gameID.map(Self.sessionContext(gameID:))
        lock.lock()
        sampleWriteIdx = 0
        sampleCount = 0
        sources.removeAll()
        lock.unlock()
        sampledThrough = 0
        count = 0
        mean = nil
        p95 = nil
        source = "none"
        thermal = ProcessInfo.processInfo.thermalState
        try? FileManager.default.createDirectory(
            at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A run appends to the file: the previous run's lines are evidence, not noise.
        append(event: "start")
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // Delivered on the main queue: the notification is posted from whichever thread the OS
        // noticed the change on, and everything published here must be touched from one thread.
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.thermalChanged() }
    }

    func flushSessionSnapshot(sync: Bool = false) {
        guard let gid = activeGameID else { return }
        let elapsed = max(0, Int(Date().timeIntervalSince(sessionStart).rounded()))
        let delta = elapsed - lastPlaytimeAccountedSec
        if delta > 0 {
            lastPlaytimeAccountedSec = elapsed
            UIPrefs.addPlaytime(delta, for: gid)
        }
        guard !sessionPoints.isEmpty else { return }
        let fpsList = sessionPoints.map(\.fps).filter { $0 > 0 }
        let avgFps = fpsList.isEmpty ? 0 : fpsList.reduce(0, +) / Double(fpsList.count)
        let peakThermal = sessionPoints.map(\.thermalRaw).max() ?? thermal.rawValue
        let peakMem = sessionPoints.map(\.memMB).max() ?? 0
        let rec = SessionRecord(
            recordedAt: Date(),
            avgFps: avgFps,
            avgGpuMs: SessionRecord.averageGpuMs(sessionPoints),
            peakThermalRaw: peakThermal,
            peakMemMB: peakMem,
            points: sessionPoints
        )
        let docs = Engine.documents
        let summary = sessionSummary(rec)
        let write = {
            _ = SessionTelemetryStore.save(rec, titleID: gid, documentsDir: docs)
            if let summary {
                SessionHistory.record(summary, titleID: gid, documents: docs)
                // a trial that ran long enough to be compared is over: the comparison card takes it from here
                if summary.trial != nil, summary.durationSec >= SessionHistory.minComparableSec {
                    SessionHistory.setTrial(nil, titleID: gid, documents: docs)
                }
            }
        }
        if sync { ioQueue.sync(execute: write) } else { ioQueue.async(execute: write) }
    }

    /// The session's start: its settings, the build and the mods it runs, the battery, the trial it is.
    private static func sessionContext(gameID: String) -> SessionSummary {
        let docs = Engine.documents
        // No battery on a TV: skip the iOS device properties entirely.
        let level: Float = DeviceCompat.isTV ? -1 : {
            UIDevice.current.isBatteryMonitoringEnabled = true
            return UIDevice.current.batteryLevel
        }()
        let stamp = (try? String(contentsOf: docs.appendingPathComponent("gameapp.framework"), encoding: .utf8)) ?? ""
        let mods = Mods.list(titleId: gameID).filter(\.enabled).map { m in
            ([m.name] + m.patches.filter(\.on).map { "p:" + $0.name } + m.cheats.filter(\.on).map { "c:" + $0.name }).joined(separator: ",")
        }.sorted().joined(separator: ";")
        return SessionSummary(
            startedAt: Date(), durationSec: 0, avgFps: 0, avgGpuMs: nil, peakThermalRaw: 0, peakMemMB: 0,
            batteryStart: level >= 0 ? Double(level) : nil, batteryEnd: nil, charging: Self.onPower(),
            settings: Self.settingsSnapshot(gameID),
            build: SessionHistory.fingerprint(stamp), mods: SessionHistory.fingerprint(mods),
            trial: SessionHistory.trial(titleID: gameID, documents: docs),
            fpsEffective: GameSettingsFile.effective(gameID, "fps")?.value ?? "auto",
            changedDuringPlay: false, paused: false)
    }

    /// The game's explicit rows and its profile (`allExplicitRows` leaves `DM_PRESET` out; a change of profile is a change of settings).
    private static func settingsSnapshot(_ gameID: String) -> [String: String] {
        var rows = GameSettingsFile.allExplicitRows(gameID)
        rows["DM_PRESET"] = GameSettingsFile.preset(gameID)
        return rows
    }

    private static func onPower() -> Bool {
        if DeviceCompat.isTV { return true }
        let s = UIDevice.current.batteryState
        return s == .charging || s == .full
    }

    /// The history's entry for the session so far (nil when no context was taken).
    private func sessionSummary(_ rec: SessionRecord) -> SessionSummary? {
        guard var s = sessionContext else { return nil }
        s.startedAt = sessionStart
        // the seconds played, not the wall clock: the shader preparation, the boot and the time in the background are not the settings'
        s.durationSec = SessionHistory.playedSeconds(rec.points)
        if SessionHistory.wasPaused(rec.points) { s.paused = true }
        // a row changed during the game (the in-game menu writes settings.tsv): the session ran with two configurations
        if let gid = activeGameID,
           SessionHistory.comparableSettings(Self.settingsSnapshot(gid)) != SessionHistory.comparableSettings(s.settings) {
            s.changedDuringPlay = true
        }
        sessionContext?.paused = s.paused
        sessionContext?.changedDuringPlay = s.changedDuringPlay
        s.avgFps = rec.avgFps
        s.avgGpuMs = rec.avgGpuMs
        s.peakThermalRaw = rec.peakThermalRaw
        s.peakMemMB = rec.peakMemMB
        let level: Float = DeviceCompat.isTV ? -1 : UIDevice.current.batteryLevel
        s.batteryEnd = level >= 0 ? Double(level) : nil
        if Self.onPower() { s.charging = true }
        sessionContext?.charging = s.charging
        return s
    }

    func stop() {
        guard started else { return }
        tick()
        append(event: "stop")
        flushSessionSnapshot(sync: true)
        started = false
        activeGameID = nil
        DynamicScaleGovernor.shared.stop()
        stopTimer()
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        thermalObserver = nil
        RunJournal.app("perf : " + summary)
        ioQueue.sync {}
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Samples

    /// `([cb GPUEndTime] - [cb GPUStartTime]) * 1000` for a command buffer this app encoded.  A buffer
    /// that completed without a start time is skipped: its span would be the whole clock.
    func record(_ cb: MTLCommandBuffer) {
        let start = cb.gpuStartTime, end = cb.gpuEndTime
        guard start > 0, end >= start else { return }
        ingest((end - start) * 1000, source: "app")
    }

    private func ingest(_ ms: Double, source: String) {
        lock.lock()
        samples[sampleWriteIdx] = ms
        sampleWriteIdx = (sampleWriteIdx + 1) % Self.window
        if sampleCount < Self.window {
            sampleCount += 1
        }
        sources.insert(source)
        lock.unlock()
    }

    /// Reads the engine's own per-frame GPU time for the frames it has not reported yet.
    private func pump() {
        guard let gpu = Self.engineSymbol("mtl_gpu_ms", as: (@convention(c) (UInt64) -> Double).self),
              let frames = Self.engineSymbol("dm_nvn_frame_count", as: (@convention(c) () -> UInt64).self)
        else { return }
        let now = frames()
        guard now > 0 else { return }
        if !appliedLink120 {
            appliedLink120 = true
            if DynamicScaleGovernor.wants120Hz() {
                Self.engineSymbol("mtl_link_mode_set", as: (@convention(c) (Int32) -> Void).self)?(2)
                NotificationCenter.default.post(
                    name: .coolBoostStateChanged,
                    object: nil,
                    userInfo: ["fpsCap": DynamicScaleGovernor.nominalFpsCap()]
                )
            }
        }
        // The engine fills a frame's GPU time a few frames late (its buffers have completed by then);
        // a 64-frame window is four times that, so a sample is never lost to the delay.
        let floor: UInt64 = now > 64 ? now - 64 : 1
        if floor > sampledThrough + 1 {
            sampledThrough = floor - 1
        }
        ingestedAhead = ingestedAhead.filter { $0 >= floor }
        for f in floor...now where f > sampledThrough {
            if ingestedAhead.contains(f) { continue }
            let ms = gpu(f)
            if ms >= 0 {
                ingest(ms, source: "engine")
                ingestedAhead.insert(f)
            }
        }
        while ingestedAhead.remove(sampledThrough + 1) != nil {
            sampledThrough += 1
        }
    }

    private func tick() {
        guard started else { return }
        pump()
        publish()
        DynamicScaleGovernor.shared.step(p95Ms: p95, thermal: thermal)
        append(event: nil)
        ticksSinceSave += 1
        if ticksSinceSave >= 15 {
            ticksSinceSave = 0
            flushSessionSnapshot(sync: false)
        }
    }

    /// Returns up to `limit` most recent samples from the circular buffer in chronological order (oldest → newest).
    static func recentSamples(buffer: [Double], count: Int, writeIdx: Int, limit: Int) -> [Double] {
        let cap = buffer.count
        let n = min(limit, min(count, cap))
        guard n > 0 else { return [] }
        let start = ((writeIdx - n) % cap + cap) % cap
        if start + n <= cap {
            return Array(buffer[start..<(start + n)])
        }
        return Array(buffer[start..<cap]) + Array(buffer[0..<(start + n - cap)])
    }

    private func publish() {
        lock.lock()
        let values = Array(samples.prefix(sampleCount))
        let recent = Self.recentSamples(buffer: samples, count: sampleCount, writeIdx: sampleWriteIdx, limit: 30)
        let names = sources
        lock.unlock()
        count = values.count
        source = names.isEmpty ? "none" : names.sorted().joined(separator: "+")
        thermal = ProcessInfo.processInfo.thermalState
        guard !values.isEmpty else {
            mean = nil
            p95 = nil
            warning = warningLine()
            warningLog = warningLine(log: true)
            return
        }
        let sorted = values.sorted()
        mean = values.reduce(0, +) / Double(values.count)
        p95 = sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * 0.95).rounded()))]
        liveFrameMs = recent
        let now = Date()
        let dt = now.timeIntervalSince(lastFrameTick)
        if dt >= 0.4, let framesFn = Self.engineSymbol("dm_nvn_frame_count", as: (@convention(c) () -> UInt64).self) {
            let cur = framesFn()
            if lastFrameCount > 0 && cur >= lastFrameCount {
                liveFps = Double(cur - lastFrameCount) / dt
            }
            lastFrameCount = cur
            lastFrameTick = now
        } else if let mean, mean > 0 {
            liveFps = min(120, 1000.0 / mean)
        }
        let elapsed = max(0, Int(now.timeIntervalSince(sessionStart).rounded()))
        sessionPoints.append(SessionPoint(
            tSec: elapsed,
            fps: liveFps ?? (mean.map { $0 > 0 ? min(120, 1000.0 / $0) : 0 } ?? 0),
            gpuMs: mean,
            thermalRaw: thermal.rawValue,
            memMB: Self.processResidentMB()
        ))
        warning = warningLine()
        warningLog = warningLine(log: true)
    }

    private static func processResidentMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Int(info.phys_footprint / (1024 * 1024))
    }

    /// Warn on sustained high frame time (p95 > 33.3 ms) or thermal state leaving `.nominal`/`.fair` for `.serious`/`.critical`.
    private func warningLine(log: Bool = false) -> String? {
        var parts: [String] = []
        if let p95, p95 > 33.3 {
            if log {
                parts.append(String(format: "GPU p95 %.1f ms > 33.3 ms", p95))
            } else {
                parts.append(String(localized: "GPU p95 \(String(format: "%.1f", p95)) ms > 33.3 ms"))
            }
        }
        if thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            if log {
                parts.append("thermique \(thermalLabel) : iOS va sous-cadencer")
            } else {
                parts.append(String(localized: "thermique \(thermalDisplay) : iOS va sous-cadencer"))
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func thermalChanged() {
        thermal = ProcessInfo.processInfo.thermalState
        warning = warningLine()
        warningLog = warningLine(log: true)
        append(event: "thermal")
    }

    // MARK: - What the UI prints

    /// `thermalLabel` is what the JSONL records (French, never translated); this is what the screen says.
    var thermalDisplay: String {
        switch thermal {
        case .nominal: String(localized: "nominal")
        case .fair: String(localized: "correct")
        case .serious: String(localized: "sérieux")
        case .critical: String(localized: "critique")
        @unknown default: String(localized: "inconnu")
        }
    }

    var thermalLabel: String {
        switch thermal {
        case .nominal: "nominal"
        case .fair: "correct"
        case .serious: "sérieux"
        case .critical: "critique"
        @unknown default: "inconnu"
        }
    }

    var hudLine: String {
        let g = mean.map { String(format: "GPU %.1f ms", $0) } ?? "GPU —"
        let p = p95.map { String(format: "p95 %.1f", $0) } ?? "p95 —"
        let base = String(localized: "\(g) (\(p), \(source)) · thermique \(thermalDisplay)")
        let cb = DynamicScaleGovernor.shared.stageLabel
        return cb.isEmpty ? base : "\(base) · \(cb)"
    }

    var summary: String {
        let g = mean.map { String(format: "%.1f", $0) } ?? "—"
        let p = p95.map { String(format: "%.1f", $0) } ?? "—"
        var line = String(localized: "GPU \(g) ms de moyenne, p95 \(p) ms sur \(count) frames (\(source)) · thermique \(thermalDisplay)")
        if metalFX { line += " · " + String(localized: "MetalFX activé") }
        if let warning { line += " · \(warning)" }
        return line
    }

    // MARK: - The JSONL line

    private static let isoFormatter = ISO8601DateFormatter()
    private static let maxLogBytes: Int64 = 2 * 1024 * 1024

    private func append(event: String?) {
        let now = Date()
        let frame = sampledThrough
        let meanVal = mean
        let p95Val = p95
        let countVal = count
        let sourceVal = source
        let thermalVal = thermalLabel
        let metalFXVal = metalFX
        let warnVal = warningLog
        let url = Self.file
        ioQueue.async {
            var row: [String: Any] = [
                "t": Self.isoFormatter.string(from: now),
                "frame": frame,
                "gpu_ms_mean": meanVal.map { ($0 * 1000).rounded() / 1000 } ?? NSNull(),
                "gpu_ms_p95": p95Val.map { ($0 * 1000).rounded() / 1000 } ?? NSNull(),
                "gpu_ms_n": countVal,
                "gpu_source": sourceVal,
                "thermal": thermalVal,
                "metalFX": metalFXVal,
            ]
            if let event { row["event"] = event }
            if let warnVal { row["warn"] = warnVal }
            guard JSONSerialization.isValidJSONObject(row),
                  let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
                  var line = String(data: data, encoding: .utf8)
            else { return }
            line += "\n"
            let payload = Data(line.utf8)

            let fm = FileManager.default
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber,
               size.int64Value > Self.maxLogBytes {
                let backup = url.appendingPathExtension("1")
                try? fm.removeItem(at: backup)
                try? fm.moveItem(at: url, to: backup)
            }

            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: payload)
            } else {
                try? payload.write(to: url)
            }
        }
    }

    // MARK: - The engine's exports

    /// Resolved on first use: the host is `dlopen`ed at boot, so a lookup before a run legitimately
    /// fails.  `RTLD_DEFAULT` keeps it to whatever is loaded in this process.
    private static var symbols: [String: UnsafeMutableRawPointer] = [:]

    private static func engineSymbol<T>(_ name: String, as: T.Type) -> T? {
        // a host torn down by the player's in-process quit keeps its code mapped but not its state: a cached pointer must not be called any more
        guard ibuilder_host_torn_down() == 0 else { return nil }
        if let cached = symbols[name] { return unsafeBitCast(cached, to: T.self) }
        guard let sym = name.withCString({ ibuilder_host_symbol($0) }) ?? dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        symbols[name] = sym
        return unsafeBitCast(sym, to: T.self)
    }
}

import Foundation

/// Launch-stage breadcrumb: `HyperCoreApp`'s launch steps, the tvOS launch gate and the player
/// home write the stage they reached. If a launch dies before the home screen (on tvOS a
/// weak-imported iOS-only API binds to zero and calling it vanishes the app to the home screen
/// with no error dialog), the NEXT launch reads the leftover stage and shows it, so a silent
/// exit still leaves a visible clue.
///
/// Kept in `UserDefaults` as well as `.diag/launch-stage.txt` under `Engine.documents`
/// (Caches on a TV, where the raw `.documentDirectory` is not writable): the file is written
/// with an explicit `fsync` BEFORE anything else, because `UserDefaults.synchronize()` is
/// queued through cfprefsd and a SIGSEGV a millisecond later (the tvOS Diagnostics tap,
/// 0.3.17: no `diag-open` anywhere in the log) loses it. The history lives in the same file
/// (one `HH:mm:ss stage` per line, last 16) so it survives the same way.
enum LaunchBreadcrumb {
    private static let defaultsKey = "launch-stage"
    private static let historyKey = "launch-stage-history"
    private static var file: URL {
        Engine.documents.appendingPathComponent(".diag/launch-stage.txt")
    }
    private static var historyFile: URL {
        Engine.documents.appendingPathComponent(".diag/launch-history.txt")
    }

    /// The stage the previous launch died at, read once before this launch overwrites it.
    /// nil when the previous launch reached the home screen (or there was none).
    static let previousDeadStage: String? = {
        let fromDefaults = UserDefaults.standard.string(forKey: defaultsKey)
        let fromFile = try? String(contentsOf: file, encoding: .utf8)
        guard let text = fromDefaults ?? fromFile else { return nil }
        let stage = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (stage.isEmpty || stage == "home") ? nil : stage
    }()

    /// Play-path stages (`play-tap` … `play-run-chain`, then `play-chain-returned-<rc>`):
    /// a tap on Play that vanishes to the TV home screen leaves the last stage for the next
    /// launch's home banner. TV only — iOS behaviour is unchanged. The first presented frame
    /// marks `home` again (`BootOverlay`), so a game that ran leaves no stale warning.
    static func markPlay(_ stage: String) {
        guard DeviceCompat.isTV else { return }
        mark(stage)
    }

    /// The last stages this and previous launches reached, oldest first, each
    /// "HH:mm:ss stage": one screenshot of Diagnostics then shows exactly where a
    /// launch or a Play stopped (gate step, play-chain, guest-file env, first frame).
    static var history: [String] {
        let fromDefaults = UserDefaults.standard.stringArray(forKey: historyKey) ?? []
        let fromFile = ((try? String(contentsOf: historyFile, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
        // The fsynced file is the one that survives a crash; defaults only ever lag it.
        return fromFile.count >= fromDefaults.count ? fromFile : fromDefaults
    }

    static var currentStage: String? { UserDefaults.standard.string(forKey: defaultsKey) }

    static func mark(_ stage: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        var h = history
        h.append("\(f.string(from: Date())) \(stage)")
        h = Array(h.suffix(16))
        // The files first, fsynced: this is the copy that must exist if the very next line of
        // code is the one that kills the process. Defaults follow for the readers that use them.
        writeSynced(stage + "\n", to: file)
        writeSynced(h.joined(separator: "\n") + "\n", to: historyFile)
        UserDefaults.standard.set(stage, forKey: defaultsKey)
        UserDefaults.standard.set(h, forKey: historyKey)
        UserDefaults.standard.synchronize()
    }

    /// Write `text` to `url` and fsync before returning (no atomic rename: a torn last line
    /// still names the stage, and the rename's directory entry is one more thing to lose).
    private static func writeSynced(_ text: String, to url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { _ = fm.createFile(atPath: url.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        try? handle.truncate(atOffset: 0)
        try? handle.write(contentsOf: Data(text.utf8))
        try? handle.synchronize()
    }
}

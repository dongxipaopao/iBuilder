import Foundation

/// Launch-stage breadcrumb: `HyperCoreApp`'s launch steps, the tvOS launch gate and the player
/// home write the stage they reached. If a launch dies before the home screen (on tvOS a
/// weak-imported iOS-only API binds to zero and calling it vanishes the app to the home screen
/// with no error dialog), the NEXT launch reads the leftover stage and shows it, so a silent
/// exit still leaves a visible clue.
///
/// Kept in `UserDefaults` AND in `.diag/` under the real documents root (`Engine.documents`:
/// Caches on tvOS, where Documents is not writable). Every mark is written synchronously and
/// fsync'd (`synchronizeFile`) before the step it names runs, so a crash, jetsam kill or
/// watchdog kill a millisecond later still leaves the stage on disk.
enum LaunchBreadcrumb {
    private static let defaultsKey = "launch-stage"
    private static let historyKey = "launch-stage-history"
    private static var diagDir: URL {
        Engine.documents.appendingPathComponent(".diag", isDirectory: true)
    }
    private static var file: URL { diagDir.appendingPathComponent("launch-stage.txt") }
    private static var historyFile: URL { diagDir.appendingPathComponent("launch-stage-history.txt") }
    /// The boot error the Rust stage 5 recorded (dlopen/dlerror, missing entry point), if any.
    static var bootErrorFile: URL { diagDir.appendingPathComponent("boot-error.txt") }

    private static var capturedPrevious: String??
    /// Read the leftover stage BEFORE this launch overwrites it. `performLaunchInit` calls this
    /// first thing: reading it lazily (the old `static let`) meant the gate/home banner showed
    /// this launch's own "tv-gate-pending" forever, never the stage the last launch died at.
    static func capturePrevious() {
        guard capturedPrevious == nil else { return }
        // The file first: Rust stage 5 writes it (fsync) without touching UserDefaults,
        // so it can be newer than the defaults copy when the death was inside the boot.
        let fromFile = try? String(contentsOf: file, encoding: .utf8)
        let fromDefaults = UserDefaults.standard.string(forKey: defaultsKey)
        let text = (fromFile ?? fromDefaults)?.trimmingCharacters(in: .whitespacesAndNewlines)
        capturedPrevious = (text == nil || text!.isEmpty || text == "home") ? nil : text
    }

    /// The stage the previous launch died at (nil when it reached the home screen).
    static var previousDeadStage: String? {
        capturePrevious()
        return capturedPrevious ?? nil
    }

    /// The last boot error text stage 5 left (dlerror verbatim), or nil.
    static var bootError: String? {
        let text = (try? String(contentsOf: bootErrorFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty ?? true) ? nil : text
    }

    static func clearBootError() {
        try? FileManager.default.removeItem(at: bootErrorFile)
    }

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
        // The fsynced history file first: UserDefaults is queued through cfprefsd, so a
        // SIGSEGV right after a mark (the tvOS Diagnostics tap) loses the defaults copy --
        // the file was written for exactly that death and must be the one read back.
        let fromFile = ((try? String(contentsOf: historyFile, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
        let fromDefaults = UserDefaults.standard.stringArray(forKey: historyKey) ?? []
        return fromFile.count >= fromDefaults.count ? fromFile : fromDefaults
    }

    static var currentStage: String? { UserDefaults.standard.string(forKey: defaultsKey) }

    /// Append to the history WITHOUT replacing the current stage: diagnostics opening
    /// must not erase the Play stage the next launch needs to name.
    static func noteHistory(_ stage: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        var h = history
        h.append("\(f.string(from: Date())) \(stage)")
        let kept = Array(h.suffix(24))
        UserDefaults.standard.set(kept, forKey: historyKey)
        UserDefaults.standard.synchronize()
        writeSynced(kept.joined(separator: "\n") + "\n", to: historyFile)
    }

    static func mark(_ stage: String) {
        UserDefaults.standard.set(stage, forKey: defaultsKey)
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        var h = history
        h.append("\(f.string(from: Date())) \(stage)")
        let kept = Array(h.suffix(24))
        UserDefaults.standard.set(kept, forKey: historyKey)
        UserDefaults.standard.synchronize()
        writeSynced(stage + "\n", to: file)
        writeSynced(kept.joined(separator: "\n") + "\n", to: historyFile)
    }

    /// Synchronous write + fsync: the stage must survive an instant process death.
    private static func writeSynced(_ text: String, to url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        try? h.truncate(atOffset: 0)
        try? h.write(contentsOf: Data(text.utf8))
        try? h.synchronize()
    }
}

import Foundation

/// Launch-stage breadcrumb: `HyperCoreApp`'s launch steps, the tvOS launch gate and the player
/// home write the stage they reached. If a launch dies before the home screen (on tvOS a
/// weak-imported iOS-only API binds to zero and calling it vanishes the app to the home screen
/// with no error dialog), the NEXT launch reads the leftover stage and shows it, so a silent
/// exit still leaves a visible clue.
///
/// Kept in `UserDefaults` as well as `Documents/.diag/launch-stage.txt`: on tvOS Documents is
/// not a place an app can count on writing (Caches and defaults are), and a breadcrumb that
/// never landed diagnoses nothing. `mark` synchronizes so the stage survives an instant death.
enum LaunchBreadcrumb {
    private static let defaultsKey = "launch-stage"
    private static let historyKey = "launch-stage-history"
    private static var file: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(".diag/launch-stage.txt")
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
        UserDefaults.standard.stringArray(forKey: historyKey) ?? []
    }

    static var currentStage: String? { UserDefaults.standard.string(forKey: defaultsKey) }

    static func mark(_ stage: String) {
        UserDefaults.standard.set(stage, forKey: defaultsKey)
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        var h = history
        h.append("\(f.string(from: Date())) \(stage)")
        UserDefaults.standard.set(Array(h.suffix(16)), forKey: historyKey)
        UserDefaults.standard.synchronize()
        let url = file
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? stage.write(to: url, atomically: true, encoding: .utf8)
    }
}

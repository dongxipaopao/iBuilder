import Foundation

/// Launch-stage breadcrumb: `HyperCoreApp.init` and the player home write the stage they
/// reached to `Documents/.diag/launch-stage.txt`. If a launch dies before the home screen
/// (on tvOS a weak-imported iOS-only API binds to zero and calling it vanishes the app to
/// the home screen with no error dialog), the NEXT launch reads the leftover stage and the
/// player home shows it, so a silent exit still leaves a visible clue.
enum LaunchBreadcrumb {
    private static var file: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(".diag/launch-stage.txt")
    }

    /// The stage the previous launch died at, read once before this launch overwrites it.
    /// nil when the previous launch reached the home screen (or there was none).
    static let previousDeadStage: String? = {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let stage = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (stage.isEmpty || stage == "home") ? nil : stage
    }()

    static func mark(_ stage: String) {
        let url = file
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? stage.write(to: url, atomically: true, encoding: .utf8)
    }
}

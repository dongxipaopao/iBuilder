import Foundation

/// The diagnostic logs the user shares (Réglages, a game's page, the exported player, the « nothing drawn » alert): one place, so every door
/// gives the same files and each one is scrubbed by `LogRedactor` before it leaves the device.
enum DiagnosticLogs {
    /// The decisions journal (`hc_core::decisions`, 256 KiB per file, the `.1` the previous generation) is « Pourquoi ? »'s source.
    static let logNames = ["gameapp.chain.log", "pipeline.stages.log", "gameapp.guest.log", "gameapp.ui.log",
                           "gameapp.decisions.tsv.1", "gameapp.decisions.tsv"]
    /// The tail of each log that is shared (the share sheet does not need megabytes).
    static let tailBytes = 512 * 1024

    /// The scrubbed tail of each log (and the previous run's verdict) written into a new folder of tmp/ (`TempSweepLogic` knows its name).
    static func stage(includePreviousRun: Bool = true) -> (folder: URL, files: [URL]) {
        let fm = FileManager.default
        let stage = fm.temporaryDirectory.appendingPathComponent("logs-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? fm.createDirectory(at: stage, withIntermediateDirectories: true)
        var files: [URL] = []
        for name in logNames {
            guard let data = tail(of: Engine.documents.appendingPathComponent(name)) else { continue }
            let dest = stage.appendingPathComponent(name)
            if (try? Data(LogRedactor.redact(String(decoding: data, as: UTF8.self)).utf8).write(to: dest)) != nil { files.append(dest) }
        }
        if includePreviousRun,
           let prev = try? String(contentsOf: Engine.documents.appendingPathComponent(".diag/previous-run.txt"), encoding: .utf8) {
            let dest = stage.appendingPathComponent("previous-run.txt")
            if (try? LogRedactor.redact(prev).write(to: dest, atomically: true, encoding: .utf8)) != nil { files.append(dest) }
        }
        // The launch/Play stage history: where a silent exit to the TV home screen stopped,
        // which no log file carries (it lives in UserDefaults, see `LaunchBreadcrumb`).
        let stages = LaunchBreadcrumb.history
        if !stages.isEmpty || LaunchBreadcrumb.previousDeadStage != nil {
            var lines = stages
            if let dead = LaunchBreadcrumb.previousDeadStage { lines.append("previous launch stopped at: \(dead)") }
            if let current = LaunchBreadcrumb.currentStage { lines.append("current stage: \(current)") }
            let dest = stage.appendingPathComponent("launch-stages.txt")
            if (try? lines.joined(separator: "\n").write(to: dest, atomically: true, encoding: .utf8)) != nil { files.append(dest) }
        }
        let airReport = AirReportStore.buildReport()
        if !airReport.games.isEmpty || !files.isEmpty {
            let dest = stage.appendingPathComponent("air-report.txt")
            if (try? airReport.text.write(to: dest, atomically: true, encoding: .utf8)) != nil { files.append(dest) }
        }
        return (stage, files)
    }

    /// Sanitizes a display title into a safe single filename prefix (no `/`, `:`, or leading `.`).
    static func safeArchivePrefix(_ name: String) -> String {
        var s = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "iBuilderNX" : s
    }

    /// One zip of the staged logs, named « <name> logs.zip » in tmp/ (removed once shared: `ShareSheet`), or nil when there is no log.
    static func zip(name: String) -> URL? {
        let fm = FileManager.default
        let (stage, files) = stage()
        defer { try? fm.removeItem(at: stage) }
        guard !files.isEmpty else { return nil }
        let safeName = safeArchivePrefix(name)
        var out: URL?
        var err: NSError?
        NSFileCoordinator().coordinate(readingItemAt: stage, options: [.forUploading], error: &err) { zipped in
            let dest = fm.temporaryDirectory.appendingPathComponent("\(safeName) logs.zip")
            try? fm.removeItem(at: dest)
            if (try? fm.copyItem(at: zipped, to: dest)) != nil { out = dest }
        }
        return out
    }

    /// One log of Documents/, its tail scrubbed, as a file in tmp/ to share (the log panel's share button).
    static func scrubbedCopy(of name: String) -> URL? {
        guard let data = tail(of: Engine.documents.appendingPathComponent(name)) else { return nil }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("logs-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(name)
        return (try? Data(LogRedactor.redact(String(decoding: data, as: UTF8.self)).utf8).write(to: dest)) != nil ? dest : nil
    }

    private static func tail(of url: URL) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0)
        var data = (try? h.readToEnd()) ?? Data()
        // a tail starts mid-line: the first partial line is dropped so a cut multi-byte character or half a secret is not shared
        if size > UInt64(tailBytes), let nl = data.firstIndex(of: 0x0A) { data = data.suffix(from: data.index(after: nl)) }
        return data
    }
}

/// Scans installed shader packs under `Documents/shaders/`, collects `pack.txt` + optional `air_fallback.tsv`,
/// redacts local paths & sensitive strings, and writes a temporary report file for Mail or `ShareSheet`.
enum AirReportStore {
    struct Payload: Identifiable {
        let id = UUID()
        let url: URL
        let recipient: String?
        let subject: String
        let body: String
    }

    static func currentEnvironment() -> AirReportLogic.EnvironmentInfo {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return AirReportLogic.EnvironmentInfo(
            appVersion: HostSurfaceProbe.appVersion,
            deviceModel: DeviceCompat.hardwareModel(),
            osVersion: "iOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        )
    }

    static func recipientEmail() -> String? {
        AirReportLogic.sanitizeRecipientEmail(
            Bundle.main.object(forInfoDictionaryKey: AirReportLogic.infoPlistEmailKey) as? String
        )
    }

    static func collectGames(docs: URL = Engine.documents) -> [AirReportLogic.GameAirReport] {
        let fm = FileManager.default
        let shadersRoot = docs.appendingPathComponent("shaders", isDirectory: true)
        guard let topEntries = try? fm.contentsOfDirectory(
            at: shadersRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var results: [AirReportLogic.GameAirReport] = []

        func readPack(dir: URL, titleID: String, profile: String) {
            let packURL = dir.appendingPathComponent("pack.txt")
            let tsvURL = dir.appendingPathComponent("air_fallback.tsv")
            let packTxt = try? String(contentsOf: packURL, encoding: .utf8)
            let tsvTxt = try? String(contentsOf: tsvURL, encoding: .utf8)
            guard packTxt != nil || tsvTxt != nil else { return }

            let summary = AirReportLogic.parsePackAirSummary(packTxt ?? "")
            let parsedTsv = tsvTxt.flatMap { AirReportLogic.parseAirFallbackTsv($0) }
            let title = gameTitle(for: titleID, docs: docs)
            results.append(AirReportLogic.GameAirReport(
                title: title,
                titleID: titleID,
                profile: profile,
                pack: summary,
                fallbacks: parsedTsv ?? [],
                hasFallbackTsv: parsedTsv != nil
            ))
        }

        for entry in topEntries {
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let name = entry.lastPathComponent
            if AirReportLogic.isTitleID(name) {
                readPack(dir: entry, titleID: name.uppercased(), profile: "legacy")
                continue
            }
            guard let subEntries = try? fm.contentsOfDirectory(
                at: entry,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for sub in subEntries {
                guard (try? sub.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let tid = sub.lastPathComponent
                guard AirReportLogic.isTitleID(tid) else { continue }
                readPack(dir: sub, titleID: tid.uppercased(), profile: name)
            }
        }

        return results.sorted {
            if $0.titleID != $1.titleID { return $0.titleID < $1.titleID }
            return $0.profile < $1.profile
        }
    }

    static func buildReport(docs: URL = Engine.documents) -> (env: AirReportLogic.EnvironmentInfo, games: [AirReportLogic.GameAirReport], text: String) {
        let env = currentEnvironment()
        let games = collectGames(docs: docs)
        let raw = AirReportLogic.formatReport(env: env, games: games)
        let containerPaths = [
            docs.path,
            docs.deletingLastPathComponent().path,
            FileManager.default.temporaryDirectory.path,
        ]
        let redacted = LogRedactor.redact(AirReportLogic.redactPaths(raw, containerPaths: containerPaths))
        return (env, games, redacted)
    }

    static func preparePayload(docs: URL = Engine.documents) -> Payload? {
        let (env, games, text) = buildReport(docs: docs)
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(AirReportLogic.reportFileName)
        guard (try? Data(text.utf8).write(to: dest, options: .atomic)) != nil else { return nil }
        return Payload(
            url: dest,
            recipient: recipientEmail(),
            subject: AirReportLogic.mailSubject(env: env, packCount: games.count),
            body: AirReportLogic.mailBody(env: env, games: games)
        )
    }

    private static func gameTitle(for titleID: String, docs: URL) -> String {
        let nameFile = docs.appendingPathComponent("games/\(titleID)/name.txt")
        if let raw = try? String(contentsOf: nameFile, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return titleID
    }
}

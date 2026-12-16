import Foundation
import UIKit

/// `Documents/Games/`: the zero-copy door that works with every certificate.
///
/// The picker in `asCopy: false` is refused outright when the signature is misaligned (FlareStore's
/// explicit profile), so the folder is not a fallback — it is the primary path.  A file dropped here
/// belongs to the app already: no security scope, no bookmark, no copy.
@MainActor
final class GamesFolder: ObservableObject {
    static let shared = GamesFolder()

    @Published private(set) var files: [URL] = []
    @Published private(set) var lastScan = "jamais"

    private var pollTask: Task<Void, Never>?

    static let kinds: Set<String> = ["nsp", "xci", "nsz", "xcz", "ibz", "nup"]

    var url: URL { Engine.gamesRootDir }

    /// Created at launch with a placeholder so the folder shows up in the Files app before the user
    /// has dropped anything (an empty folder is not always listed).
    func prepare() {
        let fm = FileManager.default
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        let placeholder = url.appendingPathComponent(".placeholder")
        if !fm.fileExists(atPath: placeholder.path) {
            try? Data("dépose ici un .nup / .nsp / .xci / .nsz / .xcz : il apparaîtra dans la Bibliothèque, sans copie et sans sélecteur.\n".utf8)
                .write(to: placeholder)
        }
        adoptLegacyFolder()
        scan()
        startPolling()
    }

    /// A build of the day created `Documents/Jeux/`; its drops are moved into the single folder and
    /// the empty shell is removed.
    private func adoptLegacyFolder() {
        let legacy = Engine.documents.appendingPathComponent("Jeux", isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacy.path), legacy.standardizedFileURL != url.standardizedFileURL else { return }
        let items = (try? fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil)) ?? []
        for item in items where !item.lastPathComponent.hasPrefix(".") {
            var dest = url.appendingPathComponent(item.lastPathComponent)
            if fm.fileExists(atPath: dest.path) {
                dest = url.appendingPathComponent("\(item.deletingPathExtension().lastPathComponent) (2).\(item.pathExtension)")
            }
            try? fm.moveItem(at: item, to: dest)
        }
        try? fm.removeItem(at: legacy)
    }

    func scan() {
        let fm = FileManager.default
        let found = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
        files = found
            .filter { Self.kinds.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
        lastScan = Self.formatter.string(from: Date())
    }

    /// A file in this folder is ours: `startAccessingSecurityScopedResource` is not needed and would
    /// return false.  A plain URL is enough for the chain.
    static func isInGames(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(Engine.gamesRootDir.standardizedFileURL.path + "/")
    }

    /// The Files app opens the folder itself; the path is percent-encoded (spaces, accents).
    func openInFiles() {
        let path = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path
        if let deep = URL(string: "shareddocuments://\(path)"), UIApplication.shared.canOpenURL(deep) {
            UIApplication.shared.open(deep)
        } else if let root = URL(string: "shareddocuments://") {
            UIApplication.shared.open(root)   // Files lands on "On My iPhone"; the folder is one tap away
        }
    }

    /// A 2 s timer while the app is in the foreground.  A `DispatchSource` on the folder's
    /// descriptor would be cheaper, but closing it from a cancel handler while `open` may hand the
    /// same descriptor number back aborts libdispatch (measured twice, `BUG in libdispatch … 0x4`),
    /// and the app is only open for a few minutes at a time: the timer is the honest trade.
    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self else { return }
                if UIApplication.shared.applicationState == .active {
                    self.scan()
                }
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

/// The copies iOS leaves behind: `Documents/Inbox/` (a share that was copied), our own
/// `tmp/import/<UUID>/` (a picker copy while it is being triaged) and the app's own files in tmp/ (`TempSweepLogic`).  Both can hold tens of gigabytes
/// after a crash or a Jetsam kill, so they are emptied at launch, before anything else.
@MainActor
enum TemporaryImportCleanup {
    static var tmpRoot: URL { Engine.documents.appendingPathComponent("tmp/import", isDirectory: true) }

    @discardableResult
    static func purgeStaleImports() -> Int {
        let fm = FileManager.default
        var freed = 0
        if let items = try? fm.contentsOfDirectory(at: tmpRoot, includingPropertiesForKeys: [.fileSizeKey]) {
            for item in items {
                let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                if (try? fm.removeItem(at: item)) != nil { freed += Int(size) }
            }
        }
        // Keep recent Inbox items (< 24h) so a user who tapped "Plus tard" does not lose their dump at next launch.
        let inbox = Engine.documents.appendingPathComponent("Inbox", isDirectory: true)
        let cutoff = Date().addingTimeInterval(-86_400)
        if let items = try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) {
            for item in items {
                let vals = try? item.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                if let modified = vals?.contentModificationDate, modified > cutoff { continue }
                let size = vals?.fileSize.map(Int64.init) ?? 0
                if (try? fm.removeItem(at: item)) != nil { freed += Int(size) }
            }
        }
        // What the app put in tmp/ to share or read back once (TempSweepLogic: shader packs, log zips, packs, NAS downloads...), left there
        // when a share sheet was not finished or the app was killed.
        let tmp = fm.temporaryDirectory
        if let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .contentModificationDateKey]) {
            for item in items {
                let vals = try? item.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .contentModificationDateKey])
                let age = Date().timeIntervalSince(vals?.contentModificationDate ?? .distantPast)
                guard TempSweepLogic.shouldRemove(name: item.lastPathComponent, age: age) else { continue }
                let size = vals?.totalFileAllocatedSize ?? 0
                if (try? fm.removeItem(at: item)) != nil { freed += size }
            }
        }
        if freed > 0 {
            RunJournal.app("nettoyage au lancement : \(ByteCountFormatter.string(fromByteCount: Int64(freed), countStyle: .file)) rendus (tmp/import, Inbox, tmp)")
        }
        return freed
    }

    /// A picker copy lands in a temporary directory: move it (an APFS rename) into a folder we own
    /// before anything else touches it.
    static func adopt(_ url: URL) -> URL? {
        let fm = FileManager.default
        let box = tmpRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: box, withIntermediateDirectories: true)
            let dest = box.appendingPathComponent(url.lastPathComponent)
            try fm.moveItem(at: url, to: dest)
            return dest
        } catch {
            PickerLog.shared.add("adoption impossible : \(error.localizedDescription)")
            return nil
        }
    }

    /// The archive stays (DirectArchive reads the RomFS out of it while the game runs): a rename into
    /// `Documents/Games/`, with a suffix on a name collision.
    static func keepInGames(_ url: URL) -> URL? {
        let fm = FileManager.default
        try? fm.createDirectory(at: Engine.gamesRootDir, withIntermediateDirectories: true)
        var dest = Engine.gamesRootDir.appendingPathComponent(url.lastPathComponent)
        var n = 2
        while fm.fileExists(atPath: dest.path) {
            let base = url.deletingPathExtension().lastPathComponent
            dest = Engine.gamesRootDir.appendingPathComponent("\(base) (\(n)).\(url.pathExtension)")
            n += 1
        }
        do {
            try fm.moveItem(at: url, to: dest)
            return dest
        } catch {
            PickerLog.shared.add("déplacement vers Games impossible : \(error.localizedDescription)")
            return nil
        }
    }
}

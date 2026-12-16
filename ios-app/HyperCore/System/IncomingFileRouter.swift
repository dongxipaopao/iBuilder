import Foundation
import UIKit

/// A game the user opened from the Files app (or shared to iBuilderNX) **in place**: the app keeps a
/// bookmark instead of a copy, so a 30 GB dump costs nothing.
struct ExternalGame: Codable, Identifiable, Hashable {
    var id: String { name + "·" + kind + "·" + String(size) }
    var name: String
    var size: Int64
    var kind: String
    var titleId: String?
    var bookmark: Data
    var added: Date
}

/// Where every incoming file lands: the scene delegate's open-in-place URLs and the picker's.
///
/// Rules, straight from what goes wrong on iOS: a URL that arrived as a copy (or that sits in
/// `Documents/Inbox/`) must never be treated as zero-copy; the security scope is taken for the
/// length of the inspection only; the bookmark is written with `options: []` (`.withSecurityScope`
/// does not exist on iOS).
@MainActor
final class IncomingFileRouter: ObservableObject {
    static let shared = IncomingFileRouter()

    @Published private(set) var pendingInbox: URL?
    @Published private(set) var lastResult: String?

    static let kinds: Set<String> = ["nsp", "xci", "nsz", "xcz", "ibz", "nup"]

    /// The nominal path: registers the file, no copy.
    func handle(url: URL, openInPlace: Bool) {
        if url.lastPathComponent.lowercased().hasSuffix(".shaders.tar") {
            importShaderPack(url: url)
            return
        }
        let ext = url.pathExtension.lowercased()
        guard Self.kinds.contains(ext) else {
            PickerLog.shared.add("ignoré (extension inconnue) : \(url.lastPathComponent)")
            return
        }
        let inInbox = url.standardizedFileURL.path.contains("/Documents/Inbox/")
        PickerLog.shared.add("entrant \(url.lastPathComponent) · openInPlace=\(openInPlace) · inbox=\(inInbox)")

        guard openInPlace && !inInbox else {
            // iOS copied it (or dropped it in Inbox): the app says so and offers the instantaneous
            // APFS move, never a silent duplicate.
            pendingInbox = url
            lastResult = "\(url.lastPathComponent) est arrivé par copie (pas en place)."
            return
        }

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        guard let probe = Self.probe(url) else {
            lastResult = "lecture refusée : \(url.lastPathComponent)"
            PickerLog.shared.add("open() a échoué (errno \(errno)) sur \(url.lastPathComponent)")
            return
        }
        do {
            let bookmark = try url.bookmarkData(options: [],
                                                includingResourceValuesForKeys: [.fileSizeKey, .nameKey],
                                                relativeTo: nil)
            let game = ExternalGame(
                name: url.deletingPathExtension().lastPathComponent,
                size: probe.size,
                kind: ext.uppercased(),
                titleId: probe.titleId ?? FolderScan.titleId(in: url.lastPathComponent),
                bookmark: bookmark,
                added: Date())
            ExternalLibrary.add(game)
            lastResult = "\(game.name) ajouté sans copie (\(ByteCountFormatter.string(fromByteCount: probe.size, countStyle: .file)))"
            PickerLog.shared.add("bookmark enregistré (\(bookmark.count) octets) · \(lastResult ?? "")")
        } catch {
            lastResult = "bookmark impossible : \(error.localizedDescription)"
            PickerLog.shared.add("bookmarkData a échoué : \(error)")
        }
    }

    /// A shader pack from AirDrop or Files: validated by name (`<16 hex digits>.shaders.tar`, so nothing can
    /// land outside Documents or replace another file), copied off the main thread, size-bounded.
    private func importShaderPack(url: URL) {
        let name = url.lastPathComponent
        guard ShaderPackTransfer.isPackFileName(name) else {
            lastResult = String(localized: "Import du pack impossible : le nom doit être « <identifiant du titre>.shaders.tar ».")
            return
        }
        let dest = Engine.documents.appendingPathComponent(String(name.dropLast(".shaders.tar".count)).uppercased() + ".shaders.tar")
        let part = Engine.documents.appendingPathComponent(dest.lastPathComponent + ".part")
        Task.detached(priority: .userInitiated) { [weak self] in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var message: String
            do {
                let fm = FileManager.default
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard values.isRegularFile == true, Int64(values.fileSize ?? 0) <= ShaderPackTransfer.maxPackBytes else {
                    throw ShaderPackTransfer.PackError.failed(String(localized: "fichier trop gros ou illisible"))
                }
                try? fm.removeItem(at: part)
                try fm.copyItem(at: url, to: part)
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: part, to: dest)
                message = String(localized: "Pack de shaders importé : \(dest.lastPathComponent) (installé au prochain build)")
            } catch {
                try? FileManager.default.removeItem(at: part)
                message = String(localized: "Import du pack impossible : \(error.localizedDescription)")
            }
            await MainActor.run {
                self?.lastResult = message
                PickerLog.shared.add("shader pack : \(dest.lastPathComponent)")
            }
        }
    }

    /// A copy that landed in `Documents/Inbox/` (a 30 GB one would also fill the disk): the only two
    /// honest options are an APFS move, which is a rename, and deleting it.
    func moveFromInbox() {
        guard let url = pendingInbox else { return }
        let dest = Engine.importsDir.appendingPathComponent(url.lastPathComponent)
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: url, to: dest)   // rename on the same volume
            lastResult = "déplacé dans imports/ (instantané)"
            PickerLog.shared.add("Inbox -> imports : \(url.lastPathComponent)")
        } catch {
            lastResult = "déplacement impossible : \(error.localizedDescription)"
        }
        pendingInbox = nil
    }

    func discardInbox() {
        guard let url = pendingInbox else { return }
        try? FileManager.default.removeItem(at: url)
        PickerLog.shared.add("Inbox supprimé : \(url.lastPathComponent)")
        pendingInbox = nil
        lastResult = "copie supprimée"
    }

    /// Dismisses the Inbox prompt without deleting the copy (the "Plus tard" button).
    func dismissInbox() {
        pendingInbox = nil
    }

    struct Probe {
        let size: Int64
        let titleId: String?
    }

    /// Reads the size and the first bytes with POSIX calls: no memory, no copy, and it fails loudly
    /// (`EPERM`/`EACCES`) when the sandbox extension did not come with the URL.
    nonisolated static func probe(_ url: URL) -> Probe? {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        var head = [UInt8](repeating: 0, count: 16)
        let n = pread(fd, &head, head.count, 0)
        // Only a sanity peek: a title id is NOT in the first 16 bytes (a .nup carries it in its
        // table of contents).  It stays nil here -- the chain, or the icon reader, is the judge.
        _ = n
        return Probe(size: Int64(st.st_size), titleId: nil)
    }
}

/// The external games, in `Documents/library.json`.  The bookmark is the only handle: it is resolved
/// at use time, and refreshed when iOS says it is stale.
enum ExternalLibrary {
    static var url: URL { Engine.documents.appendingPathComponent("library.json") }

    static func all() -> [ExternalGame] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let iso = JSONDecoder()
        iso.dateDecodingStrategy = .iso8601
        if let list = try? iso.decode([ExternalGame].self, from: data) {
            return list
        }
        // Fallback for any pre-ISO-8601 file written with Foundation's default numeric timestamps.
        return (try? JSONDecoder().decode([ExternalGame].self, from: data)) ?? []
    }

    static func add(_ game: ExternalGame) {
        var list = all().filter { $0.id != game.id }
        list.append(game)
        save(list)
    }

    static func remove(_ game: ExternalGame) {
        save(all().filter { $0.id != game.id })
    }

    static func save(_ list: [ExternalGame]) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(list) { try? data.write(to: url, options: .atomic) }
    }

    /// Removes bookmarks that actually point to files already inside `Documents/` (left by earlier copy-import flows).
    static func pruneDuplicatesInDocuments() {
        let current = all()
        guard !current.isEmpty else { return }
        let docsPrefix = Engine.documents.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let kept = current.filter { game in
            var stale = false
            guard let resolved = try? URL(resolvingBookmarkData: game.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
                return true
            }
            return !resolved.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(docsPrefix)
        }
        if kept.count != current.count {
            save(kept)
        }
    }

    /// Resolves a bookmark and keeps the security scope open for the caller's closure.  `isStale`
    /// rewrites the entry so the URL does not rot.
    static func withURL<T>(_ game: ExternalGame, _ body: (URL) throws -> T) rethrows -> T? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: game.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: [.fileSizeKey, .nameKey], relativeTo: nil) {
            var updated = game
            updated.bookmark = fresh
            add(updated)
        }
        return try body(url)
    }
}

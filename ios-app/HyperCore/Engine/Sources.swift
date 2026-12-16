import Foundation
import UIKit
import Darwin

// MARK: - Model

/// A game file that lives on a source and may not be on this iPhone yet.
struct RemoteFile: Identifiable, Codable, Hashable {
    var id: String { sourceId + "|" + remote }
    var sourceId: String
    /// the name it gets on this iPhone (with its extension)
    var name: String
    var display: String
    var size: Int64
    /// folder source: the path inside the folder; LAN source: the title id
    var remote: String
    var titleId: String?
    /// LAN: the name the server serves it under (the `.part` is named after it)
    var payload: String?
    /// an iCloud placeholder: listed under its real name, not on the device
    var placeholder = false
}

/// Where games can come from, besides the Files app and « Ouvrir avec »:
/// * `folder`: a folder chosen in the Files app: iCloud Drive, Google Drive, OneDrive, Dropbox, and every
///   network share the Files app can connect to (SMB: a NAS, a PC, a Mac; WebDAV through a provider).
///   The app keeps a bookmark, lists the folder (one level down) and copies a game on request.
/// * `lan`: a HyperForge LAN server (`hc-forge-lan`), reached at the one address the user typed.
/// * `sftp`: a NAS over SFTP (`ibuilder-sftp`): one server, its key pinned, the password or key in the Keychain.
/// * `webdav`: a server over WebDAV (a NAS, Nextcloud): one address, the password in the Keychain.
struct GameSource: Identifiable, Codable, Hashable {
    enum Kind: String, Codable { case folder, lan, sftp, webdav }
    var id: String
    var kind: Kind
    var name: String
    /// folder: where it is (« iCloud Drive », « Sur ce iPhone »...); lan: `host:port`
    var location: String
    var bookmark: Data?
    var refreshed: Date?
    var count = 0
    var error: String?
    /// sftp only
    var sftp: SFTPConfig?
    /// webdav only
    var webdav: WebDAVConfig?
}

struct DownloadState: Equatable {
    var done: Int64 = 0
    var total: Int64 = 0
    var rate: Double = 0
    var etaSeconds: Double? = nil
    var phase = String(localized: "Préparation")
    var cancellable = true
    /// what is being transferred, as the player knows it (the game's displayed name): the title of the system's progress (`BackgroundTransfer`)
    var name: String? = nil
    var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
}

final class CancelFlag {
    private let lock = NSLock()
    private var flag = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func set() { lock.lock(); flag = true; lock.unlock() }

    /// Runs a blocking core call that takes an `int *cancel` (SFTP, LAN): a watcher thread copies this flag into the C flag and reports the
    /// growing size of `partPath` twice a second.  The C flag outlives the call (the watcher is joined before it is freed).  One helper for
    /// every such call, so they all cancel and report alike.
    func bridgingToCore(partPath: String?, total: Int64, progress: ((Int64, Int64) -> Void)?,
                        _ body: (UnsafeMutablePointer<Int32>) -> Int32) -> Int32 {
        let stop = CancelFlag()
        let watcherGroup = DispatchGroup()
        let cFlag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        cFlag.initialize(to: 0)
        defer {
            stop.set()
            watcherGroup.wait()
            cFlag.deallocate()
        }
        watcherGroup.enter()
        let watcher = Thread { [self] in
            defer { watcherGroup.leave() }
            while !stop.isSet {
                if self.isSet { cFlag.pointee = 1 }
                if let partPath, let progress { progress(SourceStore.liveFileSize(atPath: partPath), total) }
                for _ in 0..<5 {
                    if stop.isSet { break }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
        }
        watcher.start()
        if isSet { cFlag.pointee = 1 }
        return body(cFlag)
    }
}

struct SourceError: LocalizedError {
    let text: String
    /// The text of a cancelled transfer.  It is a sentinel the code compares (`isCancelled`), so it stays this
    /// literal; `errorDescription` is where it is translated for the screen.
    static let cancelledText = "annulé"
    var isCancelled: Bool { text == Self.cancelledText }
    var errorDescription: String? { isCancelled ? String(localized: "annulé") : text }
}

// MARK: - Placing a file: clone, else copy

/// What the reference app's `GameImport.Place` does: write to `<dest>.part`, then rename; an APFS clone
/// first (milliseconds, no space), else a copy with progress; the old file is untouched until the new
/// one is whole; free space is checked before a copy, never before a clone.
enum GameImport {
    static let margin: Int64 = 256 << 20
    static let kinds: Set<String> = ["nsp", "xci", "nsz", "xcz", "nup"]

    static func isGameFile(_ name: String) -> Bool {
        kinds.contains((name as NSString).pathExtension.lowercased())
    }

    /// What `place` returned, said for the screen (`place` itself keeps its French words: the self-test writes them to its trace).
    static func howText(_ how: String) -> String {
        switch how {
        case "cloné": String(localized: "cloné")
        case "copié": String(localized: "copié")
        case "déjà là": String(localized: "déjà là")
        default: how
        }
    }

    /// Returns "cloné" or "copié".  `src` is readable (security scope held by the caller).
    static func place(src: URL, dest: URL, expected: Int64, cancel: CancelFlag,
                      progress: @escaping (Int64, Int64) -> Void) throws -> String {
        if src.standardizedFileURL.path == dest.standardizedFileURL.path { return "déjà là" }
        let fm = FileManager.default
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let part = dest.appendingPathExtension("part")
        try? fm.removeItem(at: part)

        var how = "cloné"
        if clonefile(src.path, part.path, 0) != 0 {
            how = "copié"
            let size = (try? src.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? expected
            let free = Engine.freeBytes
            if free >= 0, free < size + margin {
                throw SourceError(text: String(localized: "Pas assez de place pour copier \(dest.lastPathComponent) : \(byteText(size)) à copier, \(byteText(free)) libres."))
            }
            try copy(src: src, part: part, size: size, cancel: cancel, progress: progress)
        } else {
            let n = (try? part.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            progress(n, n)
        }
        if cancel.isSet { try? fm.removeItem(at: part); throw SourceError(text: SourceError.cancelledText) }
        // the old file goes only now
        try? fm.removeItem(at: dest)
        do { try fm.moveItem(at: part, to: dest) } catch {
            try? fm.removeItem(at: part)
            throw error
        }
        return how
    }

    private static func copy(src: URL, part: URL, size: Int64, cancel: CancelFlag,
                             progress: @escaping (Int64, Int64) -> Void) throws {
        let rfd = open(src.path, O_RDONLY)
        guard rfd >= 0 else { throw SourceError(text: String(localized: "lecture impossible : \(src.lastPathComponent) (errno \(errno))")) }
        defer { close(rfd) }
        let wfd = open(part.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard wfd >= 0 else { throw SourceError(text: String(localized: "écriture impossible : \(part.lastPathComponent) (errno \(errno))")) }
        var wClosed = false
        defer { if !wClosed { close(wfd) } }
        let cap = 4 << 20
        let buf = UnsafeMutableRawPointer.allocate(byteCount: cap, alignment: 16384)
        defer { buf.deallocate() }
        var done: Int64 = 0
        var last = Date.distantPast
        while true {
            if cancel.isSet { close(wfd); wClosed = true; try? FileManager.default.removeItem(at: part); throw SourceError(text: SourceError.cancelledText) }
            let n = read(rfd, buf, cap)
            if n < 0 { throw SourceError(text: String(localized: "lecture interrompue (errno \(errno))")) }
            if n == 0 { break }
            var off = 0
            while off < n {
                let w = write(wfd, buf + off, n - off)
                if w < 0 { try? FileManager.default.removeItem(at: part); throw SourceError(text: String(localized: "écriture interrompue (errno \(errno)) : disque plein ?")) }
                off += w
            }
            done += Int64(n)
            if Date().timeIntervalSince(last) > 0.3 { last = Date(); progress(done, size) }
        }
        progress(done, size)
        if size > 0, done < size { try? FileManager.default.removeItem(at: part); throw SourceError(text: String(localized: "copie incomplète (\(done) sur \(size) octets)")) }
    }
}

// MARK: - Listing a folder

enum FolderScan {
    static let skipNames: Set<String> = ["@eaDir", "#recycle", "#snapshot", "@Recycle", "@Recently-Snapshot", "@__thumb", ".@__thumb", "Exports", "SaveBackups"]
    static let maxSubfolders = 200

    /// The folder's own game files and those of its direct subfolders (the first 200 by name).  Directory
    /// entries only: no file is opened, no iCloud file is downloaded.  A name is listed once, the top
    /// level first.
    static func scan(_ root: URL, sourceId: String) -> (files: [RemoteFile], note: String?) {
        let fm = FileManager.default
        var out: [RemoteFile] = []
        var seen = Set<String>()
        var skippedDuplicates = 0
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey]

        func entries(_ dir: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [])) ?? []
        }
        func take(_ url: URL, rel: String) {
            var name = url.lastPathComponent
            var placeholder = false
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                name = String(name.dropFirst().dropLast(7))
                placeholder = true
            } else if name.hasPrefix(".") { return }
            guard GameImport.isGameFile(name), !name.hasSuffix(".part") else { return }
            let v = try? url.resourceValues(forKeys: Set(keys))
            if v?.isSymbolicLink == true { return }
            let key = name.lowercased()
            guard seen.insert(key).inserted else { skippedDuplicates += 1; return }
            let size = placeholder ? 0 : Int64(v?.fileSize ?? 0)
            let relName = (rel as NSString).deletingLastPathComponent
            let remote = relName.isEmpty ? name : relName + "/" + name
            out.append(RemoteFile(sourceId: sourceId, name: name, display: (name as NSString).deletingPathExtension,
                                  size: size, remote: remote, titleId: titleId(in: name), placeholder: placeholder))
        }

        var subfolders: [URL] = []
        for url in entries(root).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let v = try? url.resourceValues(forKeys: Set(keys))
            if v?.isDirectory == true {
                let n = url.lastPathComponent
                if v?.isSymbolicLink != true, !n.hasPrefix("."), !skipNames.contains(n) { subfolders.append(url) }
            } else {
                take(url, rel: url.lastPathComponent)
            }
        }
        var note: String?
        if subfolders.count > maxSubfolders {
            note = String(localized: "Seuls les \(maxSubfolders) premiers sous-dossiers (par nom) ont été lus : choisis un dossier plus étroit.")
            subfolders = Array(subfolders.prefix(maxSubfolders))
        }
        for sub in subfolders {
            for url in entries(sub).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let v = try? url.resourceValues(forKeys: [.isDirectoryKey])
                if v?.isDirectory == true { continue }
                take(url, rel: sub.lastPathComponent + "/" + url.lastPathComponent)
            }
        }
        if skippedDuplicates > 0 {
            let extra = skippedDuplicates == 1
                ? String(localized: "1 fichier ignoré : même nom qu'un autre (Documents ne garde qu'un fichier par nom).")
                : String(localized: "\(skippedDuplicates) fichiers ignorés : même nom qu'un autre (Documents ne garde qu'un fichier par nom).")
            note = note.map { $0 + " " + extra } ?? extra
        }
        return (out, note)
    }

    /// `[0100ABCDEF012000]`, `(0100ABCDEF012000)`, or bare `0100...`/`0400...` in a file name.
    static func titleId(in name: String) -> String? {
        GameTitleFormatter.titleId(in: name)
    }

    /// Companion `.update` and `.dlc` files on the same source for a base game.
    static func companionFiles(for base: RemoteFile, in all: [RemoteFile]) -> [RemoteFile] {
        guard let baseTid = (base.titleId ?? titleId(in: base.name))?.uppercased(),
              case .base = ContentKind.of(titleId: baseTid) else { return [] }
        return all.filter { other in
            guard other.sourceId == base.sourceId, other.id != base.id else { return false }
            let otherTid = other.titleId ?? titleId(in: other.name)
            switch ContentKind.of(titleId: otherTid) {
            case .update(let of), .dlc(let of): return of == baseTid
            case .base: return false
            }
        }
    }
}

// MARK: - The store

/// The sources the user added, the cached list of what they hold (shown at once on the next launch, before
/// any listing), and the downloads in progress.  Nothing here contacts anything until the user adds a
/// source or presses a button: a folder source only reads the folder the Files app gave a bookmark for,
/// a LAN source only talks to the address that was typed.
@MainActor
final class SourceStore: ObservableObject {
    static let shared = SourceStore()
    static let landed = Notification.Name("ibuildernx.source.landed")
    /// when each download's progress was last published (not observed: the throttle of the report closure)
    var progressPublishedAt: [String: TimeInterval] = [:]

    struct QueuedCompanion: Identifiable, Equatable {
        let baseId: String
        let file: RemoteFile
        var id: String { file.id }
    }

    /// « Mises à jour et DLC »: the updates / DLCs of a game that the sources hold and that are not on this device (`CompanionChoiceLogic.offerable`).
    struct CompanionChoice: Identifiable, Equatable {
        /// the base game being downloaded with them (« Jeu seul » offered); nil: added to a game already here (« Depuis le NAS »)
        let base: RemoteFile?
        /// the base game's title id
        let titleId: String
        /// the game's name, as the sheet titles it
        let title: String
        let companions: [RemoteFile]
        let entries: [CompanionChoiceLogic.Entry]
        var id: String { base.map { "b:" + $0.id } ?? "t:" + titleId }
    }

    @Published private(set) var sources: [GameSource] = []
    @Published private(set) var files: [RemoteFile] = []
    @Published private(set) var downloads: [String: DownloadState] = [:]
    @Published private(set) var queuedCompanions: [QueuedCompanion] = []
    /// A base game asked for while its source holds updates / DLCs not on this device yet, or « Depuis le NAS » for a game already here:
    /// « Mises à jour et DLC » (`CompanionChoiceSheet`, presented once at the root by `CompanionChoicePresenter`) asks which are downloaded.
    @Published var companionChoice: CompanionChoice?
    /// True while `GameSheet` is presented modally on iPhone, so `CompanionChoicePresenter` waits for `onDismiss` instead of colliding with UIKit's dismissal.
    @Published var deferCompanionChoice = false
    /// The update / DLC whose download failed and the ones chosen with it that were waiting behind it: the failure alert's « Réessayer ».
    @Published private(set) var retryCompanions: [RemoteFile]?
    @Published private(set) var refreshing = false
    @Published var lastNotice: String?
    @Published var lastFailure: String?
    @Published var lastFailedFile: RemoteFile?
    @Published var showFailureAlert = false

    private var cancels: [String: CancelFlag] = [:]
    private var speedTrackers: [String: DownloadSpeedTracker] = [:]
    private var activeBaseIds: [String: String] = [:]
    /// The cancel flag of the listing in flight (`cancelRefresh`).
    private var refreshCancel: CancelFlag?
    private var lanMeter: [String: (Date, Int64)] = [:]

    /// Live byte size of a growing `.part` file via POSIX `stat` (unlike `URL.resourceValues`, never cached across ticks).
    nonisolated static func liveFileSize(atPath path: String) -> Int64 {
        var st = stat()
        return stat(path, &st) == 0 ? Int64(st.st_size) : 0
    }

    /// The background task, the screen kept on and the system progress of the transfers are `BackgroundTransfer`'s, for downloads and uploads alike.
    private func updateDownloadKeepAlive() {
        BackgroundTransfer.shared.sync(downloads: downloads, uploads: UploadStore.shared.jobs)
    }

    /// Cancels every running download and folder import (the system transfer task was stopped).  A download keeps its `.part`.
    func cancelAllTransfers() {
        for flag in cancels.values { flag.set() }
        queuedCompanions.removeAll()
    }

    private static var storeURL: URL {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? Engine.documents
        return dir.appendingPathComponent("ibuildernx.sources.json")
    }

    private struct Persisted: Codable { var sources: [GameSource]; var files: [RemoteFile] }

    init() {
        if let data = try? Data(contentsOf: Self.storeURL), let p = try? JSONDecoder().decode(Persisted.self, from: data) {
            sources = p.sources
            files = p.files
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(Persisted(sources: sources, files: files)) {
            try? data.write(to: Self.storeURL, options: .atomic)
        }
    }

    func source(_ id: String) -> GameSource? { sources.first { $0.id == id } }
    func files(of id: String) -> [RemoteFile] { files.filter { $0.sourceId == id } }

    /// « Se trouve : » for a game row (« Dans iCloud Drive », « Sur le réseau local »).
    func whereText(_ file: RemoteFile) -> String {
        guard let s = source(file.sourceId) else { return String(localized: "dans le cloud") }
        switch s.kind {
        case .lan: return String(localized: "Sur le réseau local")
        case .sftp: return String(localized: "Sur la NAS (SFTP)")
        case .webdav: return String(localized: "Sur le WebDAV")
        case .folder: return s.location
        }
    }

    // MARK: Add / remove

    /// A folder picked in the Files app (security scope held by the picker for this call).
    func addFolder(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
            lastFailedFile = nil
            lastFailure = String(localized: "Dossier refusé : iOS n'a pas donné de signet pour « \(url.lastPathComponent) ».")
            showFailureAlert = true
            return
        }
        if sources.contains(where: { $0.kind == .folder && $0.bookmark == bookmark }) { return }
        let id = "folder" + String(Int(Date().timeIntervalSince1970))
        sources.append(GameSource(id: id, kind: .folder, name: url.lastPathComponent,
                                  location: Self.providerName(of: url), bookmark: bookmark))
        save()
        refresh(id)
    }

    func addLAN(host: String, name: String) {
        let h = host.trimmingCharacters(in: .whitespaces)
        guard h.contains(":"), h.count > 3 else {
            lastFailedFile = nil
            lastFailure = String(localized: "Adresse invalide : écris hôte:port (par exemple 192.168.1.20:55971).")
            showFailureAlert = true
            return
        }
        let id = "lan" + String(Int(Date().timeIntervalSince1970))
        sources.append(GameSource(id: id, kind: .lan, name: name.isEmpty ? h : name, location: h))
        save()
        refresh(id)
    }

    /// A NAS over SFTP.  The secret (password, or private key text) and its passphrase go to the Keychain, never to the sources file.
    @discardableResult
    func addSFTP(_ cfg: SFTPConfig, secret: String, passphrase: String, name: String) -> String {
        let id = "sftp" + String(Int(Date().timeIntervalSince1970))
        let stored = SFTPSecrets.set(secret, source: id, field: "secret")
        SFTPSecrets.set(passphrase, source: id, field: "passphrase")
        if stored != errSecSuccess {
            lastFailedFile = nil
            lastFailure = String(localized: "Le Trousseau a refusé le mot de passe ou la clé (code \(stored)) : il reste en mémoire jusqu'à la fermeture de l'app, et n'est écrit nulle part ; saisis-le à nouveau au prochain lancement.")
            showFailureAlert = true
            RunJournal.app("NAS : Trousseau refusé (code \(stored))")
        }
        sources.append(GameSource(id: id, kind: .sftp, name: name.isEmpty ? cfg.host : name, location: cfg.label, sftp: cfg))
        save()
        refresh(id)
        return id
    }

    /// Edits a NAS: an empty `secret` keeps the one in the Keychain; an empty `name` shows the host, as `addSFTP` does.
    func updateSFTP(_ id: String, _ cfg: SFTPConfig, secret: String, passphrase: String, name: String) {
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        if !secret.isEmpty {
            let stored = SFTPSecrets.set(secret, source: id, field: "secret")
            SFTPSecrets.set(passphrase, source: id, field: "passphrase")
            if stored != errSecSuccess {
                lastFailedFile = nil
                lastFailure = String(localized: "Le Trousseau a refusé le mot de passe ou la clé (code \(stored)) : il reste en mémoire jusqu'à la fermeture de l'app, et n'est écrit nulle part ; saisis-le à nouveau au prochain lancement.")
                showFailureAlert = true
                RunJournal.app("NAS : Trousseau refusé (code \(stored))")
            }
        }
        sources[i].name = name.isEmpty ? cfg.host : name
        sources[i].sftp = cfg
        sources[i].location = cfg.label
        sources[i].error = nil
        save()
        refresh(id)
    }

    /// A server over WebDAV.  The password goes to the Keychain, never to the sources file.
    @discardableResult
    func addWebDAV(_ cfg: WebDAVConfig, password: String, name: String) -> String {
        let id = "webdav" + String(Int(Date().timeIntervalSince1970))
        let stored = WebDAVSecrets.set(password, source: id, field: "password")
        if stored != errSecSuccess {
            lastFailedFile = nil
            lastFailure = String(localized: "Le Trousseau a refusé le mot de passe (code \(stored)) : il reste en mémoire jusqu'à la fermeture de l'app, et n'est écrit nulle part ; saisis-le à nouveau au prochain lancement.")
            showFailureAlert = true
            RunJournal.app("WebDAV : Trousseau refusé (code \(stored))")
        }
        sources.append(GameSource(id: id, kind: .webdav, name: name.isEmpty ? cfg.host : name, location: cfg.label, webdav: cfg))
        save()
        refresh(id)
        return id
    }

    /// Edits a WebDAV server: an empty `password` keeps the one in the Keychain; an empty `name` shows the host, as `addWebDAV` does.
    func updateWebDAV(_ id: String, _ cfg: WebDAVConfig, password: String, name: String) {
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        if !password.isEmpty {
            let stored = WebDAVSecrets.set(password, source: id, field: "password")
            if stored != errSecSuccess {
                lastFailedFile = nil
                lastFailure = String(localized: "Le Trousseau a refusé le mot de passe (code \(stored)) : il reste en mémoire jusqu'à la fermeture de l'app, et n'est écrit nulle part ; saisis-le à nouveau au prochain lancement.")
                showFailureAlert = true
                RunJournal.app("WebDAV : Trousseau refusé (code \(stored))")
            }
        }
        sources[i].name = name.isEmpty ? cfg.host : name
        sources[i].webdav = cfg
        sources[i].location = cfg.label
        sources[i].error = nil
        save()
        refresh(id)
    }

    /// « Oublier la clé du serveur » : the pin goes; nothing is sent to that server until the user trusts a key again.
    func forgetHostKey(_ id: String) {
        guard let i = sources.firstIndex(where: { $0.id == id }), sources[i].sftp != nil else { return }
        sources[i].sftp?.hostKey = ""
        sources[i].sftp?.hostKeyAlgorithm = ""
        sources[i].error = String(localized: "clé du serveur oubliée : vérifie le serveur de nouveau")
        files.removeAll { $0.sourceId == id }
        save()
    }

    func remove(_ id: String) {
        let prefix = id + "|"
        for fileId in downloads.keys where fileId.hasPrefix(prefix) {
            cancels[fileId]?.set()
        }
        RemoteCovers.shared.cancelRunning(sourceId: id)
        let uploadSuffix = "|" + id
        for jobId in UploadStore.shared.jobs.keys where jobId.hasSuffix(uploadSuffix) {
            UploadStore.shared.cancel(jobId: jobId)
        }
        queuedCompanions.removeAll { $0.file.sourceId == id }
        if let c = companionChoice, c.base?.sourceId == id || c.companions.contains(where: { $0.sourceId == id }) { companionChoice = nil }
        retryCompanions?.removeAll { $0.sourceId == id }
        if source(id)?.kind == .sftp { SFTPSecrets.delete(source: id) }
        if source(id)?.kind == .webdav { WebDAVSecrets.delete(source: id) }
        sources.removeAll { $0.id == id }
        files.removeAll { $0.sourceId == id }
        save()
        updateDownloadKeepAlive()
    }

    // MARK: Listing

    /// Stops the listing in flight (a LAN server that accepts but never answers would hold it for a minute) and the covers read after it.
    /// What was listed before stays; the source being listed keeps its previous list and state.
    func cancelRefresh() {
        refreshCancel?.set()
        RemoteCovers.shared.cancelRunning()
    }

    func refreshAll() {
        guard !refreshing else { return }
        let list = sources
        guard !list.isEmpty else { return }
        refreshing = true
        let cancel = CancelFlag()
        refreshCancel = cancel
        Task {
            defer { refreshing = false; if refreshCancel === cancel { refreshCancel = nil } }
            for src in list {
                if cancel.isSet { break }
                let (found, failure, note) = await Task.detached(priority: .utility) {
                    switch src.kind {
                    case .folder: return Self.listFolder(src)
                    case .lan: return Self.listLAN(src, cancel: cancel)
                    case .sftp: return Self.listSFTP(src)
                    case .webdav: return Self.listWebDAV(src)
                    }
                }.value
                if failure == SourceError.cancelledText { break }   // nothing of the cancelled listing is applied
                // a source removed while the loop was listing another one: nothing of it comes back
                guard let i = self.sources.firstIndex(where: { $0.id == src.id }) else { continue }
                if failure == nil {
                    self.files.removeAll { $0.sourceId == src.id }
                    self.files.append(contentsOf: found)
                    self.sources[i].refreshed = Date()
                    self.sources[i].count = found.count
                }
                self.sources[i].error = failure
                if let note { self.lastNotice = note }
                self.save()
                // the covers of the games that are only here, as `refresh(id)` does
                if failure == nil { RemoteCovers.shared.scan(sourceId: src.id) }
            }
        }
    }

    func refresh(_ id: String) {
        guard let src = source(id), !refreshing else { return }
        refreshing = true
        let cancel = CancelFlag()
        refreshCancel = cancel
        Task.detached(priority: .utility) {
            var found: [RemoteFile] = []
            var failure: String?
            var note: String?
            switch src.kind {
            case .folder:
                (found, failure, note) = Self.listFolder(src)
            case .lan:
                (found, failure, note) = Self.listLAN(src, cancel: cancel)
            case .sftp:
                (found, failure, note) = Self.listSFTP(src)
            case .webdav:
                (found, failure, note) = Self.listWebDAV(src)
            }
            let cancelled = failure == SourceError.cancelledText
            await MainActor.run {
                if self.refreshCancel === cancel { self.refreshCancel = nil }
                if cancelled {
                    self.refreshing = false
                    return
                }
                if let i = self.sources.firstIndex(where: { $0.id == id }) {
                    if failure == nil {
                        self.files.removeAll { $0.sourceId == id }
                        self.files.append(contentsOf: found)
                        self.sources[i].refreshed = Date()
                        self.sources[i].count = found.count
                    }
                    self.sources[i].error = failure
                }
                self.lastNotice = note
                self.refreshing = false
                self.save()
                // the covers of the games that are only here, read from the head of their files (never the whole file)
                if failure == nil { RemoteCovers.shared.scan(sourceId: id) }
            }
        }
    }

    nonisolated private static func listFolder(_ src: GameSource) -> ([RemoteFile], String?, String?) {
        guard let bookmark = src.bookmark else { return ([], String(localized: "son signet est perdu : retire ce dossier et ajoute-le à nouveau"), nil) }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return ([], String(localized: "son signet est introuvable : retire ce dossier et ajoute-le à nouveau"), nil)
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            return ([], String(localized: "dossier illisible (le serveur ou le service est-il joignable ?)"), nil)
        }
        let r = FolderScan.scan(url, sourceId: src.id)
        return (r.files, nil, r.note)
    }

    /// `cancel` stops the connect, the HELLO and the listing (`ibuilder_lan_list_cancellable`); a cancelled listing fails with `SourceError.cancelledText`.
    nonisolated private static func listLAN(_ src: GameSource, cancel: CancelFlag) -> ([RemoteFile], String?, String?) {
        var cap = 64 * 1024
        var text = ""
        for _ in 0..<2 {
            var buf = [CChar](repeating: 0, count: cap)
            let n = cancel.bridgingToCore(partPath: nil, total: 0, progress: nil) { flag in
                ibuilder_lan_list_cancellable(src.location, flag, &buf, Int32(cap))
            }
            if n == SFTP.cancelled { return ([], SourceError.cancelledText, nil) }
            if n < 0 { return ([], Engine.lastError(), nil) }
            if Int(n) >= cap { cap = Int(n) + 1; continue }
            text = String(cString: buf)
            break
        }
        var out: [RemoteFile] = []
        var ignored = 0
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 5, let size = Int64(f[4]) else { continue }
            let ext = (f[3] as NSString).pathExtension.lowercased()
            guard GameImport.kinds.contains(ext) else { ignored += 1; continue }
            let safe = f[1].replacingOccurrences(of: "/", with: "-")
            out.append(RemoteFile(sourceId: src.id, name: "\(safe) [\(f[0].uppercased())].\(ext)", display: f[1], size: size,
                                  remote: f[0], titleId: f[0].uppercased(), payload: f[3]))
        }
        let note: String? = ignored == 0 ? nil
            : ignored == 1 ? String(localized: "1 jeu du serveur ignoré : sa charge utile n'est pas un .nsp, .xci, .nsz, .xcz ou .nup.")
            : String(localized: "\(ignored) jeux du serveur ignorés : leur charge utile n'est pas un .nsp, .xci, .nsz, .xcz ou .nup.")
        return (out, nil, note)
    }

    nonisolated private static func listSFTP(_ src: GameSource) -> ([RemoteFile], String?, String?) {
        guard let cfg = src.sftp else { return ([], String(localized: "réglages de la NAS perdus : retire cette source et ajoute-la à nouveau"), nil) }
        guard !cfg.hostKey.isEmpty else { return ([], String(localized: "la clé du serveur n'est pas enregistrée : ouvre la source et vérifie le serveur"), nil) }
        guard let secret = SFTPSecrets.get(source: src.id, field: "secret") else {
            return ([], String(localized: "le mot de passe ou la clé n'est plus dans le Trousseau : ouvre la source et saisis-le à nouveau"), nil)
        }
        switch SFTP.list(cfg, secret: secret, passphrase: SFTPSecrets.get(source: src.id, field: "passphrase")) {
        case .failure(let e): return ([], e.localizedDescription, nil)
        case .success(let l):
            var out: [RemoteFile] = []
            var ignored = 0
            var seen = Set<String>()
            for f in l.files {
                let name = (f.rel as NSString).lastPathComponent
                guard GameImport.isGameFile(name), !name.hasSuffix(".part") else { ignored += 1; continue }
                guard seen.insert(name.lowercased()).inserted else { continue }
                out.append(RemoteFile(sourceId: src.id, name: name, display: (name as NSString).deletingPathExtension, size: f.size,
                                      remote: f.path, titleId: FolderScan.titleId(in: name)))
            }
            return (out, nil, l.note)
        }
    }

    nonisolated private static func listWebDAV(_ src: GameSource) -> ([RemoteFile], String?, String?) {
        guard let cfg = src.webdav else { return ([], String(localized: "réglages du serveur WebDAV perdus : retire cette source et ajoute-la à nouveau"), nil) }
        guard let password = WebDAVSecrets.get(source: src.id, field: "password") else {
            return ([], String(localized: "le mot de passe n'est plus dans le Trousseau : ouvre la source et saisis-le à nouveau"), nil)
        }
        switch WebDAV.list(cfg, password: password) {
        case .failure(let e): return ([], e.localizedDescription, nil)
        case .success(let l):
            var out: [RemoteFile] = []
            var ignored = 0
            var seen = Set<String>()
            for f in l.files {
                let name = (f.rel as NSString).lastPathComponent
                guard GameImport.isGameFile(name), !name.hasSuffix(".part") else { ignored += 1; continue }
                guard seen.insert(name.lowercased()).inserted else { continue }
                out.append(RemoteFile(sourceId: src.id, name: name, display: (name as NSString).deletingPathExtension, size: f.size,
                                      remote: f.path, titleId: FolderScan.titleId(in: name)))
            }
            return (out, nil, l.note)
        }
    }

    nonisolated static func providerName(of url: URL) -> String {
        let p = url.path
        if p.contains("com~apple~CloudDocs") || p.contains("iCloud") { return "iCloud Drive" }
        if p.contains("GoogleDrive") || p.lowercased().contains("google") { return "Google Drive" }
        if p.contains("OneDrive") { return "OneDrive" }
        if p.lowercased().contains("dropbox") { return "Dropbox" }
        if p.contains("File Provider Storage") || p.contains("FileProvider") { return String(localized: "Fichiers") }
        return String(localized: "Sur cet appareil")
    }

    // MARK: Download

    func isDownloading(_ file: RemoteFile) -> Bool { downloads[file.id] != nil }

    func cancel(_ file: RemoteFile) {
        cancels[file.id]?.set()
        let baseId = activeBaseIds[file.id] ?? file.id
        queuedCompanions.removeAll { $0.baseId == baseId || $0.file.id == file.id }
    }

    func cancelQueued(_ comp: QueuedCompanion) {
        queuedCompanions.removeAll { $0.id == comp.id }
        updateDownloadKeepAlive()
    }

    private func remainingBytes(for file: RemoteFile, src: GameSource) -> Int64 {
        if src.kind == .sftp {
            let partPath = Engine.documents.appendingPathComponent("tmp/sftp/\(src.id)/\(file.name).part").path
            let existing = Self.liveFileSize(atPath: partPath)
            return max(0, file.size - existing)
        }
        if src.kind == .webdav {
            let partPath = Engine.documents.appendingPathComponent("tmp/webdav/\(src.id)/\(file.name).part").path
            let existing = Self.liveFileSize(atPath: partPath)
            return max(0, file.size - existing)
        }
        if src.kind == .lan, let payload = file.payload, !payload.isEmpty {
            let partPath = Engine.documents.appendingPathComponent("tmp/lan/\(file.remote)/\(payload).part").path
            let existing = Self.liveFileSize(atPath: partPath)
            return max(0, file.size - existing)
        }
        return file.size
    }

    private func drainNextCompanion() {
        while let idx = queuedCompanions.firstIndex(where: { !activeBaseIds.values.contains($0.baseId) }) {
            let entry = queuedCompanions.remove(at: idx)
            let dest = Engine.gamesDir.appendingPathComponent(entry.file.name)
            if FileManager.default.fileExists(atPath: dest.path) { continue }
            if startDownload(entry.file, companions: nil, parentBaseId: entry.baseId) {
                return
            }
        }
    }

    /// A base game whose source holds updates / DLCs not on this device yet does not start: the player chooses them first in « Mises à jour
    /// et DLC » (`companionChoice`, presented at the root whichever view asked).  Anything else starts at once, as before: a base game with
    /// nothing to choose, an update or a DLC asked for by itself.
    func download(_ file: RemoteFile, includeCompanions: Bool = true) {
        guard includeCompanions else {
            _ = startDownload(file, companions: nil, parentBaseId: nil)
            return
        }
        guard downloads[file.id] == nil, source(file.sourceId) != nil else { return }
        if let choice = pendingChoice(for: file) {
            RunJournal.app("download waits for the choice of updates / DLCs: \(file.name) (\(choice.companions.count) offered)")
            companionChoice = choice
        } else {
            _ = startDownload(file, companions: [], parentBaseId: nil)
        }
    }

    /// The base game and the updates / DLCs the player checked in « Mises à jour et DLC » (« Jeu seul »: none); the others stay on the source,
    /// still offered by « Ajouter mise à jour ou DLC… › Depuis le NAS ».
    func download(_ file: RemoteFile, companions chosen: [RemoteFile]) {
        if companionChoice?.base?.id == file.id { companionChoice = nil }
        let skipped = pendingChoice(for: file)?.companions.filter { c in !chosen.contains(where: { $0.id == c.id }) } ?? []
        RunJournal.app("companions chosen for \(file.name): \(chosen.isEmpty ? "none" : chosen.map(\.name).joined(separator: ", "))"
            + (skipped.isEmpty ? "" : "; left on the source: \(skipped.map(\.name).joined(separator: ", "))"))
        _ = startDownload(file, companions: chosen, parentBaseId: nil)
    }

    /// « Depuis le NAS » (a game already here) and « Réessayer »: the checked updates / DLCs, one after the other, the free space counted for all.
    func downloadCompanions(_ chosen: [RemoteFile], titleId: String) {
        if companionChoice?.base == nil, companionChoice?.titleId == titleId { companionChoice = nil }
        let missing = chosen.filter(stillMissing)
        RunJournal.app("updates / DLCs chosen for \(titleId): \(missing.isEmpty ? "none" : missing.map(\.name).joined(separator: ", "))")
        guard let first = missing.first else { return }
        _ = startDownload(first, companions: Array(missing.dropFirst()), parentBaseId: nil)
    }

    /// « Annuler » in « Mises à jour et DLC »: nothing is downloaded.
    func cancelCompanionChoice() {
        if let c = companionChoice {
            RunJournal.app(c.base.map { "download not started (choice of updates / DLCs cancelled): \($0.name)" }
                ?? "updates / DLCs not added (choice cancelled): \(c.titleId)")
        }
        companionChoice = nil
    }

    /// The failure alert's « Réessayer »: the update / DLC that failed, then the ones that were waiting behind it.
    func retryFailedCompanions() {
        guard let list = retryCompanions, let first = list.first else { return }
        retryCompanions = nil
        showFailureAlert = false
        let tid = (first.titleId ?? FolderScan.titleId(in: first.name)) ?? ""
        let base: String
        switch ContentKind.of(titleId: tid) {
        case .update(let of), .dlc(let of): base = of
        case .base: base = tid
        }
        downloadCompanions(list, titleId: base)
    }

    /// Dismisses the failure banner/alert and drops any pending companion retry queue.
    func clearFailure() {
        lastFailure = nil
        lastFailedFile = nil
        retryCompanions = nil
        showFailureAlert = false
    }

    /// « Mises à jour et DLC » for a game already here (« Depuis le NAS »): what every source holds for `titleId` and this device does not;
    /// nil when there is nothing.  Also the hint of the game sheet.
    func companionChoice(forTitleId titleId: String, title: String) -> CompanionChoice? {
        choice(base: nil, titleId: titleId, title: title, sourceId: nil)
    }

    /// Opens « Mises à jour et DLC » for a game already here; false when no source holds anything for it.
    @discardableResult
    func offerCompanions(forTitleId titleId: String, title: String) -> Bool {
        guard let c = companionChoice(forTitleId: titleId, title: title) else { return false }
        companionChoice = c
        return true
    }

    /// The updates / DLCs of base game `file` on its source that are not in games/, downloading or queued; nil when none (or not a base game).
    private func pendingChoice(for file: RemoteFile) -> CompanionChoice? {
        guard let tid = (file.titleId ?? FolderScan.titleId(in: file.name))?.uppercased(), case .base = ContentKind.of(titleId: tid) else { return nil }
        return choice(base: file, titleId: tid, title: file.display, sourceId: file.sourceId)
    }

    /// Every folder a game file can already be in (the ones the library scans, `ChainRunner`'s list): an update / DLC imported by the picker (imports/) or
    /// through Files (Documents/) used to be offered, and downloaded, again.
    nonisolated static var localFileDirs: [URL] { [Engine.gamesDir, Engine.importsDir, Engine.documents] }

    private func choice(base: RemoteFile?, titleId: String, title: String, sourceId: String?) -> CompanionChoice? {
        let local = Set(Self.localFileDirs.flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? [] })
        let busy = Set(downloads.keys).union(queuedCompanions.map(\.file.id))
        let candidates = files.map { f in
            CompanionChoiceLogic.Candidate(id: f.id, sourceId: f.sourceId, name: f.name, display: f.display, titleId: f.titleId, size: f.size)
        }
        let entries = CompanionChoiceLogic.offerable(baseTitleId: titleId, candidates: candidates, localNames: local, busyIds: busy, sourceId: sourceId)
        let byId = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let companions = entries.compactMap { byId[$0.id] }
        guard !companions.isEmpty else { return nil }
        return CompanionChoice(base: base, titleId: titleId.uppercased(), title: title, companions: companions, entries: entries)
    }

    /// Not in games/, not downloading, not queued: a chosen update / DLC that still has to be fetched (the choice may have waited).
    private func stillMissing(_ f: RemoteFile) -> Bool {
        !Self.localFileDirs.contains(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent(f.name).path) })
            && downloads[f.id] == nil
            && !queuedCompanions.contains(where: { $0.file.id == f.id })
    }

    /// `companions`: nil for a file fetched by itself (a queued companion); otherwise the updates / DLCs chosen with this file, queued after it
    /// (only the ones still missing) and counted, with it, in the free space it needs.  Nothing is queued that the player did not choose.
    @discardableResult
    private func startDownload(_ file: RemoteFile, companions chosen: [RemoteFile]?, parentBaseId: String?) -> Bool {
        guard downloads[file.id] == nil, let src = source(file.sourceId) else { return false }
        let free = Engine.freeBytes
        if let chosen {
            let companions = chosen.filter { $0.id != file.id && stillMissing($0) }
            let totalNeeded = remainingBytes(for: file, src: src)
                + companions.reduce(0) { $0 + remainingBytes(for: $1, src: source($1.sourceId) ?? src) }
            if free >= 0, totalNeeded > 0, src.kind != .folder, free < totalNeeded + (1 << 30) {
                let msg = String(localized: "Pas assez de place : \(byteText(totalNeeded)) à télécharger, \(byteText(free)) libres. Libère de la place d'abord.")
                RunJournal.app("download blocked (low space): \(file.name) need=\(totalNeeded) free=\(free)")
                lastFailedFile = file
                lastFailure = msg
                retryCompanions = nil
                showFailureAlert = true
                return false
            }
            lastFailure = nil
            lastFailedFile = nil
            retryCompanions = nil
            showFailureAlert = false
            if !companions.isEmpty {
                RunJournal.app("queued companions for \(file.name): \(companions.map(\.name).joined(separator: ", "))")
                for comp in companions {
                    queuedCompanions.append(QueuedCompanion(baseId: file.id, file: comp))
                }
            }
        } else {
            let remaining = remainingBytes(for: file, src: src)
            if free >= 0, remaining > 0, src.kind != .folder, free < remaining + (1 << 30) {
                let msg = String(localized: "Pas assez de place : \(byteText(remaining)) à télécharger, \(byteText(free)) libres. Libère de la place d'abord.")
                RunJournal.app("download blocked (low space): \(file.name) need=\(remaining) free=\(free)")
                lastFailedFile = file
                lastFailure = msg
                retryCompanions = nil
                showFailureAlert = true
                return false
            }
        }
        let flag = CancelFlag()
        cancels[file.id] = flag
        activeBaseIds[file.id] = parentBaseId ?? file.id
        speedTrackers[file.id] = DownloadSpeedTracker(windowSeconds: 4.0)
        downloads[file.id] = DownloadState(done: 0, total: file.size, rate: 0, etaSeconds: nil, phase: String(localized: "Connexion…"), cancellable: true, name: file.display)
        updateDownloadKeepAlive()
        RunJournal.app("download start: \(file.name) (\(byteText(file.size))) from \(src.name) [\(src.kind.rawValue)]")
        let id = file.id
        // `.utility`: the transfer (SSH decryption on this thread, writes at full speed) leaves the cores to the interface, which scrolls
        // the Library during a download
        Task.detached(priority: .utility) {
            let report: @Sendable (Int64, Int64) -> Void = { done, total in
                Task { @MainActor in
                    guard var s = SourceStore.shared.downloads[id] else { return }
                    let resolvedTotal = total > 0 ? total : s.total
                    var tracker = SourceStore.shared.speedTrackers[id] ?? DownloadSpeedTracker(windowSeconds: 4.0)
                    let now = Date().timeIntervalSinceReferenceDate
                    let (rate, eta) = tracker.record(bytes: done, total: resolvedTotal, at: now)
                    SourceStore.shared.speedTrackers[id] = tracker
                    // published at most once a second (and always at the start and the end): every change of `downloads` re-renders the
                    // views that observe the store, the Library among them
                    let finished = resolvedTotal > 0 && done >= resolvedTotal
                    if s.done > 0, !finished, now - (SourceStore.shared.progressPublishedAt[id] ?? 0) < 1 { return }
                    SourceStore.shared.progressPublishedAt[id] = now
                    s.done = done
                    s.total = resolvedTotal
                    s.rate = rate
                    s.etaSeconds = eta
                    s.phase = done > 0 ? String(localized: "Téléchargement") : String(localized: "Connexion…")
                    SourceStore.shared.downloads[id] = s
                }
            }
            var failure: String?
            var cancelled = false
            do {
                switch src.kind {
                case .folder: try Self.downloadFromFolder(file, src: src, cancel: flag, progress: report)
                case .lan: try Self.downloadFromLAN(file, src: src, cancel: flag, progress: report)
                case .sftp: try Self.downloadFromSFTP(file, src: src, cancel: flag, progress: report)
                case .webdav: try Self.downloadFromWebDAV(file, src: src, cancel: flag, progress: report)
                }
            } catch {
                failure = error.localizedDescription
                cancelled = (error as? SourceError)?.isCancelled == true
            }
            await MainActor.run {
                BackgroundTransfer.shared.noteOutcome(ok: failure == nil, cancelled: cancelled)
                let baseId = self.activeBaseIds.removeValue(forKey: id) ?? id
                self.downloads[id] = nil
                self.cancels[id] = nil
                self.speedTrackers[id] = nil; self.progressPublishedAt[id] = nil
                if cancelled {
                    RunJournal.app("download cancelled: \(file.name)")
                    self.queuedCompanions.removeAll { $0.baseId == baseId }
                } else if let failure {
                    RunJournal.app("download failed: \(file.name) — \(failure)")
                    self.lastFailedFile = file
                    self.lastFailure = String(localized: "Téléchargement impossible : \(failure)")
                    // an update / DLC that failed, and the ones chosen with it that waited behind it: « Réessayer » in the alert (they also stay
                    // offered by « Ajouter mise à jour ou DLC… › Depuis le NAS »)
                    let waiting = self.queuedCompanions.filter { $0.baseId == baseId }.map(\.file)
                    if case .base = ContentKind.of(titleId: file.titleId ?? FolderScan.titleId(in: file.name)) {
                        self.retryCompanions = nil
                    } else {
                        self.retryCompanions = [file] + waiting
                    }
                    self.showFailureAlert = true
                    self.queuedCompanions.removeAll { $0.baseId == baseId }
                } else {
                    RunJournal.app("download ok: \(file.name)")
                    if let cover = RemoteCovers.shared.icon(for: file) {
                        RemoteCovers.shared.persistCover(cover, forFileName: file.name)
                    }
                    let dest = Engine.gamesDir.appendingPathComponent(file.name)
                    // a DLC fetched from the NAS was chosen by the player (« Mises à jour et DLC », « Depuis le NAS »): attached
                    // to its game, even one taken off by hand before; one with no id in its name is read in the background
                    if Self.arrivedDLCNeedsReading(file) {
                        Task.detached(priority: .utility) {
                            DLCStore.registerArrivedDLC(file: dest, explicitChoice: true)
                            await MainActor.run { NotificationCenter.default.post(name: SourceStore.landed, object: nil) }
                        }
                    } else {
                        Self.registerArrivedDLCIfNamed(file, at: dest)
                    }
                }
                self.drainNextCompanion()
                self.updateDownloadKeepAlive()
                NotificationCenter.default.post(name: Self.landed, object: nil)
            }
        }
        return true
    }

    nonisolated private static func downloadFromFolder(_ file: RemoteFile, src: GameSource, cancel: CancelFlag,
                                                       progress: @escaping (Int64, Int64) -> Void) throws {
        guard let bookmark = src.bookmark else { throw SourceError(text: String(localized: "signet perdu")) }
        var stale = false
        let root = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let from = root.appendingPathComponent(file.remote)
        let dest = Engine.gamesDir.appendingPathComponent(file.name)
        // A coordinated read makes the provider bring an iCloud / network file down before it is read.
        var coordError: NSError?
        var result: Result<String, Error> = .failure(SourceError(text: String(localized: "lecture refusée")))
        NSFileCoordinator().coordinate(readingItemAt: from, options: [], error: &coordError) { readable in
            do {
                result = .success(try GameImport.place(src: readable, dest: dest, expected: file.size, cancel: cancel, progress: progress))
            } catch { result = .failure(error) }
        }
        if let coordError { throw coordError }
        _ = try result.get()
    }

    nonisolated private static func downloadFromLAN(_ file: RemoteFile, src: GameSource, cancel: CancelFlag,
                                                    progress: @escaping (Int64, Int64) -> Void) throws {
        let tmp = Engine.documents.appendingPathComponent("tmp/lan", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let part = tmp.appendingPathComponent(file.remote).appendingPathComponent((file.payload ?? "") + ".part")
        // progress = the size of the .part, read twice a second while the (blocking) call runs
        var out = [CChar](repeating: 0, count: 4096)
        let rc = cancel.bridgingToCore(partPath: part.path, total: file.size, progress: progress) { flag in
            ibuilder_lan_download_cancellable(src.location, file.remote, tmp.path, flag, &out, 4096)
        }
        if rc == SFTP.cancelled { throw SourceError(text: SourceError.cancelledText) }
        if rc != 0 { throw SourceError(text: String(localized: "\(Engine.lastError()) (la reprise est possible : relance le téléchargement)")) }
        let finished = URL(fileURLWithPath: String(cString: out))
        let dest = Engine.gamesDir.appendingPathComponent(file.name)
        try? FileManager.default.createDirectory(at: Engine.gamesDir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: finished, to: dest)
    }

    /// The part lives in `tmp/sftp/<source>/` so a cut connection (or a cancel) is continued by the next download of that file;
    /// progress is the size of the part, read twice a second while the (blocking) call runs.
    nonisolated private static func downloadFromSFTP(_ file: RemoteFile, src: GameSource, cancel: CancelFlag,
                                                     progress: @escaping (Int64, Int64) -> Void) throws {
        guard let cfg = src.sftp, !cfg.hostKey.isEmpty else { throw SourceError(text: String(localized: "la clé du serveur n'est pas enregistrée")) }
        guard let secret = SFTPSecrets.get(source: src.id, field: "secret") else { throw SourceError(text: String(localized: "le mot de passe ou la clé n'est plus dans le Trousseau")) }
        let tmp = Engine.documents.appendingPathComponent("tmp/sftp/\(src.id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let part = tmp.appendingPathComponent(file.name + ".part")
        let rc = cancel.bridgingToCore(partPath: part.path, total: file.size, progress: progress) { flag in
            SFTP.download(cfg, secret: secret, passphrase: SFTPSecrets.get(source: src.id, field: "passphrase"),
                          remote: file.remote, part: part.path, cancel: flag)
        }
        if rc == SFTP.cancelled { throw SourceError(text: SourceError.cancelledText) }
        if rc != 0 { throw SourceError(text: String(localized: "\(Engine.lastError()) (la reprise est possible : relance le téléchargement)")) }
        let dest = Engine.gamesDir.appendingPathComponent(file.name)
        try? FileManager.default.createDirectory(at: Engine.gamesDir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: part, to: dest)
    }

    /// The part lives in `tmp/webdav/<source>/`, as the NAS one does, so a cut connection (or a cancel) is continued by the
    /// next download of that file; progress is the size of the part, read twice a second while the (blocking) call runs.
    nonisolated private static func downloadFromWebDAV(_ file: RemoteFile, src: GameSource, cancel: CancelFlag,
                                                       progress: @escaping (Int64, Int64) -> Void) throws {
        guard let cfg = src.webdav else { throw SourceError(text: String(localized: "réglages du serveur WebDAV perdus : retire cette source et ajoute-la à nouveau")) }
        guard let password = WebDAVSecrets.get(source: src.id, field: "password") else { throw SourceError(text: String(localized: "le mot de passe n'est plus dans le Trousseau")) }
        let tmp = Engine.documents.appendingPathComponent("tmp/webdav/\(src.id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let part = tmp.appendingPathComponent(file.name + ".part")
        let rc = cancel.bridgingToCore(partPath: part.path, total: file.size, progress: progress) { flag in
            WebDAV.download(cfg, password: password, remote: file.remote, part: part.path, cancel: flag)
        }
        if rc == SFTP.cancelled { throw SourceError(text: SourceError.cancelledText) }
        if rc != 0 {
            let detail = WebDAV.takeDownloadError(forPart: part.path) ?? String(localized: "réponse illisible du serveur")
            throw SourceError(text: String(localized: "\(detail) (la reprise est possible : relance le téléchargement)"))
        }
        let dest = Engine.gamesDir.appendingPathComponent(file.name)
        try? FileManager.default.createDirectory(at: Engine.gamesDir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: part, to: dest)
    }

    /// A file that landed in games/ with no title id in its name nor from its source: only its content metas can say
    /// whether it is a DLC (`DLCStore.registerArrivedDLC` reads them, off the main thread; needs `prod.keys`).
    nonisolated static func arrivedDLCNeedsReading(_ file: RemoteFile) -> Bool {
        !file.name.contains("|") && (file.titleId ?? FolderScan.titleId(in: file.name)) == nil && Engine.keysPresent
            && ["nsp", "nsz", "xci", "xcz"].contains((file.name as NSString).pathExtension.lowercased())
    }

    /// A landed file whose id says DLC: attached to its game's `dlc.list` as the player's own choice (a base game or an update is left alone).
    nonisolated static func registerArrivedDLCIfNamed(_ file: RemoteFile, at dest: URL) {
        guard !file.name.contains("|"), let tid = file.titleId ?? FolderScan.titleId(in: file.name),
              case .dlc = ContentKind.of(titleId: tid) else { return }
        DLCStore.registerArrivedDLC(file: dest, hintTitleId: tid, explicitChoice: true)
    }

    // MARK: Folder import (« Ajouter depuis un dossier sans copier »)

    /// Copies the chosen files of a folder picked once (not kept as a source).  The caller's scope is held
    /// for the duration.
    func importFiles(_ chosen: [RemoteFile], from folder: URL, onDone: @escaping (String) -> Void) {
        let total = chosen.reduce(Int64(0)) { $0 + $1.size }
        let key = "import|folder"
        guard downloads[key] == nil else { return }
        let flag = CancelFlag()
        cancels[key] = flag
        downloads[key] = DownloadState(done: 0, total: total, rate: 0, phase: String(localized: "Lecture du dossier"), cancellable: true)
        updateDownloadKeepAlive()
        let scoped = folder.startAccessingSecurityScopedResource()
        Task.detached(priority: .userInitiated) {
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            var landed: [String] = []
            var failed: [String] = []
            var base: Int64 = 0
            let started = Date()
            for (i, f) in chosen.enumerated() {
                if flag.isSet { break }
                let from = folder.appendingPathComponent(f.remote)
                let dest = Engine.gamesDir.appendingPathComponent(f.name)
                var coordError: NSError?
                NSFileCoordinator().coordinate(readingItemAt: from, options: [], error: &coordError) { readable in
                    do {
                        let how = try GameImport.place(src: readable, dest: dest, expected: f.size, cancel: flag) { done, _ in
                            let sofar = base + done
                            Task { @MainActor in
                                guard var s = SourceStore.shared.downloads[key] else { return }
                                s.done = sofar; s.total = max(total, sofar)
                                s.rate = Double(sofar) / max(0.001, Date().timeIntervalSince(started))
                                s.phase = String(localized: "\(i + 1) sur \(chosen.count) · \(f.display)")
                                SourceStore.shared.downloads[key] = s
                            }
                        }
                        // the files of this import were ticked by the player: a DLC among them is attached to its game
                        if SourceStore.arrivedDLCNeedsReading(f) {
                            DLCStore.registerArrivedDLC(file: dest, explicitChoice: true)
                        } else {
                            SourceStore.registerArrivedDLCIfNamed(f, at: dest)
                        }
                        landed.append("\(f.name) (\(GameImport.howText(how)))")
                    } catch { failed.append("\(f.name) : \(error.localizedDescription)") }
                }
                if let coordError { failed.append("\(f.name) : \(coordError.localizedDescription)") }
                base += f.size
            }
            let added = landed.isEmpty ? "" : String(localized: "Ajouté : \(landed.joined(separator: ", ")).")
            let notAdded = failed.isEmpty ? "" : String(localized: "Pas ajouté : \(failed.joined(separator: " ; "))")
            let text = [added, notAdded].filter { !$0.isEmpty }.joined(separator: " ")
            let message = text.isEmpty ? String(localized: "Rien n'a été ajouté.") : text
            let importFailed = !failed.isEmpty
            await MainActor.run {
                BackgroundTransfer.shared.noteOutcome(ok: !importFailed)
                self.downloads[key] = nil
                self.cancels[key] = nil
                self.updateDownloadKeepAlive()
                NotificationCenter.default.post(name: Self.landed, object: nil)
                onDone(message)
            }
        }
    }

    func cancelImport() { cancels["import|folder"]?.set() }
    var importState: DownloadState? { downloads["import|folder"] }
}

// MARK: - Self test (`-sourcesSelftest <folder>`)

extension SourceStore {
    /// Lists `folder` the way a folder source does, places every file into `Documents/games/` (clone, else copy)
    /// and writes the trace to `Documents/.diag/selftest.txt`.  No picker, no bookmark: the simulator checks use
    /// it to exercise the scan and the placement without driving the Files app.
    nonisolated static func selftest(folder: String) {
        let root = URL(fileURLWithPath: folder, relativeTo: Engine.documents)
        var out = "sources selftest: \(root.path)\n"
        let scan = FolderScan.scan(root, sourceId: "selftest")
        out += "scan: \(scan.files.count) fichier(s)" + (scan.note.map { " · \($0)" } ?? "") + "\n"
        for f in scan.files {
            out += "  \(f.remote)  \(f.size) B  titleId=\(f.titleId ?? "-")\n"
            let dest = Engine.gamesDir.appendingPathComponent(f.name)
            do {
                let how = try GameImport.place(src: root.appendingPathComponent(f.remote), dest: dest, expected: f.size, cancel: CancelFlag()) { _, _ in }
                let n = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
                out += "    -> \(how), \(n) B in games/\n"
            } catch { out += "    -> ERREUR \(error.localizedDescription)\n" }
        }
        let diag = Engine.documents.appendingPathComponent(".diag", isDirectory: true)
        try? FileManager.default.createDirectory(at: diag, withIntermediateDirectories: true)
        try? out.write(to: diag.appendingPathComponent("selftest.txt"), atomically: true, encoding: .utf8)
    }
}

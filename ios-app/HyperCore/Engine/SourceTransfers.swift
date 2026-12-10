import Foundation
import SwiftUI
import Darwin

// MARK: - Sending a file to a source (NAS over SFTP, or a Files folder)

/// What the reference app's `Nas.Upload` does, for the sources that can be written to:
///
/// * a NAS over SFTP: the bytes go to `<name>.part` on the server, renamed once they are all there (the old file stays until then); a part left by a cut
///   connection is continued; a read-only folder, a full disk and a cancel each have their own words (`ibuilder_sftp_upload`, crates/ibuilder-sftp);
/// * a folder chosen in the Files app (iCloud Drive, a mounted share...): a copy with progress through its security-scoped bookmark, written to `<name>.part`
///   then renamed, with the permission and the space errors named;
/// * a WebDAV server: one PUT streamed from the file, its folders made first (`WebDAV.upload`).  Sent from the interface, the destination
///   folder is chosen on the server at send time (`WebDAVFolderPicker`) and the file lands there under its own name; sent from code
///   without a folder, it follows the same paths as the other sources, under the source's folder.
///
/// What goes where, under the source's folder: an exported app → `Exports/<name>`; a game file → `<name>` (it is then listed as a game of that source, so another
/// iPhone can download it); a save backup → `SaveBackups/<Game> [<title id>]/<date> <origin>.zip`.  `Exports` and `SaveBackups` are the folders the listing
/// already leaves out.  A LAN (HyperForge) server only serves: it is never offered.
///
/// **Never sent**: `prod.keys`, `title.keys`, a `.p12` / `.pfx` / `.pem` / `.key` certificate, a `.mobileprovision` (refused by name here and again in the Rust core).
///
/// # The API for a list of exported apps (or any other place)
///
///     SendToSourceMenu(file: ipaURL, kind: .export)                      // a menu of the sources; progress and « Annuler » replace it while it runs
///     SendToSourceMenu(file: url, kind: .game) { Label("Envoyer", systemImage: "icloud.and.arrow.up") }     // your own label
///     UploadStore.shared.upload(file: url, kind: .export, to: sourceId)  // from code
///     UploadStore.shared.targets                                         // the sources that can receive a file
///     UploadStore.shared.isRunning(file: url, kind: .export)            // for your own row
enum UploadKind: String {
    /// `shaders`: a shader pack and its sidecar, sent by the NAS sync (`ShaderPackSync`) under `ShaderPacks/…`
    case export, game, save, shaders

    var word: String {
        switch self {
        case .export: String(localized: "l'export")
        case .game: String(localized: "le jeu")
        case .save: String(localized: "la sauvegarde")
        case .shaders: String(localized: "le pack de shaders")
        }
    }
}

enum UploadGuard {
    /// The name of a file that holds a secret of the user and is never sent, else nil.
    static func refusal(for url: URL) -> String? {
        let n = url.lastPathComponent.lowercased()
        if ["prod.keys", "title.keys", "dev.keys"].contains(n) { return n }
        for e in [".p12", ".pfx", ".pem", ".key", ".mobileprovision"] where n.hasSuffix(e) { return n }
        return nil
    }
}

struct UploadJob: Identifiable, Equatable {
    var id: String
    var key: String
    var title: String
    var sourceName: String
    var state: DownloadState
}

struct UploadResult: Identifiable, Equatable {
    var id: String { key + "|" + text }
    var key: String
    var ok: Bool
    var text: String
    var date: Date = Date()
}

@MainActor
final class UploadStore: ObservableObject {
    static let shared = UploadStore()

    @Published private(set) var jobs: [String: UploadJob] = [:]
    @Published var last: UploadResult?
    private var cancels: [String: CancelFlag] = [:]

    /// The sources a file can be sent to: a NAS whose key is pinned and whose secret is stored, a Files folder with its
    /// bookmark, and a WebDAV server whose password is stored.
    var targets: [GameSource] {
        SourceStore.shared.sources.filter { s in
            switch s.kind {
            case .sftp: return s.sftp?.isComplete == true && s.sftp?.hostKey.isEmpty == false && SFTPSecrets.hasSecret(source: s.id)
            case .folder: return s.bookmark != nil
            case .lan: return false
            case .webdav: return s.webdav?.isComplete == true && WebDAVSecrets.hasSecret(source: s.id)
            }
        }
    }

    static func key(file: URL, kind: UploadKind) -> String { kind.rawValue + "|" + file.path }

    func isRunning(file: URL, kind: UploadKind) -> Bool { !running(Self.key(file: file, kind: kind)).isEmpty }
    func running(_ key: String) -> [UploadJob] { jobs.values.filter { $0.key == key } }
    func cancel(jobId: String) { cancels[jobId]?.set() }
    func cancelAll() { for flag in cancels.values { flag.set() } }

    /// The path of a save backup under a source: `SaveBackups/<Game> [<title id>]/<date> <origin> (<device>).zip`.  The device is in the
    /// file name (the NAS listing reads one level of subfolders), so two devices never overwrite each other (`SaveSyncLogic`).
    static func components(for snap: Saves.Snapshot) -> [String] {
        let name = (try? String(contentsOf: Engine.gameDir(snap.titleID).appendingPathComponent("name.txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let game = name.isEmpty ? snap.titleID : name
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return ["SaveBackups", "\(game) [\(snap.titleID)]",
                SaveSyncLogic.backupFileName(stamp: f.string(from: snap.date), origin: snap.origin.label, device: UIDevice.current.name)]
    }

    private static func defaultComponents(file: URL, kind: UploadKind) -> [String] {
        kind == .export ? ["Exports", file.lastPathComponent] : [file.lastPathComponent]
    }

    private static func clean(_ part: String) -> String {
        var t = part.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").trimmingCharacters(in: .whitespaces)
        while t.hasPrefix(".") { t.removeFirst() }
        t = t.trimmingCharacters(in: .whitespaces)
        return t.isEmpty || t == "." || t == ".." ? "_" : t
    }

    /// Sends `file` (a file, or for a save a folder that is zipped first) to the source.  `components` is where it goes under the source's folder (default: by kind, under
    /// its own name).  `scoped`: `file` came from a picker, whose security scope is held for the transfer.  `webdavFolder`: a WebDAV send
    /// goes to this folder of the server (chosen in `WebDAVFolderPicker`) under the file's own name, instead of the path above.
    func upload(file: URL, kind: UploadKind, title: String? = nil, components: [String]? = nil, to sourceId: String, scoped: Bool = false, webdavFolder: String? = nil, onComplete: (@MainActor (Bool) -> Void)? = nil) {
        let key = Self.key(file: file, kind: kind)
        let jobId = key + "|" + sourceId
        guard jobs[jobId] == nil, let src = SourceStore.shared.source(sourceId) else { return }
        if let secret = UploadGuard.refusal(for: file) {
            last = UploadResult(key: key, ok: false, text: String(localized: "\(secret) ne part jamais de l'\(DeviceCompat.deviceWord) : envoi refusé."))
            return
        }
        let name = title ?? file.lastPathComponent
        var parts = (components ?? Self.defaultComponents(file: file, kind: kind)).map(Self.clean)
        if parts.isEmpty { parts = [Self.clean(file.lastPathComponent)] }
        // a save backup sent to a NAS is followed by a sidecar (the title, the device, the hash of every file): another device reads it to know
        // whether this save is newer than its own (`SaveSyncLogic`, `SaveSyncCheck`)
        let sidecar = (kind == .save && src.kind == .sftp) ? SaveSidecar.plan(file: file, parts: parts) : nil
        let flag = CancelFlag()
        cancels[jobId] = flag
        jobs[jobId] = UploadJob(id: jobId, key: key, title: name, sourceName: src.name,
                                state: DownloadState(done: 0, total: 0, rate: 0, phase: String(localized: "Préparation"), cancellable: true))
        BackgroundTransfer.shared.sync(downloads: SourceStore.shared.downloads, uploads: jobs)
        RunJournal.app("envoi : \(kind.rawValue) \(name) → \(src.name)")
        let started = Date()
        Task.detached(priority: .utility) {   // the transfer leaves the cores to the interface (as the downloads)
            let report: @Sendable (Int64, Int64) -> Void = { done, total in
                Task { @MainActor in
                    guard var j = UploadStore.shared.jobs[jobId] else { return }
                    j.state.done = done
                    j.state.total = max(total, j.state.total)
                    j.state.rate = Double(done) / max(0.001, Date().timeIntervalSince(started))
                    j.state.phase = String(localized: "Envoi")
                    UploadStore.shared.jobs[jobId] = j
                }
            }
            let scope = scoped && file.startAccessingSecurityScopedResource()
            var temp: URL?
            var outcome: UploadResult
            var wasCancelled = false
            do {
                defer {
                    if scope { file.stopAccessingSecurityScopedResource() }
                    if let temp { try? FileManager.default.removeItem(at: temp) }
                }
                var local = file
                // a deduplicated snapshot has no `save` folder: its files are materialized for the zip, then removed
                var materialized: URL?
                defer { if let materialized { try? FileManager.default.removeItem(at: materialized) } }
                var tree = file
                if kind == .save, let m = SaveVault.materializedPayload(file, scratchParent: FileManager.default.temporaryDirectory) {
                    tree = m.folder
                    materialized = m.temporary
                }
                if (try? tree.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    local = kind == .save ? try Self.zippedSave(tree) : try Self.zipped(tree)
                    temp = local
                }
                let where_: String
                switch src.kind {
                case .sftp: where_ = try Self.sendSFTP(local, src: src, parts: parts, cancel: flag, progress: report)
                case .folder: where_ = try Self.sendFolder(local, src: src, parts: parts, cancel: flag, progress: report)
                case .lan: throw SourceError(text: String(localized: "un serveur du réseau local ne reçoit rien"))
                case .webdav: where_ = try Self.sendWebDAV(local, src: src, parts: parts, folder: webdavFolder, cancel: flag, progress: report)
                }
                if let sidecar { SaveSidecar.send(sidecar, tree: tree, src: src, cancel: flag) }
                outcome = UploadResult(key: key, ok: true, text: String(localized: "Envoyé : \(name) → \(src.name) (\(where_))."))
            } catch {
                let text = error.localizedDescription
                wasCancelled = (error as? SourceError)?.isCancelled == true
                outcome = UploadResult(key: key, ok: false, text: wasCancelled ? String(localized: "Envoi annulé : \(name).") : String(localized: "Envoi impossible : \(text)"))
            }
            let endedCancelled = wasCancelled
            await MainActor.run {
                BackgroundTransfer.shared.noteOutcome(ok: outcome.ok, cancelled: endedCancelled)
                UploadStore.shared.jobs[jobId] = nil
                UploadStore.shared.cancels[jobId] = nil
                UploadStore.shared.last = outcome
                BackgroundTransfer.shared.sync(downloads: SourceStore.shared.downloads, uploads: UploadStore.shared.jobs)
                RunJournal.app("envoi : " + outcome.text)
                NotificationCenter.default.post(name: SourceStore.landed, object: nil)
                onComplete?(outcome.ok)
            }
        }
    }

    // MARK: A folder, zipped for the upload (a save backup is a folder)

    nonisolated static func zipped(_ dir: URL) throws -> URL {
        var coordError: NSError?
        var result: Result<URL, Error> = .failure(SourceError(text: String(localized: "archive impossible")))
        NSFileCoordinator().coordinate(readingItemAt: dir, options: .forUploading, error: &coordError) { archive in
            do {
                let dest = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(UUID().uuidString).zip")
                try FileManager.default.copyItem(at: archive, to: dest)
                result = .success(dest)
            } catch { result = .failure(error) }
        }
        if let coordError { throw coordError }
        return try result.get()
    }

    /// Zips a save folder with entries at the archive root (compatible with `ibuilder_jksv_import`).
    nonisolated static func zippedSave(_ dir: URL) throws -> URL {
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("upload-save-\(UUID().uuidString).zip")
        var buf = [CChar](repeating: 0, count: 512)
        let rc = ibuilder_jksv_export(dir.path, dest.path, &buf, Int32(buf.count))
        guard rc == 0 else {
            let msg = String(cString: buf)
            throw SourceError(text: msg.isEmpty ? String(localized: "archive impossible") : msg)
        }
        return dest
    }

    // MARK: NAS over SFTP

    /// Returns where it went, for the message.
    nonisolated static func sendSFTP(_ local: URL, src: GameSource, parts: [String], cancel: CancelFlag,
                                             progress: @escaping @Sendable (Int64, Int64) -> Void) throws -> String {
        guard let cfg = src.sftp, !cfg.hostKey.isEmpty else { throw SourceError(text: String(localized: "la clé du serveur n'est pas enregistrée : ouvre la source et vérifie le serveur")) }
        guard let secret = SFTPSecrets.get(source: src.id, field: "secret") else { throw SourceError(text: String(localized: "le mot de passe ou la clé n'est plus dans le Trousseau : ouvre la source et saisis-le à nouveau")) }
        let base = cfg.folder.trimmingCharacters(in: .whitespaces)
        var remote = (base.count > 1 && base.hasSuffix("/")) ? String(base.dropLast()) : base
        for p in parts {
            if remote.isEmpty { remote = p }
            else if remote == "/" { remote = "/\(p)" }
            else { remote = "\(remote)/\(p)" }
        }
        let stop = CancelFlag()
        let watcherGroup = DispatchGroup()
        let flag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        flag.initialize(to: 0)
        let prog = UnsafeMutablePointer<Int64>.allocate(capacity: 2)
        prog.initialize(repeating: 0, count: 2)
        defer {
            stop.set()
            watcherGroup.wait()
            flag.deallocate()
            prog.deallocate()
        }
        watcherGroup.enter()
        let watcher = Thread {
            defer { watcherGroup.leave() }
            while !stop.isSet {
                if cancel.isSet { flag.pointee = 1 }
                progress(prog[0], prog[1])
                for _ in 0..<5 {
                    if stop.isSet { break }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
        }
        watcher.start()
        let rc = SFTPUpload.send(cfg, secret: secret, passphrase: SFTPSecrets.get(source: src.id, field: "passphrase"),
                                 local: local.path, remote: remote, cancel: flag, progress: prog)
        stop.set()
        watcherGroup.wait()
        progress(prog[0], prog[1])
        if rc == SFTP.cancelled { throw SourceError(text: SourceError.cancelledText) }
        if rc != 0 {
            let core = Engine.lastError()
            throw SourceError(text: rc == SFTPUpload.noSpace || rc == SFTPUpload.permission ? core : String(localized: "\(core) (la reprise est possible : relance l'envoi)"))
        }
        return remote
    }

    // MARK: A WebDAV server

    /// Returns where it went, for the message.  With a `folder` (the one the user picked on the server), the file lands
    /// directly in it under its own name; without one, `parts` go under the source's folder, as on the NAS.
    nonisolated private static func sendWebDAV(_ local: URL, src: GameSource, parts: [String], folder: String?, cancel: CancelFlag,
                                       progress: @escaping @Sendable (Int64, Int64) -> Void) throws -> String {
        guard let cfg = src.webdav else { throw SourceError(text: String(localized: "réglages du serveur WebDAV perdus : retire cette source et ajoute-la à nouveau")) }
        guard let password = WebDAVSecrets.get(source: src.id, field: "password") else { throw SourceError(text: String(localized: "le mot de passe n'est plus dans le Trousseau")) }
        let remote: String
        if let folder {
            let base = WebDAV.normalizedPath(folder)
            let name = parts.last ?? local.lastPathComponent
            remote = base == "/" ? "/\(name)" : "\(base)/\(name)"
        } else {
            var path = WebDAV.rootPath(cfg)
            for p in parts { path = path == "/" ? "/\(p)" : "\(path)/\(p)" }
            remote = path
        }
        let stop = CancelFlag()
        let watcherGroup = DispatchGroup()
        let flag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        flag.initialize(to: 0)
        let prog = UnsafeMutablePointer<Int64>.allocate(capacity: 2)
        prog.initialize(repeating: 0, count: 2)
        defer {
            stop.set()
            watcherGroup.wait()
            flag.deallocate()
            prog.deallocate()
        }
        watcherGroup.enter()
        let watcher = Thread {
            defer { watcherGroup.leave() }
            while !stop.isSet {
                if cancel.isSet { flag.pointee = 1 }
                progress(prog[0], prog[1])
                for _ in 0..<5 {
                    if stop.isSet { break }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
        }
        watcher.start()
        let rc = WebDAV.upload(cfg, password: password, local: local.path, remote: remote, cancel: flag, progress: prog)
        stop.set()
        watcherGroup.wait()
        progress(prog[0], prog[1])
        if rc == SFTP.cancelled { throw SourceError(text: SourceError.cancelledText) }
        if rc != 0 {
            let detail = WebDAV.takeUploadError(forLocal: local.path) ?? String(localized: "réponse illisible du serveur")
            throw SourceError(text: detail)
        }
        return remote
    }

    // MARK: A Files folder

    nonisolated private static func sendFolder(_ local: URL, src: GameSource, parts: [String], cancel: CancelFlag,
                                               progress: @escaping @Sendable (Int64, Int64) -> Void) throws -> String {
        guard let bookmark = src.bookmark else { throw SourceError(text: String(localized: "signet perdu : retire ce dossier et ajoute-le à nouveau")) }
        var stale = false
        guard let root = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            throw SourceError(text: String(localized: "signet introuvable : retire ce dossier et ajoute-le à nouveau"))
        }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        guard FileManager.default.isReadableFile(atPath: root.path) else { throw SourceError(text: String(localized: "dossier illisible (le serveur ou le service est-il joignable ?)")) }
        var dest = root
        for p in parts { dest.appendPathComponent(p) }
        let size = (try? local.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        // room, when the volume says: an unknown answer is not a refusal
        if !DeviceCompat.isTV, let free = (try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage, free > 0, size > free {
            throw SourceError(text: String(localized: "pas assez de place dans ce dossier : il faut \(byteText(size)), \(byteText(free)) libres"))
        }
        try copyOut(local, to: dest, size: size, cancel: cancel, progress: progress)
        return parts.joined(separator: "/")
    }

    /// `<dest>.part`, then renamed; the old file stays until the new one is whole.  The errors of a read-only folder and of a full volume are named.
    nonisolated static func copyOut(_ src: URL, to dest: URL, size: Int64, cancel: CancelFlag, progress: @Sendable (Int64, Int64) -> Void) throws {
        let fm = FileManager.default
        func named(_ e: Int32, _ what: String) -> SourceError {
            switch e {
            case EACCES, EPERM, EROFS: return SourceError(text: String(localized: "écriture refusée dans ce dossier (\(what)) : il est en lecture seule, ou tu n'as pas le droit d'y écrire"))
            case ENOSPC, EDQUOT: return SourceError(text: String(localized: "plus de place dans ce dossier (\(what)) : libère de l'espace, ou choisis une autre source"))
            default: return SourceError(text: String(localized: "\(what) : erreur \(e) (\(String(cString: strerror(e))))"))
            }
        }
        do { try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true) } catch {
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteNoPermissionError || ns.code == NSFileWriteVolumeReadOnlyError {
                throw named(EACCES, dest.deletingLastPathComponent().lastPathComponent)
            }
            if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError { throw named(ENOSPC, dest.deletingLastPathComponent().lastPathComponent) }
            throw error
        }
        let part = dest.appendingPathExtension("part")
        try? fm.removeItem(at: part)
        let rfd = open(src.path, O_RDONLY)
        guard rfd >= 0 else { throw SourceError(text: String(localized: "lecture impossible : \(src.lastPathComponent) (errno \(errno))")) }
        defer { close(rfd) }
        let wfd = open(part.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard wfd >= 0 else { throw named(errno, part.lastPathComponent) }
        var wClosed = false
        defer { if !wClosed { close(wfd) } }
        func fail(_ error: Error) -> Error {
            if !wClosed { close(wfd); wClosed = true }
            try? fm.removeItem(at: part)
            return error
        }
        let cap = 4 << 20
        let buf = UnsafeMutableRawPointer.allocate(byteCount: cap, alignment: 16384)
        defer { buf.deallocate() }
        var done: Int64 = 0
        var last = Date.distantPast
        progress(0, size)
        while true {
            if cancel.isSet { throw fail(SourceError(text: SourceError.cancelledText)) }
            let n = read(rfd, buf, cap)
            if n < 0 { throw fail(SourceError(text: String(localized: "lecture interrompue (errno \(errno))"))) }
            if n == 0 { break }
            var off = 0
            while off < n {
                let w = write(wfd, buf + off, n - off)
                if w < 0 { throw fail(named(errno, part.lastPathComponent)) }
                off += w
            }
            done += Int64(n)
            if Date().timeIntervalSince(last) > 0.3 { last = Date(); progress(done, size) }
        }
        progress(done, size)
        if size > 0, done < size { throw fail(SourceError(text: String(localized: "copie incomplète (\(done) sur \(size) octets)"))) }
        if fsync(wfd) != 0 { throw fail(named(errno, part.lastPathComponent)) }
        close(wfd); wClosed = true
        // the old file goes only now
        if fm.fileExists(atPath: dest.path) {
            do { _ = try fm.replaceItemAt(dest, withItemAt: part) } catch { throw fail(error) }
        } else {
            do { try fm.moveItem(at: part, to: dest) } catch { throw fail(error) }
        }
    }
}

// MARK: - The C door

enum SFTPUpload {
    static let permission: Int32 = -8
    static let noSpace: Int32 = -9

    /// `ibuilder_sftp_upload`: returns the core's code (0, `SFTP.cancelled`, `permission`, `noSpace`, or an error: `Engine.lastError()` has the words).
    static func send(_ cfg: SFTPConfig, secret: String, passphrase: String?, local: String, remote: String,
                     cancel: UnsafeMutablePointer<Int32>, progress: UnsafeMutablePointer<Int64>) -> Int32 {
        SFTPArgs.with(cfg, secret: secret, passphrase: passphrase) { h, u, k, s, pass, pin in
            local.withCString { l in remote.withCString { r in
                ibuilder_sftp_upload(h, Int32(cfg.port), u, k, s, pass, pin, l, r, cancel, progress)
            } }
        }
    }
}

/// The C strings of a NAS record for one call (`SFTP.call` is private to its file): host, user, auth kind, secret, passphrase (nil when none), pinned key.
enum SFTPArgs {
    static func with(_ cfg: SFTPConfig, secret: String, passphrase: String?,
                     _ body: (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>,
                              UnsafePointer<CChar>?, UnsafePointer<CChar>) -> Int32) -> Int32 {
        cfg.host.withCString { h in cfg.user.withCString { u in cfg.auth.withCString { k in secret.withCString { s in cfg.hostKey.withCString { pin in
            if let passphrase, !passphrase.isEmpty { return passphrase.withCString { body(h, u, k, s, $0, pin) } }
            return body(h, u, k, s, nil, pin)
        } } } } }
    }
}

// MARK: - Views

/// A menu of the sources a file can be sent to; while it runs, the progress and « Annuler » take its place; the outcome is an alert on this control only.
struct SendToSourceMenu<Label: View>: View {
    let file: URL
    let kind: UploadKind
    var title: String? = nil
    var components: [String]? = nil
    var scoped = false
    @ViewBuilder var label: () -> Label
    @ObservedObject private var store = UploadStore.shared
    @ObservedObject private var sources = SourceStore.shared
    /// a WebDAV target is not sent to at once: its destination folder is picked on the server first
    @State private var webdavPick: GameSource?

    var body: some View {
        let key = UploadStore.key(file: file, kind: kind)
        let active = store.running(key)
        Group {
            if let job = active.first {
                HStack(spacing: 8) {
                    ProgressView(value: job.state.fraction).frame(maxWidth: 90)
                    Text(job.state.total > 0 ? "\(Int(job.state.fraction * 100)) %" : job.state.phase)
                        .font(Theme.body(11, .medium)).foregroundStyle(Theme.muted)
                    Button("Annuler") { store.cancel(jobId: job.id) }.font(Theme.body(11, .semibold)).foregroundStyle(Theme.warn)
                }
                .buttonStyle(.plain)
            } else {
                let targets = store.targets
                Menu {
                    if targets.isEmpty {
                        Text("Aucune source ne peut recevoir : ajoute une NAS (SFTP), un serveur WebDAV ou un dossier dans Réglages › Sources.")
                    }
                    ForEach(targets) { s in
                        Button {
                            if s.kind == .webdav { webdavPick = s }
                            else { store.upload(file: file, kind: kind, title: title, components: components, to: s.id, scoped: scoped) }
                        } label: {
                            SwiftUI.Label("\(s.name) · \(s.location)", systemImage: s.kind == .sftp ? "externaldrive.connected.to.line.below" : s.kind == .webdav ? "globe" : "folder")
                        }
                    }
                } label: { label() }
            }
        }
        .sheet(item: $webdavPick) { src in
            WebDAVFolderPicker(source: src) { folder in
                store.upload(file: file, kind: kind, title: title, components: components, to: src.id, scoped: scoped, webdavFolder: folder)
            }
        }
        .alert(store.last?.ok == false ? "Envoi impossible" : "Envoi", isPresented: Binding(get: { store.last?.key == key }, set: { if !$0 { store.last = nil } })) {
            Button("OK") { store.last = nil }
        } message: { Text(store.last?.text ?? "") }
    }
}

extension SendToSourceMenu where Label == SwiftUI.Label<Text, Image> {
    /// The default label: « Envoyer vers une source ».
    init(file: URL, kind: UploadKind, title: String? = nil, components: [String]? = nil, scoped: Bool = false) {
        self.init(file: file, kind: kind, title: title, components: components, scoped: scoped) {
            SwiftUI.Label("Envoyer vers une source", systemImage: "icloud.and.arrow.up")
        }
    }
}

/// The transfers in progress (the Sources page): one row each, a bar, « Annuler ».
struct UploadsCard: View {
    @ObservedObject private var store = UploadStore.shared

    private static func progressText(_ st: DownloadState) -> String {
        guard st.total > 0 else { return st.phase }
        let done = byteText(st.done), total = byteText(st.total)
        if st.rate > 1_048_576 {
            return String(localized: "\(done) sur \(total) · \(Int(st.rate / Double(1 << 20))) Mo/s")
        }
        return String(localized: "\(done) sur \(total)")
    }

    var body: some View {
        let jobs = store.jobs.values.sorted { $0.id < $1.id }
        if !jobs.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel(title: "Envois en cours")
                GroupCard {
                    ForEach(jobs) { j in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("\(j.title) → \(j.sourceName)").font(Theme.body(14, .medium)).foregroundStyle(Theme.text).lineLimit(2)
                                Spacer()
                                Button("Annuler") { store.cancel(jobId: j.id) }.font(Theme.body(13, .semibold)).foregroundStyle(Theme.warn).buttonStyle(.plain)
                            }
                            ProgressView(value: j.state.fraction)
                            Text(Self.progressText(j.state))
                                .font(Theme.body(12)).foregroundStyle(Theme.muted)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        Hairline()
                    }
                }
            }
        }
    }
}

// MARK: - Remote source browsing (save backups & .ibhost packs) + AutoSaveSync

struct RemoteSourceFile: Identifiable, Hashable {
    var id: String { sourceId + "|" + remotePath }
    let sourceId: String
    let sourceName: String
    let name: String
    let rel: String
    let remotePath: String
    let size: Int64
}

enum SourceRemoteFiles {
    /// Every file of the `SaveBackups` folder of an SFTP source (one level of subfolders: `<Game> [<title id>]/<file>`).
    /// Returns `nil` when the source is not usable or unreachable, and `[]` when the folder was reached and is empty.
    nonisolated static func sftpSaveBackupListingResult(_ src: GameSource) -> [SFTP.Entry]? {
        guard src.kind == .sftp, let cfg = src.sftp, cfg.isComplete, !cfg.hostKey.isEmpty,
              let secret = SFTPSecrets.get(source: src.id, field: "secret") else { return nil }
        let passphrase = SFTPSecrets.get(source: src.id, field: "passphrase")
        var backupCfg = cfg
        let base = cfg.folder.trimmingCharacters(in: .whitespacesAndNewlines)
        backupCfg.folder = base.isEmpty ? "SaveBackups" : (base.hasSuffix("/") ? "\(base)SaveBackups" : "\(base)/SaveBackups")
        if case .success(let listing) = SFTP.list(backupCfg, secret: secret, passphrase: passphrase) { return listing.files }
        return nil
    }

    /// Every file of the `SaveBackups` folder of an SFTP source (one level of subfolders: `<Game> [<title id>]/<file>`); empty when the source is
    /// not usable or unreachable.
    nonisolated static func sftpSaveBackupListing(_ src: GameSource) -> [SFTP.Entry] {
        sftpSaveBackupListingResult(src) ?? []
    }

    static func listSaveBackups(titleID: String) async -> [RemoteSourceFile] {
        let sources = await MainActor.run { UploadStore.shared.targets }
        let items = await Task.detached(priority: .userInitiated) {
            var collected: [RemoteSourceFile] = []
            for src in sources {
                switch src.kind {
                case .sftp:
                    for entry in sftpSaveBackupListing(src) where AutoSaveSyncLogic.isSaveBackupFile(entry.rel, titleID: titleID) {
                        let fileName = (entry.rel as NSString).lastPathComponent
                        collected.append(RemoteSourceFile(sourceId: src.id, sourceName: src.name, name: fileName, rel: entry.rel, remotePath: entry.path, size: entry.size))
                    }
                case .folder:
                    guard let bookmark = src.bookmark else { continue }
                    var stale = false
                    guard let root = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { continue }
                    let scoped = root.startAccessingSecurityScopedResource()
                    defer { if scoped { root.stopAccessingSecurityScopedResource() } }
                    let saveRoot = root.appendingPathComponent("SaveBackups", isDirectory: true)
                    let resolvedSaveRoot = saveRoot.resolvingSymlinksInPath().path
                    let fm = FileManager.default
                    guard fm.fileExists(atPath: saveRoot.path),
                          let enumerator = fm.enumerator(at: saveRoot, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { continue }
                    for case let fileURL as URL in enumerator {
                        let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        guard vals?.isRegularFile == true else { continue }
                        let resolvedFile = fileURL.resolvingSymlinksInPath().path
                        let prefix = resolvedSaveRoot.hasSuffix("/") ? resolvedSaveRoot : resolvedSaveRoot + "/"
                        guard resolvedFile.hasPrefix(prefix) else { continue }
                        let rel = String(resolvedFile.dropFirst(prefix.count))
                        guard AutoSaveSyncLogic.isSaveBackupFile(rel, titleID: titleID) else { continue }
                        collected.append(RemoteSourceFile(sourceId: src.id, sourceName: src.name, name: fileURL.lastPathComponent, rel: rel, remotePath: "SaveBackups/" + rel, size: Int64(vals?.fileSize ?? 0)))
                    }
                case .lan:
                    continue
                case .webdav:
                    continue
                }
            }
            return AutoSaveSyncLogic.newestBackupFirst(collected, nameOf: \.name)
        }.value
        return items
    }

    static func listHostPacks() async -> [RemoteSourceFile] {
        let sources = await MainActor.run { UploadStore.shared.targets }
        let items = await Task.detached(priority: .userInitiated) {
            var collected: [RemoteSourceFile] = []
            for src in sources {
                switch src.kind {
                case .sftp:
                    guard let cfg = src.sftp, cfg.isComplete, !cfg.hostKey.isEmpty,
                          let secret = SFTPSecrets.get(source: src.id, field: "secret") else { continue }
                    let passphrase = SFTPSecrets.get(source: src.id, field: "passphrase")
                    if case .success(let listing) = SFTP.list(cfg, secret: secret, passphrase: passphrase) {
                        for entry in listing.files where HostPackFilter.isHostPackFileName(entry.rel) && HostPackFilter.isOutsideAppFolders(entry.rel) {
                            let fileName = (entry.rel as NSString).lastPathComponent
                            collected.append(RemoteSourceFile(sourceId: src.id, sourceName: src.name, name: fileName, rel: entry.rel, remotePath: entry.path, size: entry.size))
                        }
                    }
                case .folder:
                    guard let bookmark = src.bookmark else { continue }
                    var stale = false
                    guard let root = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { continue }
                    let scoped = root.startAccessingSecurityScopedResource()
                    defer { if scoped { root.stopAccessingSecurityScopedResource() } }
                    let fm = FileManager.default
                    let top = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles])) ?? []
                    for item in top {
                        let vals = try? item.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey])
                        if vals?.isRegularFile == true, HostPackFilter.isHostPackFileName(item.lastPathComponent) {
                            collected.append(RemoteSourceFile(sourceId: src.id, sourceName: src.name, name: item.lastPathComponent, rel: item.lastPathComponent, remotePath: item.lastPathComponent, size: Int64(vals?.fileSize ?? 0)))
                        } else if vals?.isDirectory == true, HostPackFilter.isOutsideAppFolders(item.lastPathComponent + "/") {
                            let sub = (try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles])) ?? []
                            for child in sub {
                                let cv = try? child.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                                if cv?.isRegularFile == true, HostPackFilter.isHostPackFileName(child.lastPathComponent) {
                                    let rel = "\(item.lastPathComponent)/\(child.lastPathComponent)"
                                    collected.append(RemoteSourceFile(sourceId: src.id, sourceName: src.name, name: child.lastPathComponent, rel: rel, remotePath: rel, size: Int64(cv?.fileSize ?? 0)))
                                }
                            }
                        }
                    }
                case .lan:
                    continue
                case .webdav:
                    continue
                }
            }
            return collected.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }.value
        return items
    }

    /// Fetches one file of a source (a save backup, an `.ibhost` pack) to `localURL`.  `cancel` stops it (`SourceError.cancelledText`, nothing left
    /// behind); `progress` gets `(done, total)` bytes while it runs.
    static func download(_ file: RemoteSourceFile, to localURL: URL, cancel: CancelFlag = CancelFlag(),
                         progress: (@Sendable (Int64, Int64) -> Void)? = nil) async -> Result<URL, SourceError> {
        let src = await MainActor.run { SourceStore.shared.source(file.sourceId) }
        guard let src else { return .failure(SourceError(text: String(localized: "Source introuvable."))) }
        return await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try? fm.removeItem(at: localURL)
            switch src.kind {
            case .sftp:
                guard let cfg = src.sftp, cfg.isComplete, !cfg.hostKey.isEmpty,
                      let secret = SFTPSecrets.get(source: src.id, field: "secret") else {
                    return .failure(SourceError(text: String(localized: "Identifiants SFTP manquants.")))
                }
                let passphrase = SFTPSecrets.get(source: src.id, field: "passphrase")
                let rc = cancel.bridgingToCore(partPath: localURL.path, total: file.size, progress: progress) { flag in
                    SFTP.download(cfg, secret: secret, passphrase: passphrase, remote: file.remotePath, part: localURL.path, cancel: flag)
                }
                guard rc == 0 else {
                    try? fm.removeItem(at: localURL)
                    if rc == SFTP.cancelled { return .failure(SourceError(text: SourceError.cancelledText)) }
                    let msg = Engine.lastError()
                    return .failure(SourceError(text: msg.isEmpty ? String(localized: "Téléchargement impossible.") : msg))
                }
                progress?(file.size, file.size)
                return .success(localURL)
            case .folder:
                guard let bookmark = src.bookmark else {
                    return .failure(SourceError(text: String(localized: "Signet du dossier introuvable.")))
                }
                var stale = false
                guard let root = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
                    return .failure(SourceError(text: String(localized: "Signet du dossier invalide.")))
                }
                let scoped = root.startAccessingSecurityScopedResource()
                defer { if scoped { root.stopAccessingSecurityScopedResource() } }
                var sourceURL = root
                for comp in file.remotePath.split(separator: "/") where !comp.isEmpty && comp != "." && comp != ".." {
                    sourceURL.appendPathComponent(String(comp))
                }
                var coordError: NSError?
                var copyResult: Result<URL, SourceError> = .failure(SourceError(text: String(localized: "Copie impossible.")))
                NSFileCoordinator().coordinate(readingItemAt: sourceURL, options: [], error: &coordError) { readable in
                    do {
                        try Self.copyChunked(from: readable, to: localURL, total: file.size, cancel: cancel, progress: progress)
                        copyResult = .success(localURL)
                    } catch {
                        try? fm.removeItem(at: localURL)
                        copyResult = .failure((error as? SourceError) ?? SourceError(text: error.localizedDescription))
                    }
                }
                if let coordError {
                    return .failure(SourceError(text: coordError.localizedDescription))
                }
                return copyResult
            case .webdav:
                guard let cfg = src.webdav, cfg.isComplete,
                      let password = WebDAVSecrets.get(source: src.id, field: "password") else {
                    return .failure(SourceError(text: String(localized: "Identifiants WebDAV manquants.")))
                }
                let rc = cancel.bridgingToCore(partPath: localURL.path, total: file.size, progress: progress) { flag in
                    WebDAV.download(cfg, password: password, remote: file.remotePath, part: localURL.path, cancel: flag)
                }
                guard rc == 0 else {
                    try? fm.removeItem(at: localURL)
                    if rc == SFTP.cancelled { return .failure(SourceError(text: SourceError.cancelledText)) }
                    let msg = WebDAV.takeDownloadError(forPart: localURL.path) ?? ""
                    return .failure(SourceError(text: msg.isEmpty ? String(localized: "Téléchargement impossible.") : msg))
                }
                progress?(file.size, file.size)
                return .success(localURL)
            case .lan:
                return .failure(SourceError(text: String(localized: "Source LAN en lecture seule.")))
            }
        }.value
    }

    /// A copy by 1 MiB chunks that checks `cancel` and reports progress between chunks.
    nonisolated static func copyChunked(from: URL, to: URL, total: Int64, cancel: CancelFlag,
                                        progress: (@Sendable (Int64, Int64) -> Void)?) throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: to.path, contents: nil) else { throw SourceError(text: String(localized: "Copie impossible.")) }
        let input = try FileHandle(forReadingFrom: from)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: to)
        defer { try? output.close() }
        var done: Int64 = 0
        while true {
            if cancel.isSet { throw SourceError(text: SourceError.cancelledText) }
            let chunk = try input.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            try output.write(contentsOf: chunk)
            done += Int64(chunk.count)
            progress?(done, max(total, done))
        }
    }
}

@MainActor
enum AutoSaveSync {
    static let sourceKey = "auto_save_backup_source"
    private static let stampsKey = "auto_save_backup_stamps"

    static func syncPendingSavesIfEnabled(library: LibraryStore, chain: ChainRunner) {
        guard !chain.running, !ExportedGame.isPlayer else { return }
        let targetId = AppSettings.string(sourceKey) ?? ""
        guard !targetId.isEmpty,
              UploadStore.shared.targets.contains(where: { $0.id == targetId }) else { return }
        let stamps = (UserDefaults.standard.dictionary(forKey: stampsKey) as? [String: TimeInterval]) ?? [:]
        for game in library.games {
            guard let snap = Saves.snapshots(for: game.id).first else { continue }
            let key = AutoSaveSyncLogic.stampKey(targetId: targetId, titleID: game.id)
            guard AutoSaveSyncLogic.needsSync(titleID: game.id, latestSnapDate: snap.date, lastSyncedStamp: stamps[key]) else { continue }
            guard !UploadStore.shared.isRunning(file: snap.payload, kind: .save) else { continue }
            let snapStamp = snap.date.timeIntervalSince1970
            UploadStore.shared.upload(file: snap.payload, kind: .save, title: game.name, components: UploadStore.components(for: snap), to: targetId) { ok in
                guard ok else { return }
                var current = (UserDefaults.standard.dictionary(forKey: stampsKey) as? [String: TimeInterval]) ?? [:]
                current[key] = snapStamp
                UserDefaults.standard.set(current, forKey: stampsKey)
            }
        }
    }
}

import Foundation
import Combine
import CryptoKit
import ImageIO

// MARK: - Covers before the download

/// The cover of a game that is only on a source (« Dans le cloud »), read from the head of its file, never the whole file (`ibuilder_sftp_covers`,
/// `ibuilder_lan_covers`, `ibuilder_local_covers`: crates/ibuilder-ffi remote_cover.rs):
///
/// * a `.nup`: no key (the icon is in the package's meta block);
/// * a `.nsp` / `.xci` / `.nsz`: only the control NCA, decrypted with `Documents/prod.keys` (a few hundred KB); no `prod.keys`, no cover, said once in the log.
///
/// At most 4 MiB are read per game; past that, or when the package has no icon, or on any failure, the shelf keeps its generated cover.  Covers are cached in
/// `Documents/.covers/<key>.jpg` and what each read said in `Documents/.covers/outcomes.tsv` (source, remote path, size, outcome, why), so a game is not read again
/// until its size changes (a failure is tried again once per launch; « needs keys » once `prod.keys` is there).  One session per source for the whole pass, off the main thread,
/// after the listing.  Nothing here runs before the user added a source.
@MainActor
final class RemoteCovers: ObservableObject {
    static let shared = RemoteCovers()
    nonisolated static let budget: Int64 = 4 << 20
    nonisolated static let exts: Set<String> = ["nsp", "xci", "nsz", "xcz", "nup"]

    @Published private(set) var revision: Int = 0
    private var running = false
    /// The cancel flag and the source of the read in flight (`cancelRunning`).
    private var runningCancel: CancelFlag?
    private var runningSourceId: String?
    private var scanningLocal = false
    private var again = Set<String>()
    private var triedThisLaunch = Set<String>()
    private var triedLocal = Set<String>()
    private var pendingLocalImports: [ImportEntry]?
    /// The covers already read, by key: bounded (a NAS of hundreds of games kept every JPEG for the life of the process, and a game runs in this
    /// same process); an evicted one is read back from `.covers/`.
    /// The cover files' bytes, bounded: covers are shrunk to the size `CoverView` draws (`loadDisk`), so 64 MB holds every cover of a large
    /// library (8 MB held three or four NAS covers of 1 to 3 MB, and each render read the others from disk on the main thread).
    private var memory = BoundedDataCache(costLimit: 64 << 20, countLimit: 600)
    private var missingCache = Set<String>()

    nonisolated static var dir: URL { Engine.documents.appendingPathComponent(".covers", isDirectory: true) }
    nonisolated private static var outcomesURL: URL { dir.appendingPathComponent("outcomes.tsv") }

    /// A name that is safe as a file name and stable for one remote file.
    nonisolated static func key(_ r: RemoteFile) -> String {
        let h = SHA256.hash(data: Data((r.sourceId + "|" + r.remote).utf8))
        return h.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Stable cover cache key for a local game archive filename (persisted across download -> build).
    nonisolated static func localKey(forFileName name: String) -> String {
        let h = SHA256.hash(data: Data(name.lowercased().utf8))
        return "local-" + h.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// The cover read before the download, when there is one (the shelf shows it greyed, under the cloud badge).
    func icon(for r: RemoteFile) -> Data? {
        let k = Self.key(r)
        if let m = memory[k] { return m }
        if missingCache.contains(k) { return nil }
        guard let d = loadDisk(k) else {
            missingCache.insert(k)
            return nil
        }
        memory[k] = d
        return d
    }

    /// A cover file larger than this is re-encoded at the size `CoverView` decodes (`CoverImageCache.maxPixels`) the first time it is read.
    nonisolated static let shrinkAbove = 400 << 10

    /// The cover file of a key, else nil. One larger than `shrinkAbove` (a NAS cover can be 3 MB) is shrunk once and written back, so the
    /// memory cache holds many and no render reads megabytes again.
    private func loadDisk(_ k: String) -> Data? {
        let url = Self.dir.appendingPathComponent(k + ".jpg")
        guard let d = try? Data(contentsOf: url), !d.isEmpty else { return nil }
        guard d.count > Self.shrinkAbove, let small = Self.shrunk(d) else { return d }
        Task.detached(priority: .utility) { try? small.write(to: url, options: .atomic) }
        return small
    }

    /// The picture re-encoded as a JPEG whose longest side is `CoverImageCache.maxPixels`; nil when it cannot be read or would not be smaller.
    nonisolated static func shrunk(_ data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: CoverImageCache.maxPixels,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest), out.length > 0, out.length < data.count else { return nil }
        return out as Data
    }

    /// Persists cover artwork for a downloaded or locally imported archive file.
    func persistCover(_ data: Data, forFileName name: String, notify: Bool = true) {
        guard !data.isEmpty, !name.isEmpty else { return }
        let data = data.count > Self.shrinkAbove ? (Self.shrunk(data) ?? data) : data
        let k = Self.localKey(forFileName: name)
        memory[k] = data
        missingCache.remove(k)
        let outURL = Self.dir.appendingPathComponent(k + ".jpg")
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
            try? data.write(to: outURL, options: .atomic)
        }
        if notify {
            revision &+= 1
        }
    }

    /// Resolves cover art for a local unbuilt/downloaded file or external archive, falling back to matching remote source covers.
    func icon(forFileName name: String, titleId: String?, remotes: [RemoteFile]) -> Data? {
        let k = Self.localKey(forFileName: name)
        if let m = memory[k] { return m }
        if !missingCache.contains(k) {
            if let d = loadDisk(k) {
                memory[k] = d
                return d
            }
            missingCache.insert(k)
        }
        let cleanTid = titleId?.uppercased()
        for matched in remotes where matched.name.caseInsensitiveCompare(name) == .orderedSame
            || (cleanTid.map { !$0.isEmpty && (matched.titleId ?? FolderScan.titleId(in: matched.name))?.uppercased() == $0 } ?? false) {
            if let remoteIcon = icon(for: matched) {
                persistCover(remoteIcon, forFileName: name, notify: false)
                return remoteIcon
            }
        }
        return nil
    }

    /// Extracts cover art for locally imported `.nsp`/`.xci`/`.nsz` files that have no cached cover yet.
    func scanLocalImports(_ imports: [ImportEntry]) {
        guard Engine.keysPresent else { return }
        if scanningLocal {
            pendingLocalImports = imports
            return
        }
        let fm = FileManager.default
        var todo: [(fileName: String, path: String, size: Int64, ext: String, cacheKey: String, triedKey: String)] = []
        for e in imports where e.icon == nil {
            let url = URL(fileURLWithPath: e.id)
            let fileName = url.lastPathComponent
            let ext = url.pathExtension.lowercased()
            guard ["nsp", "xci", "nsz", "xcz"].contains(ext) else { continue }
            let tid = e.titleId ?? FolderScan.titleId(in: fileName)
            if case .base = ContentKind.of(meta: e.meta, titleId: tid) {} else { continue }
            let k = Self.localKey(forFileName: fileName)
            let tk = "\(k)|\(e.size)"
            if memory[k] != nil || fm.fileExists(atPath: Self.dir.appendingPathComponent(k + ".jpg").path) { continue }
            if triedLocal.contains(tk) { continue }
            if fileName.contains("\t") || fileName.contains("\n") || e.id.contains("\t") || e.id.contains("\n") { continue }
            todo.append((fileName, e.id, e.size, ext, k, tk))
        }
        guard !todo.isEmpty else { return }
        scanningLocal = true
        for item in todo { triedLocal.insert(item.triedKey) }
        let keysPath = Engine.keysURL.path
        let outDir = Self.dir.path
        let itemsSpec = todo.map { "\($0.cacheKey)\t\($0.path)\t\($0.size)\t\($0.ext)\n" }.joined()
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
            var buf = [CChar](repeating: 0, count: 64 * 1024)
            let rc = itemsSpec.withCString { it in
                keysPath.withCString { kp in
                    outDir.withCString { out in
                        ibuilder_local_covers(it, kp, out, Self.budget, nil, &buf, Int32(buf.count))
                    }
                }
            }
            let outText = rc >= 0 ? String(cString: buf) : ""
            await MainActor.run {
                self.scanningLocal = false
                var iconKeys: [String] = []
                for line in outText.split(separator: "\n") {
                    let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                    if f.count >= 2, f[1] == "icon" {
                        iconKeys.append(f[0])
                    }
                }
                if !iconKeys.isEmpty {
                    for k in iconKeys {
                        self.memory[k] = nil
                        self.missingCache.remove(k)
                    }
                    self.revision &+= 1
                    NotificationCenter.default.post(name: SourceStore.landed, object: nil)
                }
                if let pending = self.pendingLocalImports {
                    self.pendingLocalImports = nil
                    self.scanLocalImports(pending)
                }
            }
        }
    }

    // MARK: outcomes

    private struct Outcome { var status: String; var size: Int64; var why: String }

    nonisolated private static func loadOutcomes() -> [String: Outcome] {
        guard let text = try? String(contentsOf: outcomesURL, encoding: .utf8) else { return [:] }
        var out: [String: Outcome] = [:]
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if f.count >= 4, let size = Int64(f[2]) { out[f[0]] = Outcome(status: f[1], size: size, why: f.count > 3 ? f[3] : "") }
        }
        return out
    }

    nonisolated private static func saveOutcomes(_ o: [String: Outcome]) {
        var text = "# covers read before the download: key, outcome, size, why\n"
        for (k, v) in o.sorted(by: { $0.key < $1.key }) { text += "\(k)\t\(v.status)\t\(v.size)\t\(v.why.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " "))\n" }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? text.write(to: outcomesURL, atomically: true, encoding: .utf8)
    }

    // MARK: the pass

    /// Reads the covers of the games of this source that are not on the iPhone and have none yet.  Called when a listing ends.
    func scan(sourceId: String) {
        guard !running else { again.insert(sourceId); return }
        guard let src = SourceStore.shared.source(sourceId), src.error == nil else { return }
        let fm = FileManager.default
        let outcomes = Self.loadOutcomes()
        let haveKeys = Engine.keysPresent
        let localNames: Set<String> = {
            var s = Set<String>()
            for d in [Engine.gamesDir, Engine.importsDir, Engine.documents] {
                for n in (try? fm.contentsOfDirectory(atPath: d.path)) ?? [] { s.insert(n.lowercased()) }
            }
            return s
        }()
        var todo: [(RemoteFile, String)] = []
        var keysNote = false
        for r in SourceStore.shared.files(of: sourceId) {
            let ext = Self.extOf(r, src)
            guard Self.exts.contains(ext), !r.placeholder, !localNames.contains(r.name.lowercased()) else { continue }
            let k = Self.key(r)
            if fm.fileExists(atPath: Self.dir.appendingPathComponent(k + ".jpg").path), outcomes[k]?.size == r.size { continue }
            if let o = outcomes[k], o.size == r.size {
                switch o.status {
                case "none", "budget": continue
                case "keys" where !haveKeys: continue
                case "failed" where triedThisLaunch.contains(k): continue
                default: break
                }
            }
            if ext != "nup", !haveKeys { keysNote = true; continue }
            todo.append((r, ext))
        }
        if keysNote { RunJournal.app("couvertures : prod.keys absent, la couverture d'un .nsp / .xci / .nsz se lit avec (celles des .nup n'en ont pas besoin)") }
        guard !todo.isEmpty else { return }
        running = true
        let cancel = CancelFlag()
        runningCancel = cancel
        runningSourceId = sourceId
        for (r, _) in todo { triedThisLaunch.insert(Self.key(r)) }
        let keysPath = haveKeys ? Engine.keysURL.path : ""
        let secret = src.kind == .sftp ? SFTPSecrets.get(source: sourceId, field: "secret") : nil
        let passphrase = src.kind == .sftp ? SFTPSecrets.get(source: sourceId, field: "passphrase") : nil
        Task.detached(priority: .utility) {
            let result = Self.read(src, todo: todo, keysPath: keysPath, secret: secret, passphrase: passphrase, cancel: cancel)
            await MainActor.run { self.finish(src, todo: todo, result: result) }
        }
    }

    nonisolated private static func extOf(_ r: RemoteFile, _ src: GameSource) -> String {
        let name = src.kind == .lan ? (r.payload ?? r.name) : r.name
        return (name as NSString).pathExtension.lowercased()
    }

    private struct Line { var key: String; var status: String; var bytes: Int64; var requests: Int; var title: String; var message: String }

    /// The batch, in one session.  Returns the result lines, or a failure for the session itself.
    nonisolated private static func read(_ src: GameSource, todo: [(RemoteFile, String)], keysPath: String, secret: String?, passphrase: String?,
                                         cancel: CancelFlag) -> Result<[Line], SourceError> {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var scoped = false
        var root: URL?
        var items = ""
        for (r, ext) in todo {
            let k = key(r)
            // a path with a tab or a newline cannot travel in the tab-separated list, and changing it would ask for another file: the item is skipped
            if r.remote.contains(where: { $0 == "\t" || $0 == "\n" || $0 == "\r" }) { continue }
            switch src.kind {
            case .sftp: items += "\(k)\t\(r.remote)\t\(r.size)\t\(ext)\n"
            case .lan: items += "\(k)\t\(r.remote)\t\(r.size)\t\(ext)\n"
            case .folder: break
            case .webdav: break   // no core covers call for WebDAV: the cover is read once the game is here
            }
        }
        if src.kind == .folder {
            guard let bookmark = src.bookmark else { return .failure(SourceError(text: "signet perdu")) }
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return .failure(SourceError(text: "signet introuvable")) }
            scoped = url.startAccessingSecurityScopedResource()
            root = url
            for (r, ext) in todo where !r.remote.contains(where: { $0 == "\t" || $0 == "\n" || $0 == "\r" }) { items += "\(key(r))\t\(url.appendingPathComponent(r.remote).path)\t\(r.size)\t\(ext)\n" }
        }
        defer { if scoped { root?.stopAccessingSecurityScopedResource() } }
        var cap = 64 * 1024
        for _ in 0..<2 {
            var buf = [CChar](repeating: 0, count: cap)
            var rc: Int32 = -1
            switch src.kind {
            case .sftp:
                guard let cfg = src.sftp, let secret else { return .failure(SourceError(text: "le mot de passe ou la clé n'est plus dans le Trousseau")) }
                // every covers call gets the same cancel flag (a source removed, a refresh cancelled): the games read before it keep their covers
                rc = cancel.bridgingToCore(partPath: nil, total: 0, progress: nil) { flag in
                    SFTPArgs.with(cfg, secret: secret, passphrase: passphrase) { h, u, kind, s, pass, pin in
                        items.withCString { it in keysPath.withCString { kp in dir.path.withCString { out in
                            ibuilder_sftp_covers(h, Int32(cfg.port), u, kind, s, pass, pin, it, kp, out, budget, flag, &buf, Int32(cap))
                        } } }
                    }
                }
            case .lan:
                rc = cancel.bridgingToCore(partPath: nil, total: 0, progress: nil) { flag in
                    src.location.withCString { a in items.withCString { it in keysPath.withCString { kp in dir.path.withCString { out in
                        ibuilder_lan_covers(a, it, kp, out, budget, flag, &buf, Int32(cap))
                    } } } }
                }
            case .folder:
                rc = cancel.bridgingToCore(partPath: nil, total: 0, progress: nil) { flag in
                    items.withCString { it in keysPath.withCString { kp in dir.path.withCString { out in
                        ibuilder_local_covers(it, kp, out, budget, flag, &buf, Int32(cap))
                    } } }
                }
            case .webdav:
                return .success([])   // nothing read at a distance: no line, retried like a cancelled read
            }
            // cancelled: no second, larger try, and a cancel that ended in an error code (during the connect) is not a failure of these games
            // (no line = not read: tried again at the next scan, not marked « failed » for the rest of the launch)
            if cancel.isSet, rc < 0 || Int(rc) >= cap { return .success([]) }
            if rc < 0 { return .failure(SourceError(text: Engine.lastError())) }
            if Int(rc) >= cap { cap = Int(rc) + 1; continue }
            var lines: [Line] = []
            for l in String(cString: buf).split(separator: "\n") {
                let f = l.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard f.count >= 6 else { continue }
                lines.append(Line(key: f[0], status: f[1], bytes: Int64(f[2]) ?? 0, requests: Int(f[3]) ?? 0, title: f[4], message: f[5]))
            }
            return .success(lines)
        }
        return .failure(SourceError(text: "résultat trop long"))
    }

    /// Stops the covers read in flight (all sources, or only `sourceId`'s): the covers already read are kept, the others are tried at the next scan.
    func cancelRunning(sourceId: String? = nil) {
        guard running, sourceId == nil || sourceId == runningSourceId else { return }
        runningCancel?.set()
        if let sourceId { again.remove(sourceId) } else { again.removeAll() }
    }

    private func finish(_ src: GameSource, todo: [(RemoteFile, String)], result: Result<[Line], SourceError>) {
        running = false
        runningCancel = nil
        runningSourceId = nil
        var outcomes = Self.loadOutcomes()
        var landed = 0
        switch result {
        case .failure(let e):
            RunJournal.app("couvertures (\(src.name)) : lecture impossible : \(e.text) (réessayé au prochain lancement)")
            for (r, _) in todo { outcomes[Self.key(r)] = Outcome(status: "failed", size: r.size, why: e.text) }
        case .success(let lines):
            let byKey = Dictionary(lines.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            for (r, _) in todo {
                let k = Self.key(r)
                guard let l = byKey[k] else { continue }   // cancelled before this game
                outcomes[k] = Outcome(status: l.status, size: r.size, why: l.message)
                memory[k] = nil
                missingCache.remove(k)
                let cost = "lu en \(l.requests) requête\(l.requests > 1 ? "s" : ""), \(ByteCountFormatter.string(fromByteCount: l.bytes, countStyle: .file))"
                switch l.status {
                case "icon": landed += 1; RunJournal.app("couverture : \(r.display) (\(whereText(src))) : lue avant le téléchargement, \(cost)")
                case "none": RunJournal.app("couverture : \(r.display) (\(whereText(src))) : aucune : \(l.message)")
                case "keys": RunJournal.app("couverture : \(r.display) (\(whereText(src))) : prod.keys requis")
                case "budget": RunJournal.app("couverture : \(r.display) (\(whereText(src))) : plus de \(ByteCountFormatter.string(fromByteCount: Self.budget, countStyle: .file)) à lire, couverture générée")
                default: RunJournal.app("couverture : \(r.display) (\(whereText(src))) : lecture impossible : \(l.message) (réessayé au prochain lancement)")
                }
            }
        }
        Self.saveOutcomes(outcomes)
        if landed > 0 {
            revision &+= 1
            NotificationCenter.default.post(name: SourceStore.landed, object: nil)
        }
        let next = again
        again.removeAll()
        for id in next { scan(sourceId: id) }
    }

    /// Re-scans local imports and configured sources after `prod.keys` is added or updated.
    func handleProdKeysChanged(imports: [ImportEntry]) {
        triedLocal.removeAll()
        triedThisLaunch.removeAll()
        missingCache.removeAll()
        scanLocalImports(imports)
        for src in SourceStore.shared.sources where src.error == nil {
            scan(sourceId: src.id)
        }
    }

    private func whereText(_ src: GameSource) -> String {
        switch src.kind {
        case .lan: "Sur le réseau local"
        case .sftp: "Sur la NAS"
        case .webdav: "Sur le WebDAV"
        case .folder: src.location
        }
    }
}

/// A string-keyed cache of small blobs with a byte budget (`NSCache`: evicts on its own under memory pressure). `cache[k] = nil` removes.
final class BoundedDataCache {
    private let cache = NSCache<NSString, NSData>()

    init(costLimit: Int, countLimit: Int) {
        cache.totalCostLimit = costLimit
        cache.countLimit = countLimit
    }

    subscript(key: String) -> Data? {
        get { cache.object(forKey: key as NSString) as Data? }
        set {
            if let newValue { cache.setObject(newValue as NSData, forKey: key as NSString, cost: newValue.count) }
            else { cache.removeObject(forKey: key as NSString) }
        }
    }

    func removeAll() { cache.removeAllObjects() }
}

import Foundation
import Security

/// A server reached over WebDAV (a NAS, Nextcloud, a plain Apache / nginx share): address, user, folder, the password in the
/// Keychain.  Pure Swift and Foundation (URLSession, XMLParser): no core call, no new dependency.  This file is the settings
/// record, the Keychain and the three calls, as `SFTP.swift` is for the NAS.  Opt-in: nothing here is called until the user
/// adds a server, and it only ever talks to the one address of that record.
struct WebDAVConfig: Codable, Hashable {
    /// the server as typed, normalized (`WebDAVSetupLogic.normalizedServer`): `scheme://host[:port][/base path]`, no trailing "/"
    var server: String
    var user: String
    /// the folder that holds the games, as a URL path ("/dav/Jeux"); empty: the server address itself
    var folder: String
    /// trust this server's self-signed certificate (HTTPS only; the address's host, no other)
    var allowInsecure: Bool = false

    var isComplete: Bool {
        guard let c = URLComponents(string: server), let scheme = c.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = c.host, !host.isEmpty else { return false }
        return !user.trimmingCharacters(in: .whitespaces).isEmpty
    }
    var isHTTPS: Bool { URLComponents(string: server)?.scheme?.lowercased() == "https" }
    var host: String { URLComponents(string: server)?.host ?? server }
    var label: String {
        guard let c = URLComponents(string: server), let host = c.host else { return server }
        let scheme = c.scheme?.lowercased() ?? ""
        let port = c.port ?? (scheme == "https" ? 443 : 80)
        let isDefault = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        return "\(user)@\(host)" + (isDefault ? "" : ":\(port)")
    }
}

/// The password, in the Keychain: this device only, never in the sources file, never in a log, never in a backup
/// (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`).  `SFTPSecrets`, with the one field a WebDAV login has.
enum WebDAVSecrets {
    private static let service = "dev.ibuildernx.webdav"

    private static func query(_ id: String, _ field: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "\(id).\(field)"]
    }

    /// When the Keychain refuses (an app signed with no application identifier, as the simulator build is: -34018), the secret is held
    /// in memory until the app quits and is never written anywhere else: the user types it again at the next launch.
    private static var memory: [String: String] = [:]
    private static let lock = NSLock()

    /// The Keychain's status (0 = stored there).
    @discardableResult
    static func set(_ value: String, source id: String, field: String) -> OSStatus {
        var q = query(id, field)
        SecItemDelete(q as CFDictionary)
        lock.lock(); memory["\(id).\(field)"] = nil; lock.unlock()
        guard !value.isEmpty else { return errSecSuccess }
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        if status != errSecSuccess { lock.lock(); memory["\(id).\(field)"] = value; lock.unlock() }
        return status
    }

    static func get(source id: String, field: String) -> String? {
        lock.lock(); let held = memory["\(id).\(field)"]; lock.unlock()
        if let held { return held }
        var q = query(id, field)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func hasSecret(source id: String) -> Bool { get(source: id, field: "password") != nil }

    static func delete(source id: String) {
        lock.lock(); memory["\(id).password"] = nil; lock.unlock()
        SecItemDelete(query(id, "password") as CFDictionary)
    }
}

enum WebDAV {
    /// The SFTP listing's shape, shared: the store reads a WebDAV listing exactly as it reads a NAS one.
    typealias Entry = SFTP.Entry
    typealias Listing = SFTP.Listing

    /// The most responses one listing walk reads before it gives up (`SFTP.list` fails the same way, with the same words).
    private static let maxEntries = 16384
    /// The deepest a listing walk reads below the folder chosen: folders within folders are read, to this many levels.
    private static let maxDepth = 4
    /// The most folders one listing walk opens: past it the walk stops descending and keeps what it has found.
    private static let maxFolders = 1000
    /// The largest PROPFIND body read (a folder of games is far below this).
    private static let maxBodyBytes = 64 << 20

    // MARK: Paths and URLs

    /// "/dav/Jeux" from "/dav/Jeux/", "/" from "" — an absolute path, no trailing slash but the root's.
    static func normalizedPath(_ p: String) -> String {
        var t = p.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return "/" }
        if !t.hasPrefix("/") { t = "/" + t }
        while t.count > 1, t.hasSuffix("/") { t.removeLast() }
        return t
    }

    /// Where the games are listed: the config's folder, or the server address's own path when no folder was chosen.
    static func rootPath(_ cfg: WebDAVConfig) -> String {
        if !cfg.folder.trimmingCharacters(in: .whitespaces).isEmpty { return normalizedPath(cfg.folder) }
        return normalizedPath(URLComponents(string: cfg.server)?.path ?? "")
    }

    /// The characters a path segment may keep as they are (RFC 3986 `pchar`): everything else — a space, a `#`, the brackets of
    /// a title id — is percent-encoded, segment by segment, so a name the server decoded for the listing is the name asked for.
    private static let segmentAllowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@")

    static func encodedPath(_ decoded: String) -> String {
        decoded.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? String($0) }
            .joined(separator: "/")
    }

    /// The full URL of an absolute (decoded) path on the config's server: scheme, host and port of `server`, the path replaced.
    static func url(_ cfg: WebDAVConfig, path: String) -> URL? {
        guard var c = URLComponents(string: cfg.server), c.scheme != nil, c.host != nil else { return nil }
        c.path = ""
        c.query = nil
        c.fragment = nil
        guard let origin = c.string else { return nil }
        return URL(string: origin + encodedPath(normalizedPath(path)))
    }

    private static func request(_ cfg: WebDAVConfig, password: String, path: String, method: String) -> URLRequest? {
        guard let url = url(cfg, path: path) else { return nil }
        var r = URLRequest(url: url)
        r.httpMethod = method
        let basic = Data("\(cfg.user):\(password)".utf8).base64EncodedString()
        r.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
        return r
    }

    // MARK: Listing

    /// Lists the games folder and the folders inside it, recursively: a game nested in folders within folders is
    /// found, to `maxDepth` levels below the folder chosen.  The walk is level by level, the top level first, and
    /// a folder is opened once however many paths reach it (a server may alias one folder under several paths);
    /// past `maxFolders` folders opened or `maxEntries` entries read it stops descending and keeps what it has
    /// found.  Only the chosen folder refusing fails the listing: a folder deeper down that refuses is skipped,
    /// as a folder the scan cannot read is.
    static func list(_ cfg: WebDAVConfig, password: String) -> Result<Listing, SourceError> {
        let root = rootPath(cfg)
        var files: [Entry] = []
        var read = 0
        var visited: Set<String> = [normalizedPath(root)]
        var queue: [(path: String, rel: String, depth: Int)] = [(root, "", 0)]
        var head = 0
        while head < queue.count {
            let item = queue[head]
            head += 1
            let entries: [PropEntry]
            switch propfind(cfg, password: password, path: item.path) {
            case .failure(let e):
                if item.depth == 0 { return .failure(e) }
                continue
            case .success(let found): entries = found
            }
            read += entries.count
            var dirs: [(name: String, path: String)] = []
            for e in entries {
                let name = (e.path as NSString).lastPathComponent
                if e.isDir {
                    if !name.hasPrefix("."), !FolderScan.skipNames.contains(name) { dirs.append((name, e.path)) }
                } else if GameImport.isGameFile(name) {
                    files.append(Entry(rel: item.rel.isEmpty ? name : item.rel + "/" + name, size: e.size, path: e.path))
                }
            }
            if item.depth < maxDepth {
                dirs.sort { $0.name < $1.name }
                for d in dirs {
                    guard visited.count < maxFolders, visited.insert(normalizedPath(d.path)).inserted else { continue }
                    queue.append((d.path, item.rel.isEmpty ? d.name : item.rel + "/" + d.name, item.depth + 1))
                }
            }
            if read > maxEntries { break }
        }
        return .success(Listing(root: root, note: nil, files: files))
    }

    /// Lists the subfolders of `folder` (used by the visual WebDAV folder picker); `folder` nil: the config's root.
    static func listDirs(_ cfg: WebDAVConfig, password: String, folder: String? = nil) -> Result<(root: String, dirs: [String]), SourceError> {
        let target = folder.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : normalizedPath($0) } ?? rootPath(cfg)
        switch propfind(cfg, password: password, path: target) {
        case .failure(let e): return .failure(e)
        case .success(let entries):
            let dirs = entries.filter { $0.isDir }
                .map { ($0.path as NSString).lastPathComponent }
                .filter { !$0.hasPrefix(".") }
                .sorted()
            return .success((root: target, dirs: dirs))
        }
    }

    // MARK: Download

    /// Why the last download of a `.part` failed, by part path: a download's code says only that it failed (as the core's
    /// codes do), the words are kept here for the caller of that one file.
    private static var downloadErrors: [String: String] = [:]
    private static let downloadErrorsLock = NSLock()

    private static func setDownloadError(_ text: String, forPart part: String) {
        downloadErrorsLock.lock(); downloadErrors[part] = text; downloadErrorsLock.unlock()
    }

    static func takeDownloadError(forPart part: String) -> String? {
        downloadErrorsLock.lock(); defer { downloadErrorsLock.unlock() }
        return downloadErrors.removeValue(forKey: part)
    }

    private enum DownloadOutcome {
        case done
        case cancelled
        /// the server refused the resume (or answered another range than the one asked): start over, once
        case rangeRefused
        case failed(String)
    }

    /// Copies `remote` (an absolute path on the server) into `part`, continued when it is already there (a `Range` the
    /// server may refuse: the copy then starts over).  Returns the codes the other downloads return: 0, `SFTP.cancelled`,
    /// or an error (`takeDownloadError` has its words).  Blocking: the caller runs it under `CancelFlag.bridgingToCore`,
    /// whose watcher reads the growing `.part`.
    static func download(_ cfg: WebDAVConfig, password: String, remote: String, part: String, cancel: UnsafeMutablePointer<Int32>) -> Int32 {
        if cancel.pointee != 0 { return SFTP.cancelled }
        let fm = FileManager.default
        var existing = SourceStore.liveFileSize(atPath: part)
        var restarted = false
        while true {
            switch downloadOnce(cfg, password: password, remote: remote, part: part, existing: existing, cancel: cancel) {
            case .done: return 0
            case .cancelled: return SFTP.cancelled
            case .rangeRefused where !restarted && existing > 0:
                try? fm.removeItem(atPath: part)
                existing = 0
                restarted = true
            case .rangeRefused:
                let text = String(localized: "réponse illisible du serveur")
                setDownloadError(text, forPart: part)
                return -1
            case .failed(let text):
                setDownloadError(text, forPart: part)
                return -1
            }
        }
    }

    private static func downloadOnce(_ cfg: WebDAVConfig, password: String, remote: String, part: String,
                                     existing: Int64, cancel: UnsafeMutablePointer<Int32>) -> DownloadOutcome {
        guard var req = request(cfg, password: password, path: remote, method: "GET") else {
            return .failed(String(localized: "réponse illisible du serveur"))
        }
        if existing > 0 { req.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range") }
        let fm = FileManager.default
        if !fm.fileExists(atPath: part), !fm.createFile(atPath: part, contents: nil) {
            return .failed(String(localized: "écriture impossible : \((part as NSString).lastPathComponent)"))
        }
        guard let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: part)) else {
            return .failed(String(localized: "écriture impossible : \((part as NSString).lastPathComponent)"))
        }
        var received: Int64 = 0
        var ioError: String?
        var status = 0
        var expected: Int64 = -1
        var append = false
        let session = Session(cfg: cfg)
        session.onResponse = { code, headers in
            status = code
            guard code == 200 || code == 206 else { return false }
            let length = (headers["content-length"] as? String).flatMap { Int64($0) } ?? -1
            if code == 206 {
                // the range answered must start where the part ends; anything else is not this file's continuation
                guard existing > 0, let range = headers["content-range"] as? String, range.hasPrefix("bytes \(existing)-") else { return false }
                append = true
                do { try handle.seekToEnd() } catch { ioError = error.localizedDescription; return false }
                expected = length >= 0 ? existing + length : -1
            } else {
                do { try handle.truncate(atOffset: 0) } catch { ioError = error.localizedDescription; return false }
                expected = length
            }
            return true
        }
        session.onData = { data in
            if cancel.pointee != 0 { return false }
            do { try handle.write(contentsOf: data); received += Int64(data.count) } catch { ioError = error.localizedDescription; return false }
            return true
        }
        let task = session.start(req, requestTimeout: 120, resourceTimeout: 7 * 24 * 3600)
        while session.done.wait(timeout: .now() + 0.25) == .timedOut {
            if cancel.pointee != 0 { task?.cancel() }
        }
        session.invalidate()
        try? handle.close()
        if let ioError { return .failed(ioError) }
        if status == 401 || status == 403 { return .failed(String(localized: "le serveur WebDAV a refusé le mot de passe")) }
        if status == 404 { return .failed(String(localized: "fichier introuvable sur le serveur WebDAV")) }
        if existing > 0, status == 416 { return .rangeRefused }
        if append, status != 206 { return .rangeRefused }
        if status > 0, status != 200, status != 206 { return .failed(String(localized: "le serveur WebDAV a répondu \(status)")) }
        if cancel.pointee != 0 { return .cancelled }
        if let error = session.failure { return .failed(String(localized: "serveur WebDAV injoignable : \(error.localizedDescription)")) }
        let written = (append ? existing : 0) + received
        if expected >= 0, written != expected {
            return .failed(String(localized: "téléchargement incomplet (\(written) sur \(expected) octets)"))
        }
        return .done
    }

    // MARK: Upload

    /// Why the last upload of a local file failed, by local path: as the downloads' words, kept beside the call that
    /// made them (the code says only that it failed).
    private static var uploadErrors: [String: String] = [:]
    private static let uploadErrorsLock = NSLock()

    private static func setUploadError(_ text: String, forLocal local: String) {
        uploadErrorsLock.lock(); uploadErrors[local] = text; uploadErrorsLock.unlock()
    }

    static func takeUploadError(forLocal local: String) -> String? {
        uploadErrorsLock.lock(); defer { uploadErrorsLock.unlock() }
        return uploadErrors.removeValue(forKey: local)
    }

    /// Sends `local` to `remote` (an absolute path on the server) with one PUT streamed from the file, the folders
    /// that hold it made first.  Returns the codes the other transfers return: 0, `SFTP.cancelled`, or an error
    /// (`takeUploadError` has its words).  Blocking: the caller runs it under the same watcher shape as the NAS
    /// upload, which reads `progress` (sent, total) while the call runs.  A cut or cancelled PUT leaves whatever
    /// partial file the server kept under the final name; the next send writes it whole again.
    static func upload(_ cfg: WebDAVConfig, password: String, local: String, remote: String,
                       cancel: UnsafeMutablePointer<Int32>, progress: UnsafeMutablePointer<Int64>?) -> Int32 {
        if cancel.pointee != 0 { return SFTP.cancelled }
        let name = (local as NSString).lastPathComponent
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: local),
              let size = (attrs[.size] as? NSNumber)?.int64Value else {
            setUploadError(String(localized: "lecture impossible : \(name)"), forLocal: local)
            return -1
        }
        if let text = ensureCollections(cfg, password: password, remote: remote, cancel: cancel) {
            if cancel.pointee != 0 { return SFTP.cancelled }
            setUploadError(text, forLocal: local)
            return -1
        }
        if cancel.pointee != 0 { return SFTP.cancelled }
        guard var req = request(cfg, password: password, path: remote, method: "PUT") else {
            setUploadError(String(localized: "réponse illisible du serveur"), forLocal: local)
            return -1
        }
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let session = Session(cfg: cfg)
        session.onProgress = { sent, expected in
            progress?[0] = sent
            progress?[1] = expected >= 0 ? expected : size
        }
        if let progress { progress[0] = 0; progress[1] = size }
        let task = session.startUpload(req, fromFile: URL(fileURLWithPath: local), requestTimeout: 120, resourceTimeout: 7 * 24 * 3600)
        while session.done.wait(timeout: .now() + 0.25) == .timedOut {
            if cancel.pointee != 0 { task?.cancel() }
        }
        session.invalidate()
        if cancel.pointee != 0 { return SFTP.cancelled }
        let status = session.statusCode
        if status == 200 || status == 201 || status == 204 {
            if let progress { progress[0] = size; progress[1] = size }
            return 0
        }
        if status == 401 || status == 403 {
            setUploadError(String(localized: "le serveur WebDAV a refusé le mot de passe"), forLocal: local)
            return -1
        }
        if status == 507 {
            setUploadError(String(localized: "plus de place sur le serveur WebDAV"), forLocal: local)
            return -1
        }
        if status > 0 {
            setUploadError(String(localized: "le serveur WebDAV a répondu \(status)"), forLocal: local)
            return -1
        }
        if let error = session.failure {
            setUploadError(String(localized: "serveur WebDAV injoignable : \(error.localizedDescription)"), forLocal: local)
            return -1
        }
        setUploadError(String(localized: "réponse illisible du serveur"), forLocal: local)
        return -1
    }

    /// Makes the folders that hold `remote`, one MKCOL per segment from the top: a folder already there answers
    /// 405 (some servers 200 or a 301 to its canonical address), which is the answer wanted.  Returns the failure's
    /// words, nil when the way is clear.
    private static func ensureCollections(_ cfg: WebDAVConfig, password: String, remote: String,
                                          cancel: UnsafeMutablePointer<Int32>) -> String? {
        let parent = (remote as NSString).deletingLastPathComponent
        var path = ""
        for segment in parent.split(separator: "/") {
            if cancel.pointee != 0 { return SourceError.cancelledText }
            path += "/" + segment
            if let text = mkcol(cfg, password: password, path: path) { return text }
        }
        return nil
    }

    /// One blocking MKCOL on `path`: nil when the collection is there (made, or already there), else the failure's words.
    private static func mkcol(_ cfg: WebDAVConfig, password: String, path: String) -> String? {
        guard let req = request(cfg, password: password, path: path, method: "MKCOL") else {
            return String(localized: "réponse illisible du serveur")
        }
        let session = Session(cfg: cfg)
        _ = session.start(req, requestTimeout: 60, resourceTimeout: 300)
        _ = session.done.wait()
        session.invalidate()
        let status = session.statusCode
        if status == 200 || status == 201 || status == 204 || status == 301 || status == 405 { return nil }
        if status == 401 || status == 403 { return String(localized: "le serveur WebDAV a refusé le mot de passe") }
        if status == 507 { return String(localized: "plus de place sur le serveur WebDAV") }
        if let error = session.failure { return String(localized: "serveur WebDAV injoignable : \(error.localizedDescription)") }
        if status > 0 { return String(localized: "le serveur WebDAV a répondu \(status)") }
        return String(localized: "réponse illisible du serveur")
    }

    // MARK: PROPFIND

    private struct PropEntry { let path: String; let isDir: Bool; let size: Int64 }

    /// One `PROPFIND` (`Depth: 1`) on `path`: the entries it holds, itself excluded.  Hrefs come back percent-encoded, as
    /// absolute paths or as full URLs: both are normalized to decoded absolute paths before they are compared or kept.
    private static func propfind(_ cfg: WebDAVConfig, password: String, path: String) -> Result<[PropEntry], SourceError> {
        guard var req = request(cfg, password: password, path: path, method: "PROPFIND") else {
            return .failure(SourceError(text: String(localized: "réponse illisible du serveur")))
        }
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"<?xml version="1.0" encoding="utf-8" ?><propfind xmlns="DAV:"><prop><resourcetype/><getcontentlength/></prop></propfind>"#.utf8)
        let session = Session(cfg: cfg)
        var body = Data()
        var overflow = false
        session.onData = { data in
            if body.count + data.count > maxBodyBytes { overflow = true; return false }
            body.append(data)
            return true
        }
        _ = session.start(req, requestTimeout: 60, resourceTimeout: 300)
        _ = session.done.wait()
        session.invalidate()
        let status = session.statusCode
        if status == 401 || status == 403 { return .failure(SourceError(text: String(localized: "le serveur WebDAV a refusé le mot de passe"))) }
        if status == 404 { return .failure(SourceError(text: String(localized: "dossier introuvable sur le serveur WebDAV : \(path)"))) }
        if let error = session.failure { return .failure(SourceError(text: String(localized: "serveur WebDAV injoignable : \(error.localizedDescription)"))) }
        guard status == 207, !overflow else {
            return .failure(SourceError(text: status > 0 ? String(localized: "le serveur WebDAV a répondu \(status)") : String(localized: "réponse illisible du serveur")))
        }
        let parser = MultistatusParser()
        let xml = XMLParser(data: body)
        xml.delegate = parser
        xml.shouldProcessNamespaces = false
        xml.shouldReportNamespacePrefixes = false
        // a valid answer holds at least one response (the folder itself): none at all is not a multistatus
        guard xml.parse(), !parser.entries.isEmpty else {
            return .failure(SourceError(text: String(localized: "réponse illisible du serveur")))
        }
        let selfPath = normalizedPath(path)
        var out: [PropEntry] = []
        for raw in parser.entries {
            guard let p = hrefPath(raw.href, requested: selfPath) else { continue }
            if normalizedPath(p) == selfPath { continue }
            out.append(PropEntry(path: p, isDir: raw.isDir, size: raw.size))
            if out.count > maxEntries { return .failure(SourceError(text: String(localized: "liste trop longue"))) }
        }
        return .success(out)
    }

    /// A response's href as a decoded absolute path: a full URL loses its origin, a relative href is read under the folder asked.
    private static func hrefPath(_ href: String, requested: String) -> String? {
        let h = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return nil }
        var path = h
        if let c = URLComponents(string: h), c.scheme != nil, c.host != nil {
            path = c.percentEncodedPath
        } else if !h.hasPrefix("/") {
            path = (requested == "/" ? "" : requested) + "/" + h
        }
        return path.removingPercentEncoding ?? path
    }

    // MARK: The session

    /// One blocking URLSession run: the trust decision of a self-signed server, the response and the data as they come.
    /// The caller keeps the instance until `done` is signaled; every callback runs on the session's own serial queue.
    private final class Session: NSObject, URLSessionDataDelegate {
        let done = DispatchSemaphore(value: 0)
        private(set) var statusCode = 0
        private(set) var failure: Error?
        /// false: stop the transfer (a refusal, an overflow, a write that failed)
        var onResponse: ((Int, [String: String]) -> Bool)?
        var onData: ((Data) -> Bool)?
        /// an upload's bytes on their way out (sent, expected)
        var onProgress: ((Int64, Int64) -> Void)?
        private let allowInsecure: Bool
        private let expectedHost: String
        private var session: URLSession?

        init(cfg: WebDAVConfig) {
            allowInsecure = cfg.allowInsecure
            expectedHost = URLComponents(string: cfg.server)?.host ?? ""
            super.init()
        }

        private func makeSession(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSession {
            let conf = URLSessionConfiguration.ephemeral
            conf.timeoutIntervalForRequest = requestTimeout
            conf.timeoutIntervalForResource = resourceTimeout
            conf.requestCachePolicy = .reloadIgnoringLocalCacheData
            let s = URLSession(configuration: conf, delegate: self, delegateQueue: nil)
            session = s
            return s
        }

        func start(_ request: URLRequest, requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSessionDataTask? {
            let task = makeSession(requestTimeout: requestTimeout, resourceTimeout: resourceTimeout).dataTask(with: request)
            task.resume()
            return task
        }

        /// An upload streamed from a file: the file is never read into memory, `onProgress` counts its bytes out.
        func startUpload(_ request: URLRequest, fromFile file: URL, requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSessionUploadTask? {
            let task = makeSession(requestTimeout: requestTimeout, resourceTimeout: resourceTimeout).uploadTask(with: request, fromFile: file)
            task.resume()
            return task
        }

        func invalidate() {
            session?.finishTasksAndInvalidate()
            session = nil
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            var headers: [String: String] = [:]
            if let http = response as? HTTPURLResponse {
                statusCode = http.statusCode
                // names lowercased: an HTTP/2 answer spells them so, an HTTP/1.1 one does not
                for (k, v) in http.allHeaderFields { if let k = k as? String, let v = v as? String { headers[k.lowercased()] = v } }
            }
            completionHandler(onResponse?(statusCode, headers) ?? true ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if onData?(data) == false { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            onProgress?(totalBytesSent, totalBytesExpectedToSend)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error, failure == nil { failure = error }
            done.signal()
        }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            // a self-signed certificate is trusted for the configured host only, and only when the user asked for it
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
               allowInsecure, challenge.protectionSpace.host == expectedHost,
               let trust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
            completionHandler(.performDefaultHandling, nil)
        }
    }

    // MARK: The multistatus reading

    /// Reads a `207` body.  Element names are matched by their local part (servers prefix `DAV:` as `d`, `D`, or not at all);
    /// an entry is kept when one of its propstats answered 200, or when no status was said at all, and dropped when the
    /// response itself carries an error status (a child that is not there any more).
    private final class MultistatusParser: NSObject, XMLParserDelegate {
        struct Raw { var href = ""; var isDir = false; var size: Int64 = 0; var sawOK = false; var sawPropStatus = false; var responseFailed = false }
        private(set) var entries: [Raw] = []
        private var current: Raw?
        private var stack: [String] = []
        private var text = ""

        private func local(_ name: String) -> String { name.components(separatedBy: ":").last ?? name }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let name = local(elementName)
            stack.append(name)
            text = ""
            if name == "response" { current = Raw() }
            if name == "collection", stack.contains("resourcetype") { current?.isDir = true }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let name = local(elementName)
            defer {
                if !stack.isEmpty { stack.removeLast() }
                text = ""
            }
            guard var entry = current else { return }
            switch name {
            case "href":
                if entry.href.isEmpty { entry.href = text.trimmingCharacters(in: .whitespacesAndNewlines) }
            case "getcontentlength":
                entry.size = Int64(text.trimmingCharacters(in: .whitespaces)) ?? entry.size
            case "status":
                if stack.contains("propstat") {
                    entry.sawPropStatus = true
                    if text.contains(" 200 ") || text.hasSuffix(" 200") { entry.sawOK = true }
                } else if stack.dropLast().last == "response" {
                    if !(text.contains(" 200 ") || text.hasSuffix(" 200")) { entry.responseFailed = true }
                }
            case "response":
                if !entry.href.isEmpty, !entry.responseFailed, entry.sawOK || !entry.sawPropStatus {
                    entries.append(entry)
                }
                current = nil
                return
            default:
                break
            }
            current = entry
        }
    }
}

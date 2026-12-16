import Foundation
import Network
@preconcurrency import Dispatch

/// The small plain-HTTP server of a tvOS player's RomFS.img import page (`TVRomfsImport`): the TV shows a QR
/// code for `http://<TV LAN IP>:<port>`, the phone opens the page, picks the `RomFS.img` the export left beside
/// its IPA and uploads it as the raw request body, and this server streams the body to a staging file the
/// import model then checks and puts in place.
///
/// It only runs while the import page is on screen, accepts one upload at a time and never buffers a whole
/// upload in memory (an image weighs 10 GB and more).
///
/// I/O and the disk write run OFF the main queue (a dedicated serial queue): the first version ran every
/// connection on the main actor and published progress per 256 KB chunk, so at LAN speed the main thread
/// saturated on synchronous writes + SwiftUI redraws and tvOS killed the player back to the home screen
/// the moment an upload started. State is lock-guarded; every callback is delivered on the main queue,
/// and progress is throttled (4 MB / 0.25 s) so the page redraws a few times a second, not hundreds.
final class TVRomfsDropzoneServer: @unchecked Sendable {
    /// The port shown in the QR code when binding succeeds.
    static let preferredPort: UInt16 = 8090
    private static let maximumHeadSize = 64 * 1024
    private static let headTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])

    /// A listener bound successfully; the value is the actual port.
    var onListening: ((UInt16) -> Void)?
    /// The listener could not start (after the ephemeral-port fallback).
    var onStartFailure: ((String) -> Void)?
    /// The listener is waiting (for example on Local Network access).
    var onWaiting: ((String) -> Void)?
    /// Asked before an upload's body is accepted: the declared size, and the refusal's words to answer with
    /// (nil: accept). A refusal is also reported through `onUploadRejected`.
    var acceptCheck: ((Int64) -> String?)?
    /// An upload passed validation and its first bytes are about to arrive: the declared total.
    var onUploadBegan: ((Int64) -> Void)?
    /// Progress for the in-flight upload: bytes received, total bytes.
    var onUploadProgress: ((Int64, Int64) -> Void)?
    /// The upload body is complete on disk and the 200 response has been sent. Ownership of the staging file
    /// passes to the model.
    /// The upload body is complete: staging file, original file name, and the kind the page selected
    /// ("romfs" for the RomFS page; "save" / "cheat" / "dlc" / "keys" for the late-import page).
    var onUploadFinished: ((URL, String, String) -> Void)?
    /// An upload that had begun ended early (timeout, interruption, disk error).
    var onUploadFailed: ((String) -> Void)?
    /// A request was refused before any transfer began (bad name, bad size, the accept check...).
    var onUploadRejected: ((String) -> Void)?
    /// Supplies the JSON payload for GET /status.
    var statusProvider: (() -> (phase: String, detail: String))?

    private(set) var running = false
    private(set) var port: UInt16?

    private let ioQueue = DispatchQueue(label: "dev.ibuildernx.tvromfs-dropzone", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var generation = UUID()
    private var connections: [UUID: NWConnection] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var uploadInProgress = false
    private var lastProgressBytes: Int64 = 0
    private var lastProgressAt = Date.distantPast

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    /// Callbacks belong to the import model (main actor): always deliver there.
    private func emit(_ body: @escaping () -> Void) { DispatchQueue.main.async(execute: body) }
    /// Where an accepted upload is written, whole: the model owns the name (and the file, once finished).
    private let stagingFile: URL

    /// What this dropzone accepts and what its page says. The default is the RomFS.img page, unchanged.
    struct Config {
        var extensions: Set<String> = ["img"]
        var title = "Send RomFS.img to this Apple TV"
        var blurb = "Choose the RomFS.img file the export left beside its IPA. It uploads over your Wi-Fi, straight into the game on this TV."
        var button = "Choose RomFS.img"
        /// (value, label) choices shown above the drop area; empty: no selector, kind is "romfs".
        var kindOptions: [(String, String)] = []
        var refusedText = "Only the RomFS.img file (.img) is accepted."
    }
    private let config: Config

    init(stagingFile: URL, config: Config = Config()) {
        self.stagingFile = stagingFile
        self.config = config
    }

    func start() {
        let go = locked { () -> Bool in
            guard listener == nil else { return false }
            generation = UUID()
            return true
        }
        guard go else { return }
        startListener(on: NWEndpoint.Port(rawValue: Self.preferredPort)!, isFallback: false)
    }

    func stop() {
        let (old, conns, ts) = locked { () -> (NWListener?, [UUID: NWConnection], [UUID: Task<Void, Never>]) in
            let old = listener
            listener = nil
            generation = UUID()
            running = false
            port = nil
            // The unwinding upload task will not clear this itself: its defer is
            // generation-guarded so it cannot touch a later session's flag.
            uploadInProgress = false
            let conns = connections, ts = tasks
            connections.removeAll()
            return (old, conns, ts)
        }
        old?.cancel()
        for (id, connection) in conns {
            ts[id]?.cancel()
            connection.cancel()
        }
    }

    private func startListener(on endpointPort: NWEndpoint.Port, isFallback: Bool) {
        let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        let listener: NWListener
        do { listener = try NWListener(using: parameters, on: endpointPort) }
        catch {
            if !isFallback {
                startListener(on: .any, isFallback: true)
            } else {
                emit { self.onStartFailure?(error.localizedDescription) }
            }
            return
        }
        locked { self.listener = listener }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            self.ioQueue.async {
                guard self.locked({ self.listener === listener }) else { return }
                switch state {
                case .ready:
                    guard let boundPort = listener.port?.rawValue, boundPort > 0 else {
                        self.stop()
                        self.emit { self.onStartFailure?("The listener did not report a bound port.") }
                        return
                    }
                    self.locked { self.port = boundPort; self.running = true }
                    self.emit { self.onListening?(boundPort) }
                case .waiting(let error):
                    self.locked { self.running = false; self.port = nil }
                    self.emit { self.onWaiting?("Waiting to listen: \(error.localizedDescription) Check Local Network access or reconnect the Apple TV to the network.") }
                case .failed(let error):
                    self.locked { self.listener = nil }
                    listener.cancel()
                    if !isFallback {
                        self.startListener(on: .any, isFallback: true)
                    } else {
                        self.locked { self.running = false; self.port = nil }
                        self.emit { self.onStartFailure?(error.localizedDescription) }
                    }
                case .cancelled:
                    self.locked {
                        if self.listener === listener {
                            self.listener = nil
                            self.running = false
                            self.port = nil
                        }
                    }
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, self.locked({ self.listener === listener }) else { connection.cancel(); return }
            self.accept(connection)
        }
        listener.start(queue: ioQueue)
    }

    private func accept(_ connection: NWConnection) {
        guard locked({ listener != nil }) else { connection.cancel(); return }
        let id = UUID()
        locked { connections[id] = connection }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.locked({ self.connections[id] === connection }) else { return }
            switch state {
            case .failed, .cancelled: self.locked { self.tasks[id] }?.cancel()
            default: break
            }
        }
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                connection.cancel()
                self.locked {
                    self.connections.removeValue(forKey: id)
                    self.tasks.removeValue(forKey: id)
                }
            }
            connection.start(queue: self.ioQueue)
            await self.handle(connection)
        }
        locked { tasks[id] = task }
    }

    // MARK: - HTTP handling

    private func handle(_ connection: NWConnection) async {
        do {
            var buffer = Data()
            var headEnd: Range<Data.Index>?
            while headEnd == nil {
                guard buffer.count <= Self.maximumHeadSize else {
                    await respond(connection, status: 431, reason: "Request Header Fields Too Large",
                            contentType: "text/plain; charset=utf-8", body: Data("Request head too large.".utf8))
                    return
                }
                let chunk = try await readChunk(maximum: 16 * 1024, from: connection)
                buffer.append(chunk)
                headEnd = buffer.range(of: Self.headTerminator)
            }
            guard let headEnd else { return }
            let headData = buffer.subdata(in: 0..<headEnd.lowerBound)
            // Bytes that arrived with the head are already body bytes.
            let bufferedBody = buffer.subdata(in: headEnd.upperBound..<buffer.count)
            guard let headText = String(data: headData, encoding: .utf8) else {
                await respond(connection, status: 400, reason: "Bad Request",
                        contentType: "text/plain; charset=utf-8", body: Data("Malformed request.".utf8))
                return
            }
            let lines = headText.components(separatedBy: "\r\n")
            let requestLine = (lines.first ?? "").split(separator: " ")
            guard requestLine.count >= 2 else {
                await respond(connection, status: 400, reason: "Bad Request",
                        contentType: "text/plain; charset=utf-8", body: Data("Malformed request line.".utf8))
                return
            }
            let method = requestLine[0].uppercased()
            let rawPath = String(requestLine[1])
            let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { headers[name] = value }
            }
            switch (method, path) {
            case ("GET", "/"):
                await respond(connection, status: 200, reason: "OK",
                        contentType: "text/html; charset=utf-8", body: Data(uploadPage.utf8))
            case ("GET", "/status"):
                let status = DispatchQueue.main.sync { statusProvider?() } ?? (phase: "waiting", detail: "")
                let object: [String: String] = ["phase": status.phase, "detail": status.detail]
                let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
                await respond(connection, status: 200, reason: "OK",
                        contentType: "application/json", body: data)
            case ("POST", "/upload"):
                await handleUpload(connection, headers: headers, bufferedBody: bufferedBody)
            case (_, "/"), (_, "/status"), (_, "/upload"):
                await respond(connection, status: 405, reason: "Method Not Allowed",
                        contentType: "text/plain; charset=utf-8", body: Data("Method not allowed.".utf8))
            default:
                await respond(connection, status: 404, reason: "Not Found",
                        contentType: "text/plain; charset=utf-8", body: Data("Not found.".utf8))
            }
        } catch {
            // The connection died or timed out before a full request arrived;
            // there is nothing sensible left to send on it.
        }
    }

    private func handleUpload(_ connection: NWConnection, headers: [String: String], bufferedBody: Data) async {
        if let encoding = headers["transfer-encoding"], encoding.lowercased().contains("chunked") {
            // The upload page never sends chunked; refuse politely instead of guessing a framing.
            await respond(connection, status: 501, reason: "Not Implemented",
                    contentType: "text/plain; charset=utf-8",
                    body: Data("Chunked uploads are not supported. Send the file with a Content-Length.".utf8))
            emit { self.onUploadRejected?("Chunked uploads are not supported.") }
            return
        }
        guard let rawName = headers["x-filename"],
              let decoded = rawName.removingPercentEncoding, !decoded.isEmpty else {
            await respond(connection, status: 400, reason: "Bad Request",
                    contentType: "text/plain; charset=utf-8", body: Data("Missing X-Filename header.".utf8))
            emit { self.onUploadRejected?("The upload had no file name.") }
            return
        }
        let filename = (decoded as NSString).lastPathComponent
        // a save is a .zip or one raw save file of any extension (0.3.42)
        let earlyKind = headers["x-kind"]?.lowercased() ?? "romfs"
        guard earlyKind == "save" || config.extensions.contains((filename as NSString).pathExtension.lowercased()) else {
            await respond(connection, status: 400, reason: "Bad Request",
                    contentType: "text/plain; charset=utf-8", body: Data(config.refusedText.utf8))
            emit { self.onUploadRejected?(self.config.refusedText) }
            return
        }
        let kind = headers["x-kind"]?.lowercased() ?? "romfs"
        guard let lengthText = headers["content-length"], !lengthText.isEmpty,
              lengthText.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let total = Int64(lengthText), total > 0 else {
            await respond(connection, status: 400, reason: "Bad Request",
                    contentType: "text/plain; charset=utf-8",
                    body: Data("A Content-Length header with the file size is required.".utf8))
            emit { self.onUploadRejected?("The upload had no readable file size.") }
            return
        }
        guard locked({ !uploadInProgress }) else {
            await respond(connection, status: 409, reason: "Conflict",
                    contentType: "text/plain; charset=utf-8", body: Data("Another upload is already in progress.".utf8))
            return
        }
        // The accept check reads the model's phase (main actor): ask it there.
        let refusal = DispatchQueue.main.sync { acceptCheck?(total) }
        if let refusal {
            await respond(connection, status: 507, reason: "Insufficient Storage",
                    contentType: "text/plain; charset=utf-8", body: Data(refusal.utf8))
            emit { self.onUploadRejected?(refusal) }
            return
        }
        let uploadGeneration = locked { () -> UUID in
            uploadInProgress = true
            lastProgressBytes = 0
            lastProgressAt = .distantPast
            return generation
        }
        defer { locked { if generation == uploadGeneration { uploadInProgress = false } } }

        let file = stagingFile
        let output: FileHandle
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: file)
            var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
            // tvOS has no iPhone-style data protection; asking for it can fail the create.
            if !DeviceCompat.isTV { attributes[.protectionKey] = FileProtectionType.complete }
            guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: attributes) else {
                throw TVRomfsUploadFailure("Unable to create temporary upload storage.")
            }
            output = try FileHandle(forWritingTo: file)
        } catch {
            try? FileManager.default.removeItem(at: file)
            emit { self.onUploadFailed?(error.localizedDescription) }
            return
        }
        var handedOff = false
        defer { if !handedOff { try? FileManager.default.removeItem(at: file) } }

        emit { self.onUploadBegan?(total) }
        if headers["expect"]?.lowercased() == "100-continue" {
            connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
        }
        var received: Int64 = 0
        var pending = bufferedBody
        do {
            while received < total {
                let data: Data
                if !pending.isEmpty {
                    data = pending
                    pending = Data()
                } else {
                    data = try await readChunk(maximum: Int(min(Int64(1024 * 1024), total - received)), from: connection)
                }
                let slice = data.prefix(Int(total - received))
                try output.write(contentsOf: slice)
                received += Int64(slice.count)
                // Throttled: a few redraws a second, however fast the LAN is.
                let now = Date()
                let due = locked { () -> Bool in
                    if received >= total || received - lastProgressBytes >= 4 * 1024 * 1024
                        || now.timeIntervalSince(lastProgressAt) >= 0.25 {
                        lastProgressBytes = received
                        lastProgressAt = now
                        return true
                    }
                    return false
                }
                if due { let r = received; emit { self.onUploadProgress?(r, total) } }
            }
            try output.close()
        } catch {
            try? output.close()
            emit { self.onUploadFailed?(error.localizedDescription) }
            return
        }
        // The file is complete: answer first, then hand it to the model, which
        // reports the check's result through /status and the TV screen.
        await respond(connection, status: 200, reason: "OK",
            contentType: "text/plain; charset=utf-8", body: Data("Received \(filename).".utf8))
        handedOff = true
        emit { self.onUploadFinished?(file, filename, kind) }
    }

    // MARK: - Responses and reads

    // Responses are awaited, never fire-and-forget: the connection task
    // cancels the connection as soon as handle returns, and a send that has
    // only been enqueued is discarded by that cancel before it flushes (on
    // the TV this once killed every GET / page load, and Safari reported the
    // connection as lost).
    private func respond(_ connection: NWConnection, status: Int, reason: String, contentType: String, body: Data) async {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        var data = Data(head.utf8)
        data.append(body)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var finished = false
            let done = { if !finished { finished = true; continuation.resume() } }
            connection.send(content: data, completion: .contentProcessed { _ in done() })
            ioQueue.asyncAfter(deadline: .now() + 5) { done() }
        }
    }

    private func readChunk(maximum: Int, from connection: NWConnection, timeout interval: TimeInterval = 30) async throws -> Data {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // NWConnection and timers all run on the I/O serial queue.
                var finished = false
                let timeout = DispatchWorkItem {
                    guard !finished else { return }; finished = true
                    continuation.resume(throwing: TVRomfsUploadFailure("Timed out waiting for upload data."))
                    connection.cancel()
                }
                ioQueue.asyncAfter(deadline: .now() + max(0, interval), execute: timeout)
                connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, complete, error in
                    guard !finished else { return }; finished = true; timeout.cancel()
                    if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: TVRomfsUploadFailure(complete ? "The incoming file ended before its declared size." : "The connection was interrupted.")) }
                }
            }
        } onCancel: { connection.cancel() }
    }

    // MARK: - Upload page

    /// One self-contained page: no external resources, raw-body upload with a
    /// progress bar, then it polls /status until the TV reports done or failed.
    /// Every dynamic string spliced into the page is escaped for its context (0.3.47): the late-import
    /// blurb's "<title id>.shaders.tar" was spliced raw, the browser read it as a <title> element and
    /// swallowed the rest of the page — kind selector, upload button and all — as title text.
    private static func htmlEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    /// For a value inside a single-quoted JS string in the page's script.
    private static func jsEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }

    private var uploadPage: String {
        var page = Self.uploadPageTemplate
        page = page.replacingOccurrences(of: "__TITLE__", with: Self.htmlEscaped(config.title))
        page = page.replacingOccurrences(of: "__BLURB__", with: Self.htmlEscaped(config.blurb))
        page = page.replacingOccurrences(of: "__BUTTON__", with: Self.htmlEscaped(config.button))
        page = page.replacingOccurrences(of: "__ACCEPT__", with: Self.htmlEscaped(config.extensions.sorted().map { "." + $0 }.joined(separator: ",")))
        page = page.replacingOccurrences(of: "__EXTS__", with: config.extensions.sorted().map { "'." + Self.jsEscaped($0) + "'" }.joined(separator: ","))
        page = page.replacingOccurrences(of: "__REFUSED__", with: Self.jsEscaped(config.refusedText))
        if config.kindOptions.isEmpty {
            page = page.replacingOccurrences(of: "__KINDROW__", with: "")
        } else {
            let options = config.kindOptions.map {
                "<option value=\"" + Self.htmlEscaped($0.0) + "\">" + Self.htmlEscaped($0.1) + "</option>"
            }.joined()
            page = page.replacingOccurrences(of: "__KINDROW__", with: "<p><select id=\"kind\" style=\"font-size:17px;padding:10px;border-radius:10px;width:100%\">" + options + "</select></p>")
        }
        return page
    }

    private static let uploadPageTemplate = """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>__TITLE__</title>
        <style>
        body { font-family: -apple-system, system-ui, sans-serif; margin: 24px; background: #101014; color: #f2f2f7; }
        h1 { font-size: 22px; }
        p { color: #aeaeb2; line-height: 1.45; }
        #drop { border: 2px dashed #48484a; border-radius: 14px; padding: 28px 18px; text-align: center; margin: 20px 0; }
        #drop.over { border-color: #0a84ff; background: #1c1c22; }
        #name { color: #f2f2f7; word-break: break-all; }
        button { font-size: 17px; padding: 12px 22px; border: 0; border-radius: 10px; background: #0a84ff; color: white; }
        button:disabled { background: #48484a; }
        #barwrap { height: 10px; background: #2c2c2e; border-radius: 5px; overflow: hidden; display: none; }
        #bar { height: 100%; width: 0%; background: #30d158; }
        #status { color: #f2f2f7; margin-top: 16px; }
        input[type=file] { display: none; }
        </style>
        </head>
        <body>
        <h1>__TITLE__</h1>
        __KINDROW__
        <div id="drop">
          <p id="name">No file chosen</p>
          <button id="pick" type="button">__BUTTON__</button>
          <input type="file" id="file" accept="__ACCEPT__">
        </div>
        <div id="barwrap"><div id="bar"></div></div>
        <p id="status">Ready</p>
        <p>__BLURB__</p>
        <script>
        var fileInput = document.getElementById('file');
        var drop = document.getElementById('drop');
        var nameEl = document.getElementById('name');
        var statusEl = document.getElementById('status');
        var barWrap = document.getElementById('barwrap');
        var bar = document.getElementById('bar');
        var pick = document.getElementById('pick');
        var busy = false;
        pick.addEventListener('click', function() { fileInput.click(); });
        var kindSel = document.getElementById('kind');
        if (kindSel) {
          var updAccept = function() { fileInput.accept = kindSel.value === 'save' ? '' : '__ACCEPT__'; };
          kindSel.addEventListener('change', updAccept); updAccept();
        }
        fileInput.addEventListener('change', function() {
          if (fileInput.files.length > 0) { startUpload(fileInput.files[0]); }
        });
        ['dragover', 'dragenter'].forEach(function(eventName) {
          drop.addEventListener(eventName, function(e) { e.preventDefault(); drop.classList.add('over'); });
        });
        ['dragleave', 'drop'].forEach(function(eventName) {
          drop.addEventListener(eventName, function(e) { e.preventDefault(); drop.classList.remove('over'); });
        });
        drop.addEventListener('drop', function(e) {
          if (e.dataTransfer.files.length > 0) { startUpload(e.dataTransfer.files[0]); }
        });
        function startUpload(file) {
          if (busy) { return; }
          var exts = [__EXTS__];
          var kindNow = document.getElementById('kind');
          if (!(kindNow && kindNow.value === 'save') && !exts.some(function(e) { return file.name.toLowerCase().endsWith(e); })) {
            statusEl.textContent = '__REFUSED__';
            return;
          }
          busy = true;
          pick.disabled = true;
          nameEl.textContent = file.name;
          barWrap.style.display = 'block';
          bar.style.width = '0%';
          statusEl.textContent = 'Uploading ' + file.name + '...';
          var xhr = new XMLHttpRequest();
          xhr.open('POST', '/upload');
          xhr.setRequestHeader('X-Filename', encodeURIComponent(file.name));
          var kindEl = document.getElementById('kind');
          xhr.setRequestHeader('X-Kind', kindEl ? kindEl.value : 'romfs');
          xhr.upload.onprogress = function(e) {
            if (e.lengthComputable) {
              var pct = Math.round(e.loaded * 100 / e.total);
              bar.style.width = pct + '%';
              statusEl.textContent = 'Uploading ' + file.name + ' - ' + pct + '%';
            }
          };
          xhr.onload = function() {
            if (xhr.status === 200) {
              bar.style.width = '100%';
              statusEl.textContent = 'Sent. The TV is checking the file...';
              pollStatus();
            } else {
              busy = false;
              pick.disabled = false;
              statusEl.textContent = 'Upload failed: ' + (xhr.responseText || xhr.status);
            }
          };
          xhr.onerror = function() {
            busy = false;
            pick.disabled = false;
            statusEl.textContent = 'Upload failed: the connection was interrupted.';
          };
          xhr.send(file);
        }
        function pollStatus() {
          var timer = setInterval(function() {
            var request = new XMLHttpRequest();
            request.open('GET', '/status');
            request.onload = function() {
              try {
                var state = JSON.parse(request.responseText);
                if (state.detail) { statusEl.textContent = state.detail; }
                if (state.phase === 'done' || state.phase === 'failed') {
                  clearInterval(timer);
                  busy = false;
                  pick.disabled = false;
                }
              } catch (e) { }
            };
            request.send();
          }, 1500);
        }
        </script>
        </body>
        </html>
        """
}

/// A failure of the dropzone's own making, with its words for the log and the status line.
private struct TVRomfsUploadFailure: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

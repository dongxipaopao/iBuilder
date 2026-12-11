import Foundation
import Network
@preconcurrency import Dispatch

/// The small plain-HTTP server of a tvOS player's RomFS.img import page (`TVRomfsImport`): the TV shows a QR
/// code for `http://<TV LAN IP>:<port>`, the phone opens the page, picks the `RomFS.img` the export left beside
/// its IPA and uploads it as the raw request body, and this server streams the body to a staging file the
/// import model then checks and puts in place.
///
/// It only runs while the import page is on screen, accepts one upload at a time and never buffers a whole
/// upload in memory (an image weighs 10 GB and more). All state lives on the main actor and every connection
/// runs on the main queue.
@MainActor
final class TVRomfsDropzoneServer {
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
    var onUploadFinished: ((URL) -> Void)?
    /// An upload that had begun ended early (timeout, interruption, disk error).
    var onUploadFailed: ((String) -> Void)?
    /// A request was refused before any transfer began (bad name, bad size, the accept check...).
    var onUploadRejected: ((String) -> Void)?
    /// Supplies the JSON payload for GET /status.
    var statusProvider: (() -> (phase: String, detail: String))?

    private(set) var running = false
    private(set) var port: UInt16?

    private var listener: NWListener?
    private var generation = UUID()
    private var connections: [UUID: NWConnection] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var uploadInProgress = false
    /// Where an accepted upload is written, whole: the model owns the name (and the file, once finished).
    private let stagingFile: URL

    init(stagingFile: URL) {
        self.stagingFile = stagingFile
    }

    func start() {
        guard listener == nil else { return }
        generation = UUID()
        startListener(on: NWEndpoint.Port(rawValue: Self.preferredPort)!, isFallback: false)
    }

    func stop() {
        let old = listener
        listener = nil
        generation = UUID()
        old?.cancel()
        running = false
        port = nil
        // The unwinding upload task will not clear this itself: its defer is
        // generation-guarded so it cannot touch a later session's flag.
        uploadInProgress = false
        for (id, connection) in connections {
            tasks[id]?.cancel()
            connection.cancel()
        }
        connections.removeAll()
    }

    private func startListener(on endpointPort: NWEndpoint.Port, isFallback: Bool) {
        let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        let listener: NWListener
        do { listener = try NWListener(using: parameters, on: endpointPort) }
        catch {
            if !isFallback {
                startListener(on: .any, isFallback: true)
            } else {
                onStartFailure?(error.localizedDescription)
            }
            return
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            Task { @MainActor in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    guard let boundPort = listener.port?.rawValue, boundPort > 0 else {
                        self.stop()
                        self.onStartFailure?("The listener did not report a bound port.")
                        return
                    }
                    self.port = boundPort
                    self.running = true
                    self.onListening?(boundPort)
                case .waiting(let error):
                    self.running = false
                    self.port = nil
                    self.onWaiting?("Waiting to listen: \(error.localizedDescription) Check Local Network access or reconnect the Apple TV to the network.")
                case .failed(let error):
                    self.listener = nil
                    listener.cancel()
                    if !isFallback {
                        self.startListener(on: .any, isFallback: true)
                    } else {
                        self.running = false
                        self.port = nil
                        self.onStartFailure?(error.localizedDescription)
                    }
                case .cancelled:
                    if self.listener === listener {
                        self.listener = nil
                        self.running = false
                        self.port = nil
                    }
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            Task { @MainActor in
                guard let self, let listener, self.listener === listener else { connection.cancel(); return }
                self.accept(connection)
            }
        }
        listener.start(queue: .main)
    }

    private func accept(_ connection: NWConnection) {
        guard listener != nil else { connection.cancel(); return }
        let id = UUID()
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            Task { @MainActor in
                guard let self, let connection, self.connections[id] === connection else { return }
                switch state {
                case .failed, .cancelled: self.tasks[id]?.cancel()
                default: break
                }
            }
        }
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            defer {
                connection.cancel()
                self.connections.removeValue(forKey: id)
                self.tasks.removeValue(forKey: id)
            }
            connection.start(queue: .main)
            await self.handle(connection)
        }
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
                        contentType: "text/html; charset=utf-8", body: Data(Self.uploadPage.utf8))
            case ("GET", "/status"):
                let status = statusProvider?() ?? (phase: "waiting", detail: "")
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
            onUploadRejected?("Chunked uploads are not supported.")
            return
        }
        guard let rawName = headers["x-filename"],
              let decoded = rawName.removingPercentEncoding, !decoded.isEmpty else {
            await respond(connection, status: 400, reason: "Bad Request",
                    contentType: "text/plain; charset=utf-8", body: Data("Missing X-Filename header.".utf8))
            onUploadRejected?("The upload had no file name.")
            return
        }
        let filename = (decoded as NSString).lastPathComponent
        guard (filename as NSString).pathExtension.lowercased() == "img" else {
            await respond(connection, status: 400, reason: "Bad Request",
                    contentType: "text/plain; charset=utf-8", body: Data("Only the RomFS.img file (.img) is accepted.".utf8))
            onUploadRejected?("Only the RomFS.img file (.img) is accepted.")
            return
        }
        guard let lengthText = headers["content-length"], !lengthText.isEmpty,
              lengthText.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let total = Int64(lengthText), total > 0 else {
            await respond(connection, status: 400, reason: "Bad Request",
                    contentType: "text/plain; charset=utf-8",
                    body: Data("A Content-Length header with the file size is required.".utf8))
            onUploadRejected?("The upload had no readable file size.")
            return
        }
        guard !uploadInProgress else {
            await respond(connection, status: 409, reason: "Conflict",
                    contentType: "text/plain; charset=utf-8", body: Data("Another upload is already in progress.".utf8))
            return
        }
        if let refusal = acceptCheck?(total) {
            await respond(connection, status: 507, reason: "Insufficient Storage",
                    contentType: "text/plain; charset=utf-8", body: Data(refusal.utf8))
            onUploadRejected?(refusal)
            return
        }
        let uploadGeneration = generation
        uploadInProgress = true
        defer { if generation == uploadGeneration { uploadInProgress = false } }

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
            onUploadFailed?(error.localizedDescription)
            return
        }
        var handedOff = false
        defer { if !handedOff { try? FileManager.default.removeItem(at: file) } }

        onUploadBegan?(total)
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
                    data = try await readChunk(maximum: Int(min(Int64(256 * 1024), total - received)), from: connection)
                }
                let slice = data.prefix(Int(total - received))
                try output.write(contentsOf: slice)
                received += Int64(slice.count)
                onUploadProgress?(received, total)
            }
            try output.close()
        } catch {
            try? output.close()
            onUploadFailed?(error.localizedDescription)
            return
        }
        // The file is complete: answer first, then hand it to the model, which
        // reports the check's result through /status and the TV screen.
        await respond(connection, status: 200, reason: "OK",
            contentType: "text/plain; charset=utf-8", body: Data("Received \(filename).".utf8))
        handedOff = true
        onUploadFinished?(file)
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { done() }
        }
    }

    private func readChunk(maximum: Int, from connection: NWConnection, timeout interval: TimeInterval = 30) async throws -> Data {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // NWConnection and timers all run on the main serial queue.
                var finished = false
                let timeout = DispatchWorkItem {
                    guard !finished else { return }; finished = true
                    continuation.resume(throwing: TVRomfsUploadFailure("Timed out waiting for upload data."))
                    connection.cancel()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, interval), execute: timeout)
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
    private static let uploadPage = """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Send RomFS.img</title>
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
        <h1>Send RomFS.img to this Apple TV</h1>
        <p>Choose the RomFS.img file the export left beside its IPA. It uploads over your Wi-Fi, straight into the game on this TV.</p>
        <div id="drop">
          <p id="name">No file chosen</p>
          <button id="pick" type="button">Choose RomFS.img</button>
          <input type="file" id="file" accept=".img">
        </div>
        <div id="barwrap"><div id="bar"></div></div>
        <p id="status">Ready</p>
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
          if (!file.name.toLowerCase().endsWith('.img')) {
            statusEl.textContent = 'Only the RomFS.img file (.img) is accepted.';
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

import Foundation
import Network
import SwiftUI
@preconcurrency import Dispatch

/// « Partager les logs » on a tvOS player: there is no share sheet on a TV and a log zip saved
/// on the TV cannot be read back, so the player serves the zip over the LAN instead — the TV
/// shows a QR code, the phone scans it and downloads `<game> logs.zip` in its browser.
/// The server only runs while this page is on screen, on an ephemeral port, behind a random
/// token in the path. The zip is the usual `DiagnosticLogs` one (scrubbed tails of every log,
/// previous-run verdict, launch-stage history).
@MainActor
final class TVLogShareModel: ObservableObject {
    @Published private(set) var urlString: String?
    @Published private(set) var addressLine: String?
    @Published private(set) var fileLine: String?
    @Published private(set) var downloads = 0
    @Published private(set) var errorText: String?

    private var server: TVLogShareServer?
    private var zipURL: URL?
    private var deleteOnStop = true
    private var active = false

    func start(gameName: String) {
        guard !active else { return }
        active = true
        deleteOnStop = true
        LaunchBreadcrumb.mark("logshare-open")
        Task.detached(priority: .userInitiated) { [weak self] in
            let zip = PlayerLogs.zip(name: gameName)
            await MainActor.run { [weak self] in
                guard let self, self.active else { return }
                guard let zip else {
                    self.errorText = String(localized: "Il n'y a pas encore de log.")
                    return
                }
                self.serve(zip, downloadName: "logs.zip", pageTitle: "游戏日志",
                           buttonText: "下载日志", note: "下载后把这个 zip 发给 Muse 即可。电视上关掉这一页后链接失效。")
            }
        }
    }

    /// Serve an already-written file (a save zip): same QR page, the file
    /// itself stays where it was exported when the page closes.
    func start(file: URL) {
        guard !active else { return }
        active = true
        deleteOnStop = false
        serve(file, downloadName: "save.zip", pageTitle: "游戏存档",
              buttonText: "下载存档", note: "下载后在手机 iBuilder 的游戏页「存档」区点「导入存档」选这个 zip 即可。电视上关掉这一页后链接失效。")
    }

    private func serve(_ zip: URL, downloadName: String, pageTitle: String, buttonText: String, note: String) {
                self.zipURL = zip
                let bytes = (try? FileManager.default.attributesOfItem(atPath: zip.path)[.size] as? NSNumber)??.int64Value ?? 0
                self.fileLine = "\(zip.lastPathComponent) · \(byteText(bytes))"
                guard let ip = TVRomfsImportModel.localIPAddress() else {
                    self.errorText = String(localized: "Aucune adresse réseau : vérifie que la TV est connectée au Wi-Fi ou en Ethernet.")
                    return
                }
                let token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)).lowercased()
                let server = TVLogShareServer(file: zip, token: token, downloadName: downloadName,
                                              pageTitle: pageTitle, buttonText: buttonText, note: note)
                server.onListening = { [weak self] port in
                    guard let self, self.active else { return }
                    self.urlString = "http://\(ip):\(port)/\(token)/"
                    self.addressLine = "\(ip):\(port)"
                    LaunchBreadcrumb.mark("logshare-ready")
                }
                server.onFailure = { [weak self] text in
                    guard let self, self.active else { return }
                    self.errorText = text
                }
                server.onDownload = { [weak self] in
                    guard let self, self.active else { return }
                    self.downloads += 1
                }
                self.server = server
                server.start()
    }

    func stop() {
        active = false
        server?.stop()
        server = nil
        urlString = nil
        addressLine = nil
        if deleteOnStop, let zipURL { try? FileManager.default.removeItem(at: zipURL) }
        zipURL = nil
    }
}

/// The tiny plain-HTTP server behind the QR code: GET /<token>/ is a page with one download
/// button, GET /<token>/logs.zip streams the zip. Everything else is a 404.
final class TVLogShareServer: @unchecked Sendable {
    var onListening: ((UInt16) -> Void)?
    var onFailure: ((String) -> Void)?
    var onDownload: (() -> Void)?

    private let file: URL
    private let token: String
    private let downloadName: String
    private let pageTitle: String
    private let buttonText: String
    private let note: String
    private let ioQueue = DispatchQueue(label: "dev.ibuildernx.tvlog-share", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]

    init(file: URL, token: String, downloadName: String = "logs.zip",
         pageTitle: String = "游戏日志", buttonText: String = "下载日志", note: String = "") {
        self.file = file
        self.token = token
        self.downloadName = downloadName
        self.pageTitle = pageTitle
        self.buttonText = buttonText
        self.note = note
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    private func emit(_ body: @escaping () -> Void) { DispatchQueue.main.async(execute: body) }

    func start() {
        let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        let listener: NWListener
        do { listener = try NWListener(using: parameters, on: .any) }
        catch { emit { self.onFailure?(error.localizedDescription) }; return }
        locked { self.listener = listener }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            self.ioQueue.async {
                guard self.locked({ self.listener === listener }) else { return }
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue, port > 0 else {
                        self.emit { self.onFailure?("The listener did not report a bound port.") }
                        return
                    }
                    self.emit { self.onListening?(port) }
                case .waiting(let error), .failed(let error):
                    self.emit { self.onFailure?("Waiting to listen: \(error.localizedDescription) Check Local Network access or reconnect the Apple TV to the network.") }
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, self.locked({ self.listener === listener }) else { connection.cancel(); return }
            let id = UUID()
            self.locked { self.connections[id] = connection }
            connection.start(queue: self.ioQueue)
            Task { [weak self] in
                guard let self else { connection.cancel(); return }
                await self.handle(connection)
                connection.cancel()
                self.locked { self.connections.removeValue(forKey: id) }
            }
        }
        listener.start(queue: ioQueue)
    }

    func stop() {
        let (old, conns) = locked { () -> (NWListener?, [NWConnection]) in
            let old = listener
            listener = nil
            let conns = Array(connections.values)
            connections.removeAll()
            return (old, conns)
        }
        old?.cancel()
        for connection in conns { connection.cancel() }
    }

    private func handle(_ connection: NWConnection) async {
        var buffer = Data()
        let terminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        while buffer.range(of: terminator) == nil {
            guard buffer.count <= 64 * 1024,
                  let chunk = await readChunk(from: connection), !chunk.isEmpty else { return }
            buffer.append(chunk)
        }
        guard let head = String(data: buffer, encoding: .utf8),
              let line = head.components(separatedBy: "\r\n").first else { return }
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0].uppercased() == "GET" else {
            await respond(connection, status: 405, reason: "Method Not Allowed",
                          contentType: "text/plain; charset=utf-8", body: Data("Method not allowed.".utf8))
            return
        }
        let path = String(parts[1]).split(separator: "?", maxSplits: 1).first.map(String.init) ?? String(parts[1])
        switch path {
        case "/\(token)/", "/\(token)":
            let page = Self.page(fileName: file.lastPathComponent, title: pageTitle,
                                 downloadName: downloadName, buttonText: buttonText, note: note)
            await respond(connection, status: 200, reason: "OK",
                          contentType: "text/html; charset=utf-8", body: Data(page.utf8))
        case "/\(token)/\(downloadName)":
            await sendFile(connection)
        default:
            await respond(connection, status: 404, reason: "Not Found",
                          contentType: "text/plain; charset=utf-8", body: Data("Not found.".utf8))
        }
    }

    private func sendFile(_ connection: NWConnection) async {
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            await respond(connection, status: 404, reason: "Not Found",
                          contentType: "text/plain; charset=utf-8", body: Data("Not found.".utf8))
            return
        }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: 0)
        let name = file.lastPathComponent.replacingOccurrences(of: "\"", with: "")
        var head = "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: application/zip\r\n"
        head += "Content-Length: \(size)\r\n"
        head += "Content-Disposition: attachment; filename=\"\(name)\"\r\n"
        head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        guard await send(connection, Data(head.utf8)) else { return }
        while true {
            let chunk = (try? handle.read(upToCount: 256 * 1024)) ?? nil
            guard let chunk, !chunk.isEmpty else { break }
            guard await send(connection, chunk) else { return }
        }
        emit { self.onDownload?() }
    }

    private func respond(_ connection: NWConnection, status: Int, reason: String, contentType: String, body: Data) async {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        var data = Data(head.utf8)
        data.append(body)
        _ = await send(connection, data)
    }

    /// Awaited sends, never fire-and-forget: the connection is cancelled as soon as handling
    /// returns, and an enqueued-but-unflushed send would be discarded by that cancel.
    private func send(_ connection: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            var finished = false
            let done = { (ok: Bool) in if !finished { finished = true; continuation.resume(returning: ok) } }
            connection.send(content: data, completion: .contentProcessed { error in done(error == nil) })
            ioQueue.asyncAfter(deadline: .now() + 10) { done(false) }
        }
    }

    private func readChunk(from connection: NWConnection) async -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            var finished = false
            let done = { (data: Data?) in if !finished { finished = true; continuation.resume(returning: data) } }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, _, _ in
                done(data)
            }
            ioQueue.asyncAfter(deadline: .now() + 15) { done(nil) }
        }
    }

    /// Every dynamic string spliced into the page is HTML-escaped (0.3.47, same fix as the
    /// QR upload page): the file name carries the game name, and a raw "<...>" in it would be
    /// read as markup and could swallow the download button.
    private static func htmlEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private static func page(fileName: String, title: String, downloadName: String, buttonText: String, note: String) -> String {
        """
        <!DOCTYPE html>
        <html lang="zh">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>下载\(htmlEscaped(title))</title>
        <style>
        body { font-family: -apple-system, system-ui, sans-serif; margin: 32px 24px; background: #101014; color: #f2f2f7; text-align: center; }
        h1 { font-size: 22px; }
        p { color: #aeaeb2; line-height: 1.5; word-break: break-all; }
        a.btn { display: inline-block; margin-top: 18px; font-size: 18px; padding: 14px 28px; border-radius: 12px; background: #0a84ff; color: white; text-decoration: none; }
        </style>
        </head>
        <body>
        <h1>\(htmlEscaped(title))</h1>
        <p>\(htmlEscaped(fileName))</p>
        <a class="btn" href="\(htmlEscaped(downloadName))" download>\(htmlEscaped(buttonText))</a>
        <p>\(htmlEscaped(note))</p>
        </body>
        </html>
        """
    }
}

struct TVLogShareView: View {
    let gameName: String
    let onClose: () -> Void

    @StateObject private var model = TVLogShareModel()
    @State private var qrImage: UIImage?

    var body: some View {
        ZStack {
            Theme.ambient
            VStack(spacing: 22) {
                Label { Text("Partager les logs") } icon: { Image(systemName: "qrcode.viewfinder") }
                    .font(Theme.display(34, .bold))
                    .foregroundStyle(Theme.text)
                Text("用手机扫码下载日志，下载后把 zip 发过来。手机和电视要在同一个 Wi-Fi。")
                    .font(Theme.body(20))
                    .foregroundStyle(Theme.muted)
                    .multilineTextAlignment(.center)
                if let url = model.urlString, let qr = qrImage {
                    Image(uiImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 320, height: 320)
                        .padding(16)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.white))
                    Text(verbatim: url)
                        .font(Theme.body(22, .medium))
                        .foregroundStyle(Theme.accent)
                    if let address = model.addressLine {
                        Text(verbatim: address)
                            .font(.system(size: 20, design: .monospaced))
                            .foregroundStyle(Theme.muted)
                    }
                } else if let error = model.errorText {
                    Text(verbatim: error)
                        .font(Theme.body(20))
                        .foregroundStyle(Theme.error)
                        .multilineTextAlignment(.center)
                } else {
                    Text("正在准备日志…")
                        .font(Theme.body(20))
                        .foregroundStyle(Theme.muted)
                }
                if let fileLine = model.fileLine {
                    Text(verbatim: fileLine)
                        .font(Theme.body(18))
                        .foregroundStyle(Theme.muted)
                }
                if model.downloads > 0 {
                    Text("已下载 \(model.downloads) 次")
                        .font(Theme.body(18, .semibold))
                        .foregroundStyle(Theme.ok)
                }
                Button { onClose() } label: {
                    Text("Fermer")
                        .font(Theme.body(20, .semibold))
                        .padding(.horizontal, 30)
                        .padding(.vertical, 12)
                }
                .tvPlayerButtonStyle()
                .modifier(TVLogShareButtonChrome())
            }
            .padding(48)
            .frame(maxWidth: 1100)
        }
        .onAppear { model.start(gameName: gameName) }
        .onDisappear { model.stop() }
        .onChange(of: model.urlString) { _, newURL in
            qrImage = newURL.flatMap { TVRomfsQRCode.image(for: $0, size: 320) }
        }
    }
}

private struct TVLogShareButtonChrome: ViewModifier {
    @Environment(\.isFocused) private var isFocused
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.raised))
            .foregroundStyle(Theme.text)
    }
}


/// « 分享存档 » on a tvOS player: no share sheet there, and the exported
/// zip's sandbox path is useless to read off the TV -- so the save is
/// served over the LAN behind a QR code, like the logs.
struct TVSaveShareView: View {
    let file: URL
    let onClose: () -> Void

    @StateObject private var model = TVLogShareModel()
    @State private var qrImage: UIImage?

    var body: some View {
        ZStack {
            Theme.ambient
            VStack(spacing: 22) {
                Label { Text(verbatim: "分享存档") } icon: { Image(systemName: "qrcode.viewfinder") }
                    .font(Theme.display(38, .bold))
                    .foregroundStyle(Theme.text)
                Text(verbatim: "用手机扫码下载存档 zip。手机和电视要在同一个 Wi-Fi。")
                    .font(Theme.body(22))
                    .foregroundStyle(Theme.muted)
                    .multilineTextAlignment(.center)
                if let url = model.urlString, let qr = qrImage {
                    Image(uiImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 320, height: 320)
                        .padding(16)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.white))
                    Text(verbatim: url)
                        .font(Theme.body(22, .medium))
                        .foregroundStyle(Theme.accent)
                    if let address = model.addressLine {
                        Text(verbatim: address)
                            .font(.system(size: 20, design: .monospaced))
                            .foregroundStyle(Theme.muted)
                    }
                } else if let error = model.errorText {
                    Text(verbatim: error)
                        .font(Theme.body(22))
                        .foregroundStyle(Theme.error)
                        .multilineTextAlignment(.center)
                } else {
                    Text(verbatim: "正在准备存档…")
                        .font(Theme.body(22))
                        .foregroundStyle(Theme.muted)
                }
                if let fileLine = model.fileLine {
                    Text(verbatim: fileLine)
                        .font(Theme.body(20))
                        .foregroundStyle(Theme.muted)
                }
                if model.downloads > 0 {
                    Text(verbatim: "已下载 \(model.downloads) 次")
                        .font(Theme.body(20, .semibold))
                        .foregroundStyle(Theme.ok)
                }
                Button { onClose() } label: {
                    Text(verbatim: "关闭")
                        .font(Theme.body(22, .semibold))
                        .padding(.horizontal, 34)
                        .padding(.vertical, 14)
                }
                .tvPlayerButtonStyle(cornerRadius: 999)
                .modifier(TVLogShareButtonChrome())
            }
            .padding(48)
            .frame(maxWidth: 1100)
        }
        .onAppear { model.start(file: file) }
        .onDisappear { model.stop() }
        .onChange(of: model.urlString) { _, newURL in
            qrImage = newURL.flatMap { TVRomfsQRCode.image(for: $0, size: 320) }
        }
    }
}

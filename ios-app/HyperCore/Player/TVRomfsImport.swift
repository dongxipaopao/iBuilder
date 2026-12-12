import Foundation
import SwiftUI
import CoreImage

/// The RomFS.img import page of an exported **tvOS** player whose package left the image out (manifest
/// `romfs absent`, the default for a tvOS export since 0.3.0). The TV has no Files picker, so the image comes
/// in over the network instead, through two channels that share one landing path:
///
/// - the phone scans the QR code and uploads the file to the dropzone server (`TVRomfsDropzone`), which only
///   runs while this page is on screen;
/// - or the player downloads it straight from the WebDAV server the user points at.
///
/// Both channels write a temporary file first; the file is checked (`ExportedGame.isValidFullRomfs`, the
/// DMROMFS1 header — the same check the iOS picker import makes) and only then moved to
/// `Documents/extract/RomFS.img`, the exact place the iOS import uses and `ensureRomfsInPlace` looks for, so
/// the boot path needs no change at all.
@MainActor
final class TVRomfsImportModel: ObservableObject {
    enum Phase: Equatable {
        case waiting
        case receiving
        case downloading
        case verifying
        case done
        case failed(String)
    }

    @Published private(set) var phase: Phase = .waiting
    @Published private(set) var received: Int64 = 0
    @Published private(set) var total: Int64 = 0
    /// The URL the QR code encodes; nil until the server is actually listening.
    @Published private(set) var urlString: String?

    /// The size the manifest recorded for the omitted image (0 when the export did not record one).
    let expectedBytes = ExportedGame.omittedRomfsBytes

    private let server = TVRomfsDropzoneServer(stagingFile: TVRomfsImportModel.lanTempURL)
    private var viewActive = false
    private var localIP: String?
    private var webdavCancel: CancelFlag?
    private var webdavTask: Task<Void, Never>?

    /// Where a phone upload lands before its check; the WebDAV download writes its own `.part` beside it.
    private static var lanTempURL: URL { Engine.documents.appendingPathComponent("romfs-import-lan.tmp") }
    private static var webdavPartURL: URL { Engine.documents.appendingPathComponent("romfs-import-webdav.part") }

    /// The WebDAV form's memory: its own UserDefaults keys and its own WebDAVSecrets source, apart from the
    /// library's sources (a player has none).
    static let webdavSourceID = "tv-romfs-import"
    private enum DefaultsKey {
        static let server = "tvRomfsWebDAV.server"
        static let user = "tvRomfsWebDAV.user"
        static let path = "tvRomfsWebDAV.path"
        static let allowInsecure = "tvRomfsWebDAV.allowInsecure"
    }

    var busy: Bool { phase == .receiving || phase == .downloading || phase == .verifying }

    var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }

    var statusText: String {
        switch phase {
        case .waiting: return String(localized: "En attente de l'envoi de RomFS.img…")
        case .receiving: return String(localized: "Réception de RomFS.img…")
        case .downloading: return String(localized: "Téléchargement de RomFS.img…")
        case .verifying: return String(localized: "Vérification de RomFS.img…")
        case .done: return String(localized: "RomFS.img est en place.")
        case .failed(let text): return text
        }
    }

    /// The phase word the phone's page polls for (GET /status).
    private var statusPhaseWord: String {
        switch phase {
        case .waiting: return "waiting"
        case .receiving: return "receiving"
        case .downloading: return "downloading"
        case .verifying: return "verifying"
        case .done: return "done"
        case .failed: return "failed"
        }
    }

    init() {
        server.acceptCheck = { [weak self] size in
            guard let self else { return nil }
            if self.busy || self.phase == .done {
                return String(localized: "Un autre import est déjà en cours.")
            }
            let free = Engine.freeBytes
            if free >= 0, free < size + GameImport.margin {
                return String(localized: "Espace libre insuffisant")
            }
            return nil
        }
        server.onListening = { [weak self] port in
            guard let self, self.viewActive, let ip = self.localIP else { return }
            self.urlString = "http://\(ip):\(port)/"
        }
        server.onWaiting = { [weak self] text in
            guard let self, self.viewActive else { return }
            // Local Network permission / network not ready: say so instead of spinning forever.
            if self.phase == .waiting { self.phase = .failed(text) }
        }
        server.onStartFailure = { [weak self] text in
            guard let self, self.viewActive else { return }
            self.phase = .failed(String(format: String(localized: "Le serveur d'envoi n'a pas pu démarrer : %@"), text))
        }
        server.onUploadBegan = { [weak self] total in
            guard let self, self.viewActive else { return }
            self.total = total
            self.received = 0
            self.phase = .receiving
        }
        server.onUploadProgress = { [weak self] received, total in
            guard let self, self.viewActive, self.phase == .receiving else { return }
            self.received = received
            self.total = total
        }
        server.onUploadFinished = { [weak self] file in
            guard let self, self.viewActive else { return }
            self.install(temp: file)
        }
        server.onUploadFailed = { [weak self] text in
            guard let self, self.viewActive else { return }
            self.phase = .failed(text)
        }
        server.onUploadRejected = { [weak self] text in
            guard let self, self.viewActive else { return }
            if self.phase == .waiting { self.phase = .failed(text) }
        }
        server.statusProvider = { [weak self] in
            guard let self else { return (phase: "waiting", detail: "") }
            return (phase: self.statusPhaseWord, detail: self.statusText)
        }
    }

    func start() {
        viewActive = true
        // The image may already be in place (a previous import, or the package was a full one after all):
        // nothing to import then, the page only offers to play.
        if ExportedGame.ensureRomfsInPlace() {
            phase = .done
            return
        }
        guard phase != .done else { return }
        let ip = Self.localIPAddress()
        guard let ip else {
            phase = .failed(String(localized: "Aucune adresse réseau : vérifie que la TV est connectée au Wi-Fi ou en Ethernet."))
            return
        }
        localIP = ip
        server.start()
    }

    func stop() {
        // Silence the callbacks first: stop() cancels any in-flight upload, and its failure callback must not
        // overwrite the state left below.
        viewActive = false
        server.stop()
        urlString = nil
        webdavCancel?.set()
        webdavCancel = nil
        // A check already handed the file over is not cancelled: it finishes on its own and puts the image in
        // place for the next launch. Anything else leaves no temporary behind.
        if phase != .verifying, phase != .done {
            try? FileManager.default.removeItem(at: Self.lanTempURL)
            if phase == .receiving || phase == .downloading { phase = .waiting }
        }
    }

    // MARK: - Landing: check, then move into place

    /// The one landing path of both channels: check the temporary file, then move it to
    /// `Documents/extract/RomFS.img` — the exact target of the iOS picker import.
    private func install(temp: URL) {
        guard phase == .receiving || phase == .downloading else { return }
        phase = .verifying
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let target = Engine.documents.appendingPathComponent("extract/RomFS.img")
            var failure: String?
            if !ExportedGame.isValidFullRomfs(temp) {
                failure = String(localized: "Ce fichier n'est pas une image RomFS.img valide (DMROMFS1).")
            } else {
                do {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? fm.removeItem(at: target)
                    try? fm.removeItem(at: Engine.documents.appendingPathComponent("extract/RomFS.img.src"))
                    try fm.moveItem(at: temp, to: target)
                    if !ExportedGame.ensureRomfsInPlace() {
                        failure = String(localized: "Ce fichier n'est pas une image RomFS.img valide (DMROMFS1).")
                    }
                } catch {
                    failure = error.localizedDescription
                }
            }
            if failure != nil { try? fm.removeItem(at: temp) }
            let result = failure
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let result { self.phase = .failed(result) } else { self.phase = .done }
            }
        }
    }

    // MARK: - WebDAV channel

    struct WebDAVForm {
        var server = ""
        var user = ""
        var password = ""
        var path = ""
        var allowInsecure = false
    }

    static func rememberedForm() -> WebDAVForm {
        let defaults = UserDefaults.standard
        return WebDAVForm(
            server: defaults.string(forKey: DefaultsKey.server) ?? "",
            user: defaults.string(forKey: DefaultsKey.user) ?? "",
            password: WebDAVSecrets.get(source: webdavSourceID, field: "password") ?? "",
            path: defaults.string(forKey: DefaultsKey.path) ?? "",
            allowInsecure: defaults.bool(forKey: DefaultsKey.allowInsecure))
    }

    func startWebDAV(_ form: WebDAVForm) {
        guard !busy, phase != .done else { return }
        let serverText = form.server.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = form.user.trimmingCharacters(in: .whitespacesAndNewlines)
        let remote = WebDAV.normalizedPath(form.path)
        guard let normalized = WebDAVSetupLogic.normalizedServer(serverText),
              !user.isEmpty, remote != "/" else {
            phase = .failed(String(localized: "Vérifie l'adresse du serveur, l'utilisateur et le chemin du fichier."))
            return
        }
        let cfg = WebDAVConfig(server: normalized, user: user, folder: "", allowInsecure: form.allowInsecure)
        guard cfg.isComplete else {
            phase = .failed(String(localized: "Vérifie l'adresse du serveur, l'utilisateur et le chemin du fichier."))
            return
        }
        if expectedBytes > 0 {
            let free = Engine.freeBytes
            if free >= 0, free < expectedBytes + GameImport.margin {
                phase = .failed(String(localized: "Espace libre insuffisant"))
                return
            }
        }
        // Remember the form for the next launch; the password goes to the keychain, never to UserDefaults.
        let defaults = UserDefaults.standard
        defaults.set(normalized, forKey: DefaultsKey.server)
        defaults.set(user, forKey: DefaultsKey.user)
        defaults.set(remote, forKey: DefaultsKey.path)
        defaults.set(form.allowInsecure, forKey: DefaultsKey.allowInsecure)
        _ = WebDAVSecrets.set(form.password, source: Self.webdavSourceID, field: "password")

        let part = Self.webdavPartURL
        try? FileManager.default.removeItem(at: part)
        let flag = CancelFlag()
        webdavCancel = flag
        total = expectedBytes
        received = 0
        phase = .downloading
        let password = form.password
        webdavTask = Task.detached(priority: .userInitiated) { [weak self] in
            let rc = flag.bridgingToCore(partPath: part.path, total: self?.expectedBytes ?? 0, progress: { done, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.phase == .downloading else { return }
                    self.received = done
                }
            }) { core in
                WebDAV.download(cfg, password: password, remote: remote, part: part.path, cancel: core)
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.webdavTask = nil
                self.webdavCancel = nil
                if rc == 0 {
                    // The page may have been left at the very moment the download finished (stop() reset the
                    // phase): then the part is dropped rather than installed behind the user's back.
                    if self.phase == .downloading { self.install(temp: part) }
                    else { try? FileManager.default.removeItem(at: part) }
                } else if rc == SFTP.cancelled {
                    try? FileManager.default.removeItem(at: part)
                    if self.phase == .downloading { self.phase = .waiting }
                } else {
                    try? FileManager.default.removeItem(at: part)
                    self.phase = .failed(WebDAV.takeDownloadError(forPart: part.path)
                        ?? String(localized: "Téléchargement impossible."))
                }
            }
        }
    }

    func cancelWebDAV() {
        webdavCancel?.set()
    }

    // MARK: - Local address

    /// Also the log-share page's address (`TVLogShare`): one LAN-address helper for both QR pages.
    static func localIPAddress() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var fallback: String?
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            pointer = current.pointee.ifa_next
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            let name = String(cString: current.pointee.ifa_name)
            let ip = String(cString: host)
            if ip.isEmpty || ip == "0.0.0.0" { continue }
            if name == "en0" { return ip }
            if name == "en1", fallback == nil { fallback = ip }
            // Any other private IPv4 (wired/wireless naming differs by model and OS): keep the
            // first as a last resort rather than reporting "no network" on a connected TV.
            if fallback == nil, ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || ip.hasPrefix("172.") {
                fallback = ip
            }
        }
        return fallback
    }
}

/// A QR code for the dropzone's URL, drawn by CoreImage (the app has no QR helper yet).
enum TVRomfsQRCode {
    static func image(for string: String, size: CGFloat) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage, output.extent.width > 0 else { return nil }
        let scale = size / output.extent.width
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

struct TVRomfsImportView: View {
    let game: GameEntry
    let onPlay: () -> Void
    let onClose: () -> Void

    @StateObject private var model = TVRomfsImportModel()
    @State private var form = TVRomfsImportModel.WebDAVForm()
    @State private var qrImage: UIImage?
    @FocusState private var playFocused: Bool

    var body: some View {
        ZStack {
            Theme.ambient
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    header
                    HStack(alignment: .top, spacing: 26) {
                        lanCard
                        webdavCard
                    }
                    statusCard
                }
                .padding(48)
                .frame(maxWidth: 1500, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .onAppear {
            form = TVRomfsImportModel.rememberedForm()
            model.start()
        }
        .onDisappear { model.stop() }
        .onChange(of: model.urlString) { _, newURL in
            qrImage = newURL.flatMap { TVRomfsQRCode.image(for: $0, size: 200) }
        }
        .onChange(of: model.phase) { _, newPhase in
            if newPhase == .done { playFocused = true }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: game.name)
                .font(Theme.display(40))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
            HStack(spacing: 10) {
                Image(systemName: "externaldrive.badge.plus")
                    .foregroundStyle(Theme.accent)
                Text("RomFS.img requis")
                    .font(Theme.body(20, .medium))
                    .foregroundStyle(Theme.text)
                if model.expectedBytes > 0 {
                    Text(verbatim: "· \(byteText(model.expectedBytes))")
                        .font(Theme.body(20))
                        .foregroundStyle(Theme.muted)
                }
            }
        }
    }

    private var lanCard: some View {
        Theme.card(
            VStack(alignment: .leading, spacing: 16) {
                Label { Text("Envoi depuis le téléphone") } icon: {
                    Image(systemName: "qrcode.viewfinder")
                }
                .font(Theme.body(22, .semibold))
                .foregroundStyle(Theme.text)
                if let url = model.urlString, let qr = qrImage {
                    Image(uiImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 200, height: 200)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white))
                    Text(verbatim: url)
                        .font(Theme.body(20, .medium))
                        .foregroundStyle(Theme.accent)
                }
                Text("Scanne ce code avec ton téléphone, puis envoie le fichier depuis la page qui s'ouvre.")
                    .font(Theme.body(17))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        )
        .frame(maxWidth: .infinity)
    }

    private var webdavCard: some View {
        Theme.card(
            VStack(alignment: .leading, spacing: 14) {
                Label { Text("Depuis un serveur WebDAV") } icon: {
                    Image(systemName: "server.rack")
                }
                .font(Theme.body(22, .semibold))
                .foregroundStyle(Theme.text)
                field("Adresse du serveur") {
                    TextField("", text: $form.server)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                field("Utilisateur") {
                    TextField("", text: $form.user)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                field("Mot de passe") {
                    SecureField("", text: $form.password)
                }
                field("Chemin du fichier (ex. /dav/Jeux/RomFS.img)") {
                    TextField("", text: $form.path)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Toggle(isOn: $form.allowInsecure) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Certificat auto-signé")
                            .font(Theme.body(16, .medium))
                            .foregroundStyle(Theme.text)
                        Text("Faire confiance au certificat de ce serveur, même auto-signé.")
                            .font(Theme.body(14))
                            .foregroundStyle(Theme.muted)
                    }
                }
                .tint(Theme.accent)
                if model.phase == .downloading {
                    Button { model.cancelWebDAV() } label: {
                        Text("Annuler")
                            .font(Theme.body(18, .semibold))
                            .padding(.horizontal, 22)
                            .padding(.vertical, 10)
                    }
                    .tvPlayerButtonStyle()
                    .modifier(TVImportButtonChrome(fill: Theme.raised, foreground: Theme.text))
                } else {
                    Button { model.startWebDAV(form) } label: {
                        Text("Télécharger")
                            .font(Theme.body(18, .semibold))
                            .padding(.horizontal, 22)
                            .padding(.vertical, 10)
                    }
                    .tvPlayerButtonStyle()
                    .modifier(TVImportButtonChrome(fill: Theme.deepAccent, foreground: Theme.onAccent))
                    .disabled(model.busy || model.phase == .done)
                }
            }
        )
        .frame(maxWidth: .infinity)
    }

    private var statusCard: some View {
        Theme.card(
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    statusIcon
                    Text(model.statusText)
                        .font(Theme.body(20, .medium))
                        .foregroundStyle(statusColor)
                        .lineLimit(2)
                }
                if model.phase == .receiving || model.phase == .downloading {
                    ProgressBar(value: model.fraction, height: 8)
                    Text(verbatim: model.total > 0
                         ? "\(byteText(model.received)) / \(byteText(model.total))"
                         : byteText(model.received))
                        .font(Theme.body(16))
                        .foregroundStyle(Theme.muted)
                }
                HStack(spacing: 16) {
                    if model.phase == .done {
                        Button { onPlay() } label: {
                            Label { Text("Jouer") } icon: { Image(systemName: "play.fill") }
                                .font(Theme.body(20, .semibold))
                                .padding(.horizontal, 26)
                                .padding(.vertical, 12)
                        }
                        .tvPlayerButtonStyle()
                        .modifier(TVImportButtonChrome(fill: Theme.deepAccent, foreground: Theme.onAccent))
                        .focused($playFocused)
                    }
                    Button { onClose() } label: {
                        Text("Plus tard")
                            .font(Theme.body(20, .medium))
                            .padding(.horizontal, 26)
                            .padding(.vertical, 12)
                    }
                    .tvPlayerButtonStyle()
                    .modifier(TVImportButtonChrome(fill: Theme.raised, foreground: Theme.text))
                }
            }
        )
    }

    private var statusIcon: some View {
        Group {
            switch model.phase {
            case .done:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.ok)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.error)
            case .verifying, .receiving, .downloading:
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Theme.accent)
            case .waiting:
                Image(systemName: "clock").foregroundStyle(Theme.muted)
            }
        }
        .font(.system(size: 24))
    }

    private var statusColor: Color {
        switch model.phase {
        case .done: return Theme.ok
        case .failed: return Theme.error
        default: return Theme.text
        }
    }

    private func field<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(Theme.body(15, .medium))
                .foregroundStyle(Theme.muted)
            content()
                .font(Theme.body(18))
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.raised))
        }
    }
}

/// A button's chrome on the TV page: the `.plain` style draws nothing of its own, so the fill flips to the
/// accent (and the text to its on-accent pair) while the button holds the remote's focus — without it a
/// focused button would be invisible on screen.
private struct TVImportButtonChrome: ViewModifier {
    let fill: Color
    let foreground: Color
    @Environment(\.isFocused) private var isFocused

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isFocused ? Theme.accent : fill)
            )
            .foregroundStyle(isFocused ? Theme.onAccent : foreground)
            .scaleEffect(isFocused ? 1.05 : 1)
            .animation(.easeOut(duration: 0.12), value: isFocused)
    }
}

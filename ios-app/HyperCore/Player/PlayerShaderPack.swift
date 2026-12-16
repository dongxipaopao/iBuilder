import SwiftUI
import UniformTypeIdentifiers

/// The player of an export « sans les shaders » (`ExportedGame.shadersAbsent`): it has no shader library and cannot make one (the IPA carries neither the game's
/// `ExeFS/main` nor the translator), so it asks for the `<id>.shaders.tar` the main app wrote in `Exports/<game>/` (or fiche du jeu › Partager le pack de shaders), copies it into its Documents
/// with a progress bar, unpacks it into its own writable `Documents/shaders/<cache profile>/<id>` (`ExportedGame.installShaderPack`) and only then lets the game start.
/// A tar the person dropped in Documents with the Files app is found too (`ExportedGame.shaderLibrary() == .tarWaiting`).
/// Without a library « Jouer » stays off and this card says why: the game is never booted blind (the core refuses such a boot too, `RC_NO_SHADER_LIBRARY`).
@MainActor
final class PlayerShaderPack: ObservableObject {
    enum Phase: Equatable {
        case idle
        case copying(Double)
        case installing(Double)
        case failed(String)
    }

    @Published private(set) var library: ExportedGame.ShaderLibrary = ExportedGame.shadersAbsent ? ExportedGame.shaderLibrary() : .ready
    @Published private(set) var phase: Phase = .idle

    /// The game may start: its library is there (or this export carries it).
    var ready: Bool { !ExportedGame.shadersAbsent || library == .ready }
    var busy: Bool {
        switch phase {
        case .copying, .installing: return true
        default: return false
        }
    }

    func refresh() {
        guard ExportedGame.shadersAbsent, !busy else { return }
        library = ExportedGame.shaderLibrary()
        if library == .ready { phase = .idle }
    }

    /// The file the person picked (Files, AirDrop): validated by name, copied beside the app's own files under the name the core looks for, then installed.
    func importPack(from url: URL) {
        guard let tid = ExportedGame.titleId, let dest = ExportedGame.packTarURL, !busy else { return }
        let name = url.lastPathComponent
        guard ShaderPackTransfer.isPackFileName(name) else {
            phase = .failed(String(localized: "Import du pack impossible : le nom doit être « <identifiant du titre>.shaders.tar »."))
            return
        }
        guard String(name.prefix(16)).uppercased() == tid.uppercased() else {
            phase = .failed(String(localized: "Ce pack est celui d'un autre jeu : il faut « \(tid.uppercased()).shaders.tar »."))
            return
        }
        // the tar already waiting in Documents (dropped there with Files): unpack it, no copy onto itself
        if url.standardizedFileURL.resolvingSymlinksInPath().path == dest.standardizedFileURL.resolvingSymlinksInPath().path {
            afterCopy(failure: nil)
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { Int64($0) } ?? 0
        // the copy and the unpacked library exist together for a moment: twice the pack, and a margin
        if size > 0, Engine.freeBytes >= 0, Engine.freeBytes < size * 2 + (256 << 20) {
            if scoped { url.stopAccessingSecurityScopedResource() }
            phase = .failed(String(localized: "Place insuffisante : le pack fait \(byteText(size)) et il en faut le double le temps de l'installer (Réglages › Stockage)."))
            return
        }
        phase = .copying(0)
        let part = Engine.documents.appendingPathComponent("\(dest.lastPathComponent).part")
        let poll = pollSize(of: part, total: size) { [weak self] f in self?.phase = .copying(f) }
        Task.detached(priority: .userInitiated) { [weak self] in
            let fm = FileManager.default
            try? fm.removeItem(at: part)
            var failure: String?
            // coordinated: a pack in iCloud Drive or another provider is downloaded first, as for RomFS.img
            var coordErr: NSError?
            var copyErr: Error?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordErr) { readURL in
                do {
                    try fm.copyItem(at: readURL, to: part)
                    try? fm.removeItem(at: dest)
                    try fm.moveItem(at: part, to: dest)
                } catch {
                    copyErr = error
                }
            }
            if let error = copyErr ?? coordErr {
                try? fm.removeItem(at: part)
                failure = String(localized: "Copie du pack impossible : \(error.localizedDescription)")
            }
            if scoped { url.stopAccessingSecurityScopedResource() }
            poll.cancel()
            await self?.afterCopy(failure: failure)
        }
    }

    /// Unpacks the tar waiting in Documents (just copied, or dropped there with Files).
    func installWaiting() {
        guard !busy else { return }
        afterCopy(failure: nil)
    }

    private func afterCopy(failure: String?) {
        if let failure { phase = .failed(failure); return }
        let tar = ExportedGame.packTarURL
        let total = (tar.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }).flatMap { Int64($0) } ?? 0
        phase = .installing(0)
        // `install_shader_packs` unpacks into `<id>.part` beside the final folder: its growth is the progress
        let part = Engine.documents.appendingPathComponent("shaders/\(ExportedGame.cacheProfile)/\(ExportedGame.titleId?.uppercased() ?? "").part", isDirectory: true)
        let poll = pollSize(of: part, total: total) { [weak self] f in self?.phase = .installing(f) }
        Task.detached(priority: .userInitiated) { [weak self] in
            let why = ExportedGame.installShaderPack()
            poll.cancel()
            await MainActor.run {
                guard let self else { return }
                self.library = ExportedGame.shaderLibrary()
                self.phase = why.map { Phase.failed($0) } ?? .idle
                if why == nil, self.library != .ready {
                    self.phase = .failed(String(localized: "Le pack de shaders est installé mais ce jeu n'y trouve pas sa bibliothèque : refais le pack avec la même version d'iBuilderNX."))
                }
            }
        }
    }

    /// Reports `size(of url) / total` twice a second until cancelled (a file, or a folder being filled).
    private func pollSize(of url: URL, total: Int64, _ report: @escaping @MainActor (Double) -> Void) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { break }
                let have = Storage.sizeOffMain(url)
                let f = total > 0 ? min(0.99, Double(have) / Double(total)) : 0
                await MainActor.run { report(f) }
            }
        }
    }
}

/// The card of `PlayerHome` that asks for the pack. Shown while the export has no library, with an always-visible progress bar.
struct PlayerShaderCard: View {
    @ObservedObject var pack: PlayerShaderPack
    /// tvOS only: opens the QR upload page (`TVLateImportView` on its shader kind). A TV has no Files
    /// picker (`SafeFileImporter` is a no-op there), so the import button must never just set `picking`.
    var onTVImport: (() -> Void)? = nil
    @State private var picking = false
    @State private var importError: String?
    @Environment(\.gameAccent) private var gameAccent

    private var barFraction: Double {
        switch pack.phase {
        case .copying(let f): return max(0.03, min(1, f))
        case .installing(let f): return max(0.03, min(1, f))
        case .failed: return 0
        case .idle: return pack.library == .tarWaiting ? 0.5 : 0.04
        }
    }

    private var statusText: String {
        switch pack.phase {
        case .copying(let f): return String(localized: "Copie du pack… \(Int(f * 100)) %")
        case .installing(let f): return String(localized: "Installation des shaders… \(Int(f * 100)) %")
        case .failed: return String(localized: "Import à vérifier")
        case .idle:
            return pack.library == .tarWaiting
                ? String(localized: "Pack prêt à être installé")
                : String(localized: "En attente du pack .shaders.tar")
        }
    }

    private var pctText: String {
        switch pack.phase {
        case .copying(let f), .installing(let f): return "\(Int(f * 100)) %"
        default: return pack.library == .tarWaiting ? "50 %" : "0 %"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Theme.warn)
                Text("Préparation des shaders requise")
                    .font(Theme.display(15, .bold))
                    .foregroundStyle(Theme.text)
                Spacer()
                InfoHintButton(
                    title: "Pack de shaders requis",
                    message: what + "\n\n" + how
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(statusText)
                        .font(Theme.body(12, .semibold))
                        .foregroundStyle(pack.busy ? gameAccent : Theme.warn)
                    Spacer()
                    Text(pctText)
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(Theme.text)
                }
                ProgressBar(value: barFraction, height: 7, tint: gameAccent)
            }

            if case .failed(let why) = pack.phase {
                Text(why)
                    .font(Theme.body(12, .medium))
                    .foregroundStyle(Theme.error)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let importError {
                Text(importError)
                    .font(Theme.body(12, .medium))
                    .foregroundStyle(Theme.error)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !pack.busy {
                buttons
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Theme.surface.opacity(0.65)))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.warn.opacity(0.45), lineWidth: 1))
        )
        .safeFileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url):
                importError = nil
                pack.importPack(from: url)
            case .failure(let err):
                let nsErr = err as NSError
                if nsErr.domain != NSCocoaErrorDomain || nsErr.code != NSUserCancelledError {
                    importError = err.localizedDescription
                }
            }
        }
        .accessibilityIdentifier("player-shader-card")
    }

    private var buttons: some View {
        VStack(alignment: .leading, spacing: 8) {
            if pack.library == .tarWaiting {
                CapsuleButton(title: "Installer le pack", symbol: "arrow.down.doc", height: 42, font: 14) {
                    pack.installWaiting()
                }
                .accessibilityIdentifier("player-shader-install")
            }
            CapsuleButton(
                title: ExportedGame.isTVPlayer ? Text(verbatim: "扫码导入着色器包…") : Text("Importer le pack de shaders…"),
                symbol: "square.and.arrow.down",
                kind: pack.library == .tarWaiting ? .secondary : .primary,
                height: 42,
                font: 14
            ) {
                if ExportedGame.isTVPlayer, let onTVImport { onTVImport() }
                else { picking = true }
            }
            .accessibilityIdentifier("player-shader-import")
        }
    }

    /// Two whole sentences, two keys per case (docs/LOCALIZATION.md: never glue fragments).
    private var what: String {
        let size = ExportedGame.omittedShaderBytes
        let count = ExportedGame.shaderCount
        if size > 0, count > 0 {
            return String(localized: "Sans sa bibliothèque de shaders (environ \(byteText(size)), \(count) shaders), ce jeu ne dessinerait rien : il ne démarre donc pas.")
        } else if size > 0 {
            return String(localized: "Sans sa bibliothèque de shaders (environ \(byteText(size))), ce jeu ne dessinerait rien : il ne démarre donc pas.")
        }
        return String(localized: "Sans sa bibliothèque de shaders, ce jeu ne dessinerait rien : il ne démarre donc pas.")
    }

    private var how: String {
        let id = ExportedGame.titleId?.uppercased() ?? ""
        if ExportedGame.isTVPlayer {
            return pack.library == .tarWaiting
                ? "着色器包 «\(id).shaders.tar» 已在电视里：点安装即可。"
                : "电视没有文件选择器：点「扫码导入着色器包」，用手机扫码，把手机 iBuilderNX 的 Exports 文件夹里的 «\(id).shaders.tar» 上传到电视，电视会自动安装。"
        }
        return pack.library == .tarWaiting
            ? String(localized: "Le pack « \(id).shaders.tar » est dans cette app : installe-le.")
            : String(localized: "Cette app ne peut pas les traduire elle-même. Le fichier « \(id).shaders.tar » est dans iBuilderNX : Fichiers › Sur mon \(DeviceCompat.deviceWord) › iBuilderNX › Exports › \(ExportedGame.companionFolder ?? id). Importe-le ici, ou dépose-le dans Fichiers › Sur mon \(DeviceCompat.deviceWord) › cette app.")
    }

    private func pill(_ title: LocalizedStringKey, _ symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(Theme.body(13, .semibold))
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Capsule().fill(Theme.panel))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.09)))
            .foregroundStyle(Theme.text)
    }
}

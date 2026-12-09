import SwiftUI

/// The folder an upload was last sent to on a WebDAV source, remembered per source on this device.  A preference
/// of the sending, not a setting of the source: the config's `folder` stays the folder its games are listed from.
enum WebDAVUploadMemory {
    private static func key(_ sourceId: String) -> String { "webdav.lastUploadFolder.\(sourceId)" }

    static func lastFolder(sourceId: String) -> String? {
        let v = UserDefaults.standard.string(forKey: key(sourceId))
        return v?.isEmpty == false ? v : nil
    }

    static func remember(_ folder: String, sourceId: String) {
        UserDefaults.standard.set(folder, forKey: key(sourceId))
    }
}

/// « Dossier de destination »: the folder browser shown when a file is about to be sent to a WebDAV source — the
/// browse step of the WebDAV setup sheet, opened on the folder the last send to this source used (the source's own
/// folder the first time).  Nothing is sent from here: confirming hands the chosen folder to the caller, which
/// starts the upload, and the choice is remembered at that moment (never for a folder only browsed past).  A
/// folder that cannot be listed says why here, in the setup sheet's words, and the sheet is simply closed.
struct WebDAVFolderPicker: View {
    let source: GameSource
    /// the folder the user confirmed (an absolute path on the server)
    var onChoose: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var currentPath = ""
    @State private var dirs: [String] = []
    @State private var busy = false
    @State private var message: (text: String, ok: Bool)?
    @State private var opened = false

    private var cfg: WebDAVConfig? { source.webdav }
    private var shownPath: String { currentPath.isEmpty ? "/" : currentPath }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Dossier de destination")
                        .font(Theme.display(22, .bold))
                        .foregroundStyle(Theme.text)
                    Spacer()
                    RoundIconButton(symbol: "xmark", size: 40, label: "Fermer") { dismiss() }
                }

                card {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.name)
                                .font(Theme.body(13, .semibold))
                                .foregroundStyle(Theme.text)
                            Text(shownPath)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Theme.accent)
                                .lineLimit(2)
                        }
                        Spacer()
                        if busy { ProgressView().tint(Theme.accent) }
                    }

                    Divider().overlay(Theme.line)

                    if currentPath != "/" && !currentPath.isEmpty {
                        Button {
                            let parent = (currentPath as NSString).deletingLastPathComponent
                            browse(path: parent.isEmpty ? "/" : parent)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "arrow.up.left.square")
                                    .foregroundStyle(Theme.muted)
                                Text("Dossier parent (..)")
                                    .font(Theme.body(14, .medium))
                                    .foregroundStyle(Theme.text)
                                Spacer()
                            }
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                    }

                    if dirs.isEmpty && !busy {
                        Text("Aucun sous-dossier ici.")
                            .font(Theme.body(12))
                            .foregroundStyle(Theme.dim)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(dirs, id: \.self) { dir in
                            Button {
                                let next = currentPath.hasSuffix("/") ? "\(currentPath)\(dir)" : "\(currentPath)/\(dir)"
                                browse(path: next)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(Theme.accent)
                                    Text(verbatim: dir)
                                        .font(Theme.body(14))
                                        .foregroundStyle(Theme.text)
                                        .lineLimit(1)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(Theme.dim)
                                }
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(busy)
                        }
                    }
                }

                if let message {
                    Text(message.text)
                        .font(Theme.body(13))
                        .foregroundStyle(message.ok ? Theme.ok : Theme.error)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("webdav-upload-message")
                }

                CapsuleButton(
                    title: Text(String(localized: "Envoyer dans \(shownPath)")),
                    symbol: "icloud.and.arrow.up",
                    height: 52,
                    font: 15,
                    enabled: !busy && !currentPath.isEmpty
                ) {
                    WebDAVUploadMemory.remember(currentPath, sourceId: source.id)
                    onChoose(currentPath)
                    dismiss()
                }
                .accessibilityIdentifier("webdav-upload-choose")
            }
            .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 30)
        }
        .background(Theme.sheet.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            guard !opened else { return }
            opened = true
            browse(path: WebDAVUploadMemory.lastFolder(sourceId: source.id) ?? cfg.map { WebDAV.rootPath($0) } ?? "/")
        }
    }

    // MARK: Pieces

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12) { content() }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.surface))
    }

    // MARK: Actions

    /// Lists `path` on the server.  A failure is said here and nothing moves (on the first listing, the path aimed
    /// at is still shown, so the parent row offers a way back up); no folder is ever chosen on a failure.
    private func browse(path: String) {
        guard let cfg else {
            currentPath = WebDAV.normalizedPath(path)
            message = (String(localized: "réglages du serveur WebDAV perdus : retire cette source et ajoute-la à nouveau"), false)
            return
        }
        guard let pw = WebDAVSecrets.get(source: source.id, field: "password") else {
            currentPath = WebDAV.normalizedPath(path)
            message = (String(localized: "le mot de passe n'est plus dans le Trousseau"), false)
            return
        }
        busy = true
        message = nil
        Task.detached {
            let r = WebDAV.listDirs(cfg, password: pw, folder: path)
            await MainActor.run {
                busy = false
                switch r {
                case .success(let res):
                    currentPath = res.root
                    dirs = res.dirs
                case .failure(let e):
                    if currentPath.isEmpty { currentPath = WebDAV.normalizedPath(path) }
                    message = (e.text, false)
                }
            }
        }
    }
}

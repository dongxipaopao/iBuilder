import SwiftUI

/// « Ajouter un serveur WebDAV » (and « Modifier » for one already added): the address, the user and the password first,
/// then the folder that holds the games, browsed on the server itself — the NAS sheet's two steps, with a connection
/// test instead of a server key to pin.  No download and no transfer happen here: the sheet only writes a
/// `WebDAVConfig` and its password (Keychain).
struct WebDAVSetupSheet: View {
    /// the source being edited, nil for a new one
    var editing: GameSource?
    @EnvironmentObject private var sources: SourceStore
    @Environment(\.dismiss) private var dismiss

    enum Step {
        case credentials
        case browse
    }

    @State private var step: Step = .credentials
    @State private var name = ""
    @State private var server = ""
    @State private var user = ""
    @State private var password = ""
    @State private var allowInsecure = false
    @State private var folder = ""
    @State private var busy = false
    @State private var message: (text: String, ok: Bool)?

    @State private var currentPath = ""
    @State private var dirs: [String] = []
    @State private var manualPath = false

    /// the record the fields describe; nil while the address is not a complete http(s) one
    private var config: WebDAVConfig? {
        guard let normalized = WebDAVSetupLogic.normalizedServer(server) else { return nil }
        let cfg = WebDAVConfig(server: normalized, user: user.trimmingCharacters(in: .whitespaces),
                               folder: folder.trimmingCharacters(in: .whitespaces), allowInsecure: allowInsecure)
        return cfg.isComplete ? cfg : nil
    }
    private var hasStoredPassword: Bool {
        guard let e = editing else { return false }
        return WebDAVSecrets.hasSecret(source: e.id)
    }
    /// The password the calls run with: the field's, or the stored one when the field is empty.
    private var effectivePassword: String? {
        if !password.isEmpty { return password }
        guard let e = editing else { return nil }
        return WebDAVSecrets.get(source: e.id, field: "password")
    }
    private var canConnect: Bool { !busy && config != nil && effectivePassword != nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(editing == nil ? "Ajouter un serveur WebDAV" : "Modifier le serveur WebDAV")
                        .font(Theme.display(22, .bold))
                        .foregroundStyle(Theme.text)
                    InfoHintButton(
                        title: "WebDAV",
                        message: "Un serveur WebDAV (la fonction WebDAV d'une NAS, Nextcloud, un partage Apache ou nginx). Le mot de passe reste uniquement dans le Trousseau de cet \(DeviceCompat.deviceWord)."
                    )
                    Spacer()
                    RoundIconButton(symbol: "xmark", size: 40, label: "Fermer") { dismiss() }
                }

                if step == .credentials {
                    credentialsView
                } else {
                    browseView
                }

                if let message {
                    Text(message.text)
                        .font(Theme.body(13))
                        .foregroundStyle(message.ok ? Theme.ok : Theme.error)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("webdav-message")
                }
            }
            .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 30)
        }
        .background(Theme.sheet.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear(perform: load)
    }

    @ViewBuilder
    private var credentialsView: some View {
        card {
            field("Nom (facultatif)", text: $name, id: "webdav-name")
            field("Adresse du serveur", text: $server, id: "webdav-server", keyboard: .URL)
            field("Utilisateur", text: $user, id: "webdav-user")
            SecureField(hasStoredPassword ? "Mot de passe (enregistré : laisser vide pour le garder)" : "Mot de passe", text: $password)
                .textFieldStyle(.plain)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.ground))
                .foregroundStyle(Theme.text)
                .accessibilityIdentifier("webdav-password")
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Certificat auto-signé").font(Theme.body(14, .medium)).foregroundStyle(Theme.text)
                    Text("Faire confiance au certificat de ce serveur, même auto-signé.")
                        .font(Theme.body(12)).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Toggle("", isOn: $allowInsecure).labelsHidden().tint(Theme.accent)
                    .accessibilityIdentifier("webdav-insecure")
            }
            if let cfg = config, !cfg.isHTTPS {
                Text("Connexion non chiffrée (http) : le mot de passe circule en clair sur le réseau local.")
                    .font(Theme.body(12)).foregroundStyle(Theme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        CapsuleButton(
            title: busy ? "Connexion…" : "Tester la connexion",
            symbol: "checkmark.circle",
            kind: .secondary,
            height: 48,
            font: 15,
            enabled: canConnect
        ) {
            test()
        }
        .accessibilityIdentifier("webdav-test")

        CapsuleButton(
            title: busy ? "Connexion…" : "Se connecter",
            symbol: "arrow.right.circle.fill",
            height: 52,
            enabled: canConnect
        ) {
            connectAndBrowse(path: folder)
        }
        .accessibilityIdentifier("webdav-connect")

        if editing != nil {
            CapsuleButton(
                title: "Enregistrer sans parcourir",
                symbol: "checkmark",
                kind: .secondary,
                height: 44,
                font: 14,
                enabled: config != nil && !busy
            ) {
                save()
            }
            .accessibilityIdentifier("webdav-save")
        }
    }

    @ViewBuilder
    private var browseView: some View {
        card {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(config?.label ?? "")
                        .font(Theme.body(13, .semibold))
                        .foregroundStyle(Theme.text)
                    Text(currentPath.isEmpty ? "/" : currentPath)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Theme.accent)
                        .lineLimit(2)
                }
                Spacer()
                if busy {
                    ProgressView().tint(Theme.accent)
                } else {
                    Button { manualPath.toggle() } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.muted)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(Theme.ground))
                    }
                    .buttonStyle(.plain)
                }
            }

            if manualPath {
                HStack(spacing: 8) {
                    field("Chemin (ex. /dav/Jeux)", text: $folder, id: "webdav-folder")
                    Button("Aller") { connectAndBrowse(path: folder) }
                        .font(Theme.display(13, .bold))
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 12).frame(height: 40)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.accent))
                        .buttonStyle(.plain)
                }
            }

            Divider().overlay(Theme.line)

            if currentPath != "/" && !currentPath.isEmpty {
                Button {
                    let parent = (currentPath as NSString).deletingLastPathComponent
                    connectAndBrowse(path: parent.isEmpty ? "/" : parent)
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
                        connectAndBrowse(path: next)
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

        HStack(spacing: 10) {
            CapsuleButton(title: "Retour", symbol: "chevron.left", kind: .secondary, height: 50, font: 15, expand: false) {
                step = .credentials
                message = nil
            }
            CapsuleButton(title: "Choisir ce dossier", symbol: "checkmark", height: 50, enabled: !busy) {
                folder = currentPath
                save()
            }
            .accessibilityIdentifier("webdav-save")
        }
    }

    // MARK: Pieces

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12) { content() }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.surface))
    }

    private func field(_ title: LocalizedStringKey, text: Binding<String>, id: String, keyboard: UIKeyboardType = .default) -> some View {
        TextField(title, text: text).keyboardType(keyboard).textInputAutocapitalization(.never).autocorrectionDisabled()
            .padding(12).background(RoundedRectangle(cornerRadius: 10).fill(Theme.ground)).foregroundStyle(Theme.text)
            .accessibilityIdentifier(id)
    }

    // MARK: Actions

    private func load() {
        guard let e = editing, let c = e.webdav else { return }
        name = e.name; server = c.server; user = c.user; folder = c.folder; allowInsecure = c.allowInsecure
    }

    /// Lists the games folder and says how many games it holds, without leaving the form.
    private func test() {
        guard let cfg = config, let pw = effectivePassword else { return }
        busy = true
        message = nil
        Task.detached {
            let r = WebDAV.list(cfg, password: pw)
            await MainActor.run {
                busy = false
                switch r {
                case .success(let listing):
                    message = (listing.files.count == 1
                        ? String(localized: "1 jeu trouvé sur le serveur")
                        : String(localized: "\(listing.files.count) jeux trouvés sur le serveur"), true)
                case .failure(let e):
                    message = (e.text, false)
                }
            }
        }
    }

    private func connectAndBrowse(path: String) {
        guard let cfg = config, let pw = effectivePassword else { return }
        busy = true
        message = nil
        Task.detached {
            let r = WebDAV.listDirs(cfg, password: pw, folder: path)
            await MainActor.run {
                busy = false
                switch r {
                case .success(let res):
                    currentPath = res.root
                    folder = res.root
                    dirs = res.dirs
                    step = .browse
                case .failure(let e):
                    message = (e.text, false)
                }
            }
        }
    }

    private func save() {
        guard let cfg = config else { return }
        if let e = editing { sources.updateWebDAV(e.id, cfg, password: password, name: name.trimmingCharacters(in: .whitespaces)) }
        else { sources.addWebDAV(cfg, password: password, name: name.trimmingCharacters(in: .whitespaces)) }
        password = ""
        dismiss()
    }
}

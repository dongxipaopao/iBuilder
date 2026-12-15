import SwiftUI
import UniformTypeIdentifiers

/// The three panels of the player screen.  One game's: nothing here lists, imports or builds anything.

// MARK: - Sauvegardes

/// Backup (« Faire une copie »), restore (asks first, keeps the current state as « avant-restauration »), export (the share sheet).
struct PlayerSavesSheet: View {
    let game: GameEntry?
    /// TV only: no file picker there, so « 上传封面 » opens the QR import page instead.
    var onUploadCover: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var snaps: [Saves.Snapshot] = []
    @State private var message = ""
    @State private var restoring: Saves.Snapshot?
    @State private var shareURL: URL?
    @State private var pickingCover = false

    private var id: String { game?.id ?? "" }

    var body: some View {
        let palette = game.map { CoverPalette.forItem(name: $0.name, iconData: $0.icon) } ?? .defaultFallback
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Sauvegardes").font(Theme.display(TVLayout.size(24, tv: 42), .bold)).foregroundStyle(Theme.text)
                    Spacer()
                    Button("Fermer") { dismiss() }.font(Theme.body(TVLayout.size(17, tv: 24), .semibold)).foregroundStyle(palette.bright).tvPlayerButtonStyle()
                }
                Text("Ta progression reste sur cet \(DeviceCompat.deviceWord). Au lancement d'une partie, une copie se fait aussi toute seule si la sauvegarde a changé ; les 5 dernières copies auto sont gardées.")
                    .font(Theme.body(12)).foregroundStyle(Theme.muted)
                HStack(spacing: 10) {
                    CapsuleButton(title: "Faire une copie", symbol: "plus.square.on.square", kind: .secondary, height: TVLayout.size(46, tv: 70), font: TVLayout.size(14, tv: 21)) {
                        message = Saves.snapshot(titleID: id, origin: .manuelle) != nil ? String(localized: "Copie faite.") : String(localized: "Aucune sauvegarde à copier pour l'instant.")
                        reload()
                    }.accessibilityIdentifier("player-saves-copy")
                    CapsuleButton(title: "Partager la sauvegarde", symbol: "square.and.arrow.up", kind: .secondary, height: TVLayout.size(46, tv: 70), font: TVLayout.size(14, tv: 21)) {
                        if let s = Saves.snapshot(titleID: id, origin: .manuelle) {
                            let r = Saves.exportArchive(s, gameName: game?.name)
                            if let u = r.url { shareURL = u; message = "" } else { message = r.message }
                        } else {
                            message = String(localized: "Aucune sauvegarde à partager pour l'instant.")
                        }
                        reload()
                    }.accessibilityIdentifier("player-saves-share")
                    CapsuleButton(title: "上传封面", symbol: "photo", kind: .secondary, height: TVLayout.size(46, tv: 70), font: TVLayout.size(14, tv: 21)) {
                        if let onUploadCover { onUploadCover() } else { pickingCover = true }
                    }.accessibilityIdentifier("player-saves-cover")
                }
                CoverLibraryStrip(titleID: id) { message = "封面已更换，返回主页即显示。" }
                Text(verbatim: "封面上传后返回主页即显示；电视桌面图标 / TopShelf 在安装包里，要换需手机换封面后重新导出覆盖安装（存档保留）。")
                    .font(Theme.body(TVLayout.size(12, tv: 18))).foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if !message.isEmpty { Text(message).font(Theme.body(12)).foregroundStyle(Theme.muted) }
                if snaps.isEmpty {
                    Text("Aucune copie.").font(Theme.body(13)).foregroundStyle(Theme.dim).padding(.top, 8)
                } else {
                    GroupCard {
                        ForEach(Array(snaps.enumerated()), id: \.element.id) { i, s in
                            if i > 0 { Hairline() }
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(Saves.humanStamp.string(from: s.date)).font(Theme.body(14)).foregroundStyle(Theme.text)
                                    Text(verbatim: "\(s.origin.label) · \(byteText(s.bytes))").font(Theme.body(11)).foregroundStyle(Theme.muted)
                                }
                                Spacer()
                                Button("Restaurer") { restoring = s }.font(Theme.body(13, .semibold)).foregroundStyle(palette.bright)
                                Button {
                                    let r = Saves.exportArchive(s, gameName: game?.name)
                                    if let u = r.url { shareURL = u; message = "" } else { message = r.message }
                                } label: {
                                    Image(systemName: "square.and.arrow.up").foregroundStyle(Theme.muted)
                                }
                                Button { if Saves.delete(s) { reload() } } label: { Image(systemName: "trash").foregroundStyle(Theme.error.opacity(0.85)) }
                            }
                            .tvPlayerButtonStyle().padding(.horizontal, 14).padding(.vertical, 11)
                        }
                    }
                }
            }
            .tvPanelContent()
        }
        .background(Theme.sheet.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear(perform: reload)
        .tvPlayerPanel(item: $shareURL) { url in
            // UIActivityViewController does not exist on tvOS (weak import binds to zero).
            if DeviceCompat.isTV {
                VStack(spacing: 12) {
                    Text(verbatim: url.lastPathComponent).font(Theme.body(16, .semibold))
                    Text(verbatim: url.path).font(Theme.body(13)).foregroundStyle(Theme.muted)
                }.padding(Theme.inset)
            } else {
                ShareSheet(url: url)
            }
        }
        .safeFileImporter(isPresented: $pickingCover, allowedContentTypes: [.image]) { result in
            if case .success(let url) = result {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url), CoverUpload.write(data, titleID: id) {
                    message = "封面已更新，返回主页即显示。"
                } else {
                    message = "这张图片读不出来，换一张 .jpg / .png 试试。"
                }
            }
        }
        .alert("Restaurer cette sauvegarde ?", isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } }), presenting: restoring) { snap in
            Button("Restaurer") { message = Saves.restore(snap).message; reload() }
            Button("Annuler", role: .cancel) {}
        } message: { _ in Text("Elle remplace la sauvegarde actuelle ; l'état actuel est d'abord conservé (« avant-restauration »).") }
    }

    private func reload() { snaps = id.isEmpty ? [] : Saves.snapshots(for: id) }
}

// MARK: - Réglages

/// What the chain reads before the boot (`settings.tsv`): the same four choices as the game sheet.
struct PlayerSettingsSheet: View {
    let game: GameEntry?
    @Environment(\.dismiss) private var dismiss
    @State private var tick = 0

    var body: some View {
        let palette = game.map { CoverPalette.forItem(name: $0.name, iconData: $0.icon) } ?? .defaultFallback
        ScrollView {
            VStack(alignment: .leading, spacing: TVLayout.size(14, tv: 28)) {
                HStack {
                    Text("Réglages").font(Theme.display(TVLayout.size(24, tv: 54), .bold)).foregroundStyle(Theme.text)
                    Spacer()
                    Button("Fermer") { dismiss() }.font(Theme.body(TVLayout.size(17, tv: 24), .semibold)).foregroundStyle(palette.bright).tvPlayerButtonStyle()
                }
                if let id = game?.id {
                    GameSettingsCard(id: id, refresh: $tick)
                }
            }
            .tvPanelContent()
        }
        .background(Theme.sheet.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .environment(\.gameAccent, palette.bright)
        .environment(\.gameOnAccent, palette.onAccent)
    }
}

// MARK: - Diagnostics

/// What this export is and what it runs on, and the last log lines: what is asked for when a game does not start.
struct PlayerDiagnosticsSheet: View {
    let game: GameEntry?
    @EnvironmentObject private var chain: ChainRunner
    @Environment(\.dismiss) private var dismiss
    @State private var shareURL: URL?
    @State private var showTVLogShare = false
    // Everything below is loaded once, off the first frame: this sheet used to run the
    // previous-run classification (C calls), the RomFS header check, the shader-pack state
    // and a log-file read synchronously inside `body`, and tapping Diagnostic on the TV
    // vanished straight back to the home screen. The sheet now draws first, then fills in.
    @State private var previous: RunJournal.Verdict?
    @State private var romfsImported = false
    @State private var shaderLine = "—"
    @State private var freeLine = "—"
    @State private var uiLogTail = ""
    @State private var missingLine: String?
    @State private var loaded = false

    init(game: GameEntry?) {
        self.game = game
        // Before `body` is ever evaluated, fsynced: if building this view is what dies on
        // the TV, the history already says the sheet was reached (`diag-tap` -> `diag-open`).
        LaunchBreadcrumb.noteHistory("diag-open")
    }

    private var m: [String: String] { ExportedGame.manifest ?? [:] }
    private func v(_ key: String) -> String { m[key].flatMap { $0.isEmpty ? nil : $0 } ?? "—" }

    var body: some View {
        let palette = game.map { CoverPalette.forItem(name: $0.name, iconData: $0.icon) } ?? .defaultFallback
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Diagnostics").font(Theme.display(TVLayout.size(24, tv: 42), .bold)).foregroundStyle(Theme.text)
                    Spacer()
                    Button("Fermer") { dismiss() }.font(Theme.body(TVLayout.size(17, tv: 24), .semibold)).foregroundStyle(palette.bright).tvPlayerButtonStyle()
                }
                Theme.card(VStack(alignment: .leading, spacing: 8) {
                    SectionHeader(title: "Cet export", caption: v("signing") == "identity" ? "certificat" : v("signing") == "adhoc" ? "ad hoc" : "")
                    InfoRow(label: "Jeu", value: game?.name ?? "—")
                    InfoRow(label: "Identifiant", value: v("title_id"), mono: true, tint: Theme.dim)
                    InfoRow(label: "Exporté le", value: v("exported"), mono: true, tint: Theme.dim)
                    InfoRow(label: "Version de l'app", value: v("app_version"), mono: true, tint: Theme.dim)
                    InfoRow(label: "Moteur", value: String(v("framework_id").prefix(12)), mono: true, tint: Theme.dim)
                    InfoRow(label: "Chaîne de shaders", value: String(v("shader_chain").prefix(12)), mono: true, tint: Theme.dim)
                    InfoRow(label: "Hôte", value: m["host"] == "ota" ? "OTA · \(v("host_label")) (\(String(v("host_sha").prefix(8))))" : String(localized: "intégré"), tint: Theme.dim)
                    InfoRow(label: "Fichiers du jeu", value: m["romfs"] == "full" ? String(localized: "dans l'IPA") : m["romfs"] == "reference" ? String(localized: "à placer dans Documents") : m["romfs"] == "absent" ? (romfsImported ? String(localized: "RomFS.img importé") : String(localized: "RomFS.img à importer")) : "—", tint: Theme.dim)
                    InfoRow(label: "Shaders", value: shaderLine, tint: Theme.dim)
                    InfoRow(label: "Libre sur cet \(DeviceCompat.deviceWord)", value: freeLine, mono: true)
                })
                if let dead = LaunchBreadcrumb.previousDeadStage {
                    Text(verbatim: "⚠️ 上次停在: \(dead)")
                        .font(Theme.body(TVLayout.size(13, tv: 20), .semibold)).foregroundStyle(Theme.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let err = LaunchBreadcrumb.bootError {
                    Text(verbatim: "⚠️ boot error: \(err)")
                        .font(.system(size: TVLayout.size(12, tv: 18), design: .monospaced)).foregroundStyle(Theme.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !LaunchBreadcrumb.history.isEmpty {
                    Theme.card(VStack(alignment: .leading, spacing: 6) {
                        SectionHeader(title: "启动阶段", caption: LaunchBreadcrumb.currentStage ?? "")
                        ForEach(Array(LaunchBreadcrumb.history.enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line).font(.system(size: TVLayout.size(12, tv: 18), design: .monospaced)).foregroundStyle(Theme.muted)
                        }
                    })
                }
                if let missing = missingLine {
                    Text(missing).font(Theme.body(12)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                }
                if let previous {
                    Text("iOS a mis fin à la dernière partie (\(previous.kindText)) : \(previous.summary)")
                        .font(Theme.body(12)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                }
                if DeviceCompat.isTV {
                    // No nested scroll panes / live file reads on the TV: plain tails, loaded once.
                    if !chain.lines.isEmpty { tvLogCard(title: "Dernière partie", text: chain.lines.suffix(40).joined(separator: "\n")) }
                    if !uiLogTail.isEmpty { tvLogCard(title: "Log de l'app", text: uiLogTail) }
                } else {
                    if !chain.lines.isEmpty { LogPane(title: "Dernière partie", source: .text(chain.lines.joined(separator: "\n")), maxLines: 40) }
                    LogPane(title: "Log de l'app", source: .file("gameapp.ui.log"), maxLines: 40)
                }
                CapsuleButton(title: "Partager les logs", symbol: "square.and.arrow.up", kind: .secondary, height: TVLayout.size(46, tv: 70), font: TVLayout.size(14, tv: 21)) {
                    // On a TV the logs leave by QR code (`TVLogShare`): the phone downloads the zip.
                    if ExportedGame.isTVPlayer { showTVLogShare = true }
                    else { shareURL = PlayerLogs.zip(name: game?.name ?? "Jeu") }
                }
            }
            .tvPanelContent()
        }
        .background(Theme.sheet.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear { load() }
        .tvPlayerPanel(item: $shareURL) { url in
            // UIActivityViewController does not exist on tvOS (weak import binds to zero).
            if DeviceCompat.isTV {
                Text(verbatim: url.lastPathComponent).font(Theme.body(16, .semibold)).padding(Theme.inset)
            } else {
                ShareSheet(url: url)
            }
        }
        .fullScreenCover(isPresented: $showTVLogShare) {
            TVLogShareView(gameName: game?.name ?? "Jeu") { showTVLogShare = false }
        }
    }

    private func tvLogCard(title: LocalizedStringKey, text: String) -> some View {
        Theme.card(VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: title)
            Text(verbatim: text)
                .font(.system(size: 15, design: .monospaced))
                .foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
        })
    }

    /// One pass, after the first frame: if this sheet ever dies again, the breadcrumb says
    /// whether it died opening (`diag-open`) or loading (`diag-loaded` never reached).
    private func load() {
        guard !loaded else { return }
        loaded = true
        LaunchBreadcrumb.noteHistory("diag-load")
        // Everything that touches the disk or the Rust core runs off the main thread, the
        // previous-run classification included: it used to run here, in `onAppear`, and the
        // sheet died before its first frame on the TV with no breadcrumb to show for it.
        Task.detached(priority: .userInitiated) {
            let prev = RunJournal.previousRun() ?? RunJournal.lastVerdict
            let missing = PlayerHome.missingGameFiles()
            let romfs = ExportedGame.isValidFullRomfs(Engine.documents.appendingPathComponent("extract/RomFS.img"))
                || ["RomFS.img", "romfs.img"].contains { ExportedGame.isValidFullRomfs(Engine.documents.appendingPathComponent($0)) }
            let shaders: String
            if !ExportedGame.shadersAbsent {
                shaders = String(localized: "dans l'IPA")
            } else {
                switch ExportedGame.shaderLibrary() {
                case .ready: shaders = String(localized: "pack importé")
                case .tarWaiting: shaders = String(localized: "pack en attente d'installation")
                case .missing: shaders = String(localized: "pack à importer")
                }
            }
            let free = byteText(Engine.freeBytes)
            let tail = RunJournal.tailText(Engine.documents.appendingPathComponent("gameapp.ui.log"), bytes: 32 * 1024)
            let tailLines = tail.split(separator: "\n", omittingEmptySubsequences: false).suffix(40).joined(separator: "\n")
            await MainActor.run {
                previous = prev
                missingLine = missing
                romfsImported = romfs
                shaderLine = shaders
                freeLine = free
                uiLogTail = tailLines
                LaunchBreadcrumb.noteHistory("diag-loaded")
            }
        }
    }
}

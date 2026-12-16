import SwiftUI
import UIKit
#if canImport(GameController)
import GameController
#endif

/// The screen of an exported app (`ExportedGame.isPlayer`): ONE game, as iBuilderRust's player screen (`GameAppLibrary.BuildPlayerPage`).
///
/// The game's cover large on a ground lit by its colour, its name and when it was last saved, one « Jouer », then three tiles
/// (Sauvegardes, Réglages, Journaux) and the diagnostics.  No tabs, and nothing about importing, building, sources, keys or other
/// games: none of that is reachable from here, and `ChainRunner` itself refuses to start a build in a player (see `startInner`).
/// Nothing in this folder reads `SourceStore`, `GamesFolder`, `IncomingFileRouter` or `BuildQueue`, so a player never opens a
/// network source or watches a folder for games.
struct PlayerRoot: View {
    @StateObject private var chain = ChainRunner()
    @State private var playing: GameEntry?
    @State private var lastPlayed: GameEntry?
    @State private var intentionalExit = false
    /// The Siri Remote's back button was pressed in game: go home on purpose and
    /// stay there (engine keeps running, « 继续游戏 » resumes). Not a quit.
    @State private var remoteBackHome = false
    /// The export's shader library (« Sans les shaders »): the game does not start without it.
    @StateObject private var shaderPack = PlayerShaderPack()

    var body: some View {
        PlayerHome(isPlaying: playing != nil, play: start)
            .environmentObject(chain)
            .environmentObject(shaderPack)
            .onChange(of: chain.running || playing != nil) { _, busy in
                ShaderPrep.shared.setBusy(busy)
            }
            .fullScreenCover(item: $playing) { game in
                // On a TV the full PlayerView (amiibo sheet, tap gestures, gamepad overlay
                // monitor, HUD pills, alert) is a minefield of iOS-only symbols that weak-bind
                // to zero in the tvOS retarget: evaluating one on cover presentation vanishes
                // the app before any boot code runs. The TV gets the bare surface + boot
                // overlay only; controllers are the host's business there.
                Group {
                    if DeviceCompat.isTV {
                        TVPlayerView(gameID: game.id, failure: chain.playFailure, resuming: chain.running) {
                            intentionalExit = true
                            if chain.playFailure != nil {
                                playing = nil
                            } else {
                                Engine.quitGame { playing = nil }
                            }
                        }
                    } else {
                        PlayerView(title: game.name, gameID: game.id, failure: chain.playFailure) {
                            intentionalExit = true
                            if chain.playFailure != nil {
                                playing = nil
                            } else {
                                Engine.quitGame { playing = nil }
                            }
                        }
                    }
                }
                .onAppear {
                    LaunchBreadcrumb.markPlay("play-cover")
                    // same order as the app's player: the present path first, a snapshot of the save, then the boot
                    GameLayerRegistry.requestedMode = Engine.metalFXRequestedMode(word: game.flags, gameID: game.id)
                    if chain.running {
                        // Resuming a game that never stopped (Menu dismissed the cover
                        // under it): re-attach the new screen's layer, do not reboot.
                        LaunchBreadcrumb.markPlay("play-resume")
                        Task { _ = await GameLayerRegistry.attach() }
                    } else {
                        _ = Saves.snapshot(titleID: game.id, origin: .auto)
                        LaunchBreadcrumb.markPlay("play-snapshot")
                        LaunchBreadcrumb.clearBootError()
                        chain.play(game: game)
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("GameAppRemoteBackToHome"))) { _ in
                // Siri Remote back in game (GameScreen tells it apart from a pad's
                // B/Menu, which are game buttons): home on purpose, no quit ask,
                // engine stays alive. Dismissing here too covers the states where
                // the system does not dismiss the cover itself.
                guard DeviceCompat.isTV, playing != nil else { return }
                remoteBackHome = true
                RunJournal.app("remote back in game; staying on player home, engine running")
                playing = nil
            }
            .onChange(of: playing?.id) { _, id in
                if id != nil { intentionalExit = false; remoteBackHome = false; return }
                // Belt and braces on TV: if a pad's B/Menu still dismisses the
                // cover under a running engine (B is a game button, never back),
                // put the player straight back -- resume, no reboot. The remote's
                // own back button is intentional (remoteBackHome) and stays home;
                // the flag is re-checked after the delay in case the dismiss
                // landed a beat before the remote-back notice.
                guard DeviceCompat.isTV, chain.running, !intentionalExit, !remoteBackHome, let game = lastPlayed else { return }
                RunJournal.app("play cover dismissed by system under running engine; re-presenting")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    if playing == nil, chain.running, !intentionalExit, !remoteBackHome { playing = game }
                }
            }
            .modifier(HeatAlert())
    }

    private func start(_ game: GameEntry) {
        lastPlayed = game
        intentionalExit = false
        remoteBackHome = false
        LaunchBreadcrumb.markPlay("play-tap")
        if chain.running { playing = game; return }   // resume the running game, no reboot
        func blocked(_ stage: String, _ why: String) {
            LaunchBreadcrumb.markPlay(stage)
            RunJournal.app("play blocked: \(why)")
            NotificationCenter.default.post(name: Notification.Name("GameAppPlayBlocked"), object: why)
        }
        guard game.built else { blocked("play-blocked-no-framework", "framework missing in bundle"); return }
        shaderPack.refresh()
        // an export without its shaders is never booted blind: the card on the home screen asks for the pack
        guard shaderPack.ready else { blocked("play-blocked-shaders", "shader pack not ready"); return }
        guard !ExportedGame.romfsAbsent || ExportedGame.ensureRomfsInPlace() else { blocked("play-blocked-romfs", "RomFS.img missing"); return }
        let missing = PlayerHome.missingContainerPaths()
        guard missing.isEmpty else { blocked("play-blocked-container", "missing container: \(missing.joined(separator: ", "))"); return }
        guard !PlayerHome.requiresKeys() else { blocked("play-blocked-keys", "prod.keys missing"); return }
        LaunchBreadcrumb.markPlay("play-present-cover")
        HeatGate.shared.gate(game.name) { playing = game }
    }
}

/// The game an exported app carries, as the rest of the app knows a game.
extension ExportedGame {
    static var entry: GameEntry? {
        guard let tid = titleId else { return nil }
        let dir = Engine.gameDir(tid)
        // First candidate that actually decodes (an empty/invalid file must not shadow the
        // real icon); the bundle's own TV icon is the last resort, so the home cover is
        // never a white tile when the export rendered one.
        let candidates: [URL] = [
            dir.appendingPathComponent("cover.jpg"),
            dir.appendingPathComponent("icon.jpg"),
            Engine.documents.appendingPathComponent("extract/icon.jpg"),
            Bundle.main.bundleURL.appendingPathComponent("GameIconTV@2x.png"),
            Bundle.main.bundleURL.appendingPathComponent("GameIconTV.png"),
        ]
        let cover = candidates.lazy
            .compactMap { FileManager.default.contents(atPath: $0.path) }
            .first { !$0.isEmpty && UIImage(data: $0) != nil }
        return GameEntry(id: tid, name: manifest?["name"].flatMap { $0.isEmpty ? nil : $0 } ?? tid, icon: cover,
                         built: FileManager.default.fileExists(atPath: frameworkURL.path), flags: Engine.flags(titleId: tid))
    }
}

struct PlayerHome: View {
    let isPlaying: Bool
    let play: (GameEntry) -> Void
    @EnvironmentObject private var chain: ChainRunner
    @EnvironmentObject private var shaderPack: PlayerShaderPack
    @ObservedObject private var prep = ShaderPrep.shared
    @State private var game = ExportedGame.entry
    @State private var panel: Panel?
    @State private var romfsReady = !ExportedGame.romfsAbsent || ExportedGame.ensureRomfsInPlace()
    @State private var missingContainers: [String] = []
    @State private var needsKeys = false
    @State private var pickingImport = false
    @State private var importTarget: ImportTarget?
    @State private var copyingFile = false
    @State private var copyProgress = 0.0
    @State private var importError: String?
    @State private var lastSaved = ""
    @State private var copies = 0
    @State private var settingsLine = ""
    @State private var shareURL: URL?
    @State private var logsMessage: String?
    @State private var showGuide = false
    @FocusState private var playFocused: Bool
    @State private var hasGuide = false
    /// The tvOS player's RomFS.img network import page (`TVRomfsImport`); only ever presented when
    /// `ExportedGame.isTVPlayer`, so an iOS player never sees it.
    @State private var showTVImport = false
    /// The tvOS player's QR log-download page (`TVLogShare`): no share sheet on a TV, and a
    /// zip saved on the TV cannot be read back, so the phone scans and downloads it instead.
    @State private var showTVLogShare = false
    @State private var showTVLateImport = false
    /// The kind the QR late-import page opens on ("shader" / "keys" / "container"); nil: generic page.
    @State private var tvLateImportKind: String?
    @State private var didAutoPresentTVImport = false
    @State private var playAfterTVImport = false
    @State private var playBlocked: String?
    @Environment(\.scenePhase) private var scenePhase

    enum Panel: String, Identifiable { case saves, settings, diagnostics; var id: String { rawValue } }
    enum ImportTarget {
        case romfs
        case container(String)
        case prodKeys
    }

    private var gameFilesReady: Bool {
        romfsReady && missingContainers.isEmpty && !needsKeys
    }

    private var canPlay: Bool {
        guard let game else { return false }
        return game.built && DeviceCompat.canRun && shaderPack.ready && gameFilesReady   // chain.running = resume, still tappable
    }

    var body: some View {
        ZStack {
            Theme.ground.ignoresSafeArea()
            if let game {
                let palette = CoverPalette.forItem(name: game.name, iconData: game.icon)
                cinemaBackdrop(game: game, palette: palette)
                ScrollView {
                    VStack(spacing: TVLayout.size(18, tv: 30)) {
                        CoverView(name: game.name, icon: game.icon, radius: 34, initialsSize: 72)
                            .frame(width: TVLayout.size(204, tv: 300), height: TVLayout.size(204, tv: 300))
                            .overlay(RoundedRectangle(cornerRadius: 34, style: .continuous).strokeBorder(palette.primary.opacity(0.45), lineWidth: 1.5))
                            .shadow(color: palette.glow.opacity(0.75), radius: 28, y: 16)
                            .padding(.top, 38)
                            .accessibilityIdentifier("player-cover")

                        VStack(spacing: 8) {
                            Text(game.name)
                                .font(Theme.display(TVLayout.size(28, tv: 46), .bold))
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .lineLimit(3)

                            statusPill(game: game, palette: palette)
                            if let dead = LaunchBreadcrumb.previousDeadStage {
                                Text(verbatim: "⚠️ 上次停在: \(dead)")
                                    .font(Theme.body(TVLayout.size(12, tv: 20), .semibold))
                                    .foregroundStyle(Theme.warn)
                                    .multilineTextAlignment(.center)
                            }
                            if let err = LaunchBreadcrumb.bootError {
                                Text(verbatim: "⚠️ boot error: \(err)")
                                    .font(.system(size: TVLayout.size(11, tv: 17), design: .monospaced))
                                    .foregroundStyle(Theme.error)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let blocked = playBlocked {
                                Text(verbatim: "⚠️ Play 未启动: \(blocked)")
                                    .font(Theme.body(TVLayout.size(12, tv: 20), .semibold))
                                    .foregroundStyle(Theme.error)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        if (ExportedGame.romfsAbsent && !romfsReady) || !shaderPack.ready {
                            beforePlayCard(palette: palette)
                        }

                        if !shaderPack.ready {
                            PlayerShaderCard(pack: shaderPack, onTVImport: ExportedGame.isTVPlayer ? {
                                tvLateImportKind = "shader"
                                showTVLateImport = true
                            } : nil)
                        } else if let prepCard = shaderPrepProgressCard(game: game, palette: palette) {
                            prepCard
                        }

                        if ExportedGame.romfsAbsent && !romfsReady {
                            playerRomfsCard(palette: palette)
                        }
                        if !missingContainers.isEmpty || needsKeys {
                            playerReferenceFilesCard(palette: palette)
                        }

                        VStack(spacing: 8) {
                            Button { play(game) } label: {
                                Label(chain.running ? "继续游戏" : "开始游戏", systemImage: "play.fill")
                                    .font(Theme.display(TVLayout.size(19, tv: 32), .bold))
                                    .foregroundStyle(canPlay ? palette.onPrimary : Theme.dim)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: TVLayout.size(58, tv: 88))
                                    .background(
                                        Capsule().fill(canPlay ? palette.primary : Theme.raised)
                                    )
                                    .shadow(color: (shaderPack.ready && gameFilesReady) ? palette.glow.opacity(0.6) : .clear, radius: 16, y: 6)
                            }
                            .tvPlayerButtonStyle(cornerRadius: 999)
                            .disabled(!canPlay)
                            .focused($playFocused)
                            .accessibilityIdentifier("primary-action")

                            if let why = DeviceCompat.blockReason {
                                Text(why).font(Theme.body(13, .medium)).foregroundStyle(Theme.error).multilineTextAlignment(.center)
                            } else if !game.built {
                                Text("Le jeu n'est pas dans cette app : réexporte-le depuis iBuilderNX.")
                                    .font(Theme.body(13, .medium)).foregroundStyle(Theme.error).multilineTextAlignment(.center)
                            }
                        }

                        HStack(spacing: TVLayout.size(10, tv: 24)) {
                            glassTile("存档", symbol: "clock.arrow.circlepath", line: Text(copiesLine), id: "player-saves") { panel = .saves }
                            glassTile("设置", symbol: "slider.horizontal.3", line: Text(settingsLine), id: "player-settings") { panel = .settings }
                            glassTile("诊断", symbol: "waveform.path.ecg", line: Text(verbatim: "引擎与空间"), id: "player-diagnostics") { LaunchBreadcrumb.noteHistory("diag-tap"); panel = .diagnostics }
                        }

                        if hasGuide {
                            Button { showGuide = true } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "map")
                                    Text("Guide")
                                }
                                .font(Theme.body(TVLayout.size(12, tv: 20), .semibold))
                                .foregroundStyle(Theme.muted)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(.ultraThinMaterial))
                                .overlay(Capsule().strokeBorder(Theme.line))
                            }
                            .tvPlayerButtonStyle(cornerRadius: 999)
                            .accessibilityIdentifier("player-guide")
                        }

                        if ExportedGame.isTVPlayer {
                            Button { tvLateImportKind = nil; showTVLateImport = true } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "square.and.arrow.down")
                                    Text(verbatim: "导入存档 / 金手指 / DLC / 着色器包 / 封面")
                                }
                                .font(Theme.body(TVLayout.size(12, tv: 20), .semibold))
                                .foregroundStyle(Theme.muted)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(.ultraThinMaterial))
                                .overlay(Capsule().strokeBorder(Theme.line))
                            }
                            .tvPlayerButtonStyle(cornerRadius: 999)
                            .accessibilityIdentifier("player-late-import")
                        }

                        Button { shareLogs(game) } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "doc.text")
                                Text(verbatim: "分享日志")
                            }
                            .font(Theme.body(TVLayout.size(12, tv: 20), .semibold))
                            .foregroundStyle(Theme.muted)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(.ultraThinMaterial))
                            .overlay(Capsule().strokeBorder(Theme.line))
                        }
                        .tvPlayerButtonStyle(cornerRadius: 999)
                        .accessibilityIdentifier("player-logs")

                        if let logsMessage {
                            Text(logsMessage).font(Theme.body(12)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                        }
                        Text(verbatim: "由 iBuilderNX 制作").font(Theme.body(12)).foregroundStyle(Theme.dim).padding(.top, 4)
                    }
                    .padding(.horizontal, TVLayout.horizontalInset)
                    .padding(.bottom, TVLayout.size(28, tv: 56))
                    .frame(maxWidth: TVLayout.contentWidth)
                    .frame(maxWidth: .infinity)
                }
                .scrollIndicators(.hidden)
                .environment(\.gameAccent, palette.bright)
                .environment(\.gameOnAccent, palette.onAccent)
            } else {
                Text("Cet export est incomplet : il n'annonce aucun jeu.").font(Theme.body(14)).foregroundStyle(Theme.muted)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            LaunchBreadcrumb.mark("home")
            refresh()
            // A tvOS player without its RomFS.img opens its network import page at once: there is no Files
            // picker on a TV. Once per appearance of the home; « Plus tard » leaves it alone afterwards.
            if ExportedGame.isTVPlayer, ExportedGame.romfsAbsent, !romfsReady, !didAutoPresentTVImport {
                didAutoPresentTVImport = true
                showTVImport = true
            }
            syncGamepad()
        }
        .onDisappear { PlayerGamepadHelper.shared.detach() }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("GameAppPlayBlocked"))) { note in
            playBlocked = note.object as? String
        }
        .onChange(of: isPlaying) { _, _ in syncGamepad() }
            .onAppear { playFocused = true }   // TV: focus starts on Play, Select enters the game
        .onChange(of: scenePhase) { _, p in if p == .active { refresh() } }
        .onChange(of: chain.running) { _, _ in refresh() }
        // a pack just imported: its shader plan (the card that precompiles what is missing) shows at once
        .onChange(of: shaderPack.ready) { _, ready in
            if ready, let g = game { prep.refreshPlan(g.id, force: true) }
        }
        .tvPlayerPanel(item: $panel, onDismiss: refresh) { p in
            switch p {
            case .saves: PlayerSavesSheet(game: game,
                onUploadCover: ExportedGame.isTVPlayer ? {
                    panel = nil
                    // let the panel finish closing before the QR page presents
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { tvLateImportKind = nil; showTVLateImport = true }
                } : nil,
                onUploadSave: ExportedGame.isTVPlayer ? {
                    panel = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { tvLateImportKind = nil; showTVLateImport = true }
                } : nil)
            case .settings: PlayerSettingsSheet(game: game)
            case .diagnostics: PlayerDiagnosticsSheet(game: game).environmentObject(chain)
            }
        }
        .tvPlayerPanel(item: $shareURL) { url in
            ShareSheet(url: url)
        }
        .fullScreenCover(isPresented: $showTVLateImport, onDismiss: {
            tvLateImportKind = nil
            refresh()   // a shader pack / container / prod.keys just landed: the cards and Play update
        }) {
            if let game {
                TVLateImportView(game: game, initialKind: tvLateImportKind) { showTVLateImport = false }
            }
        }
        .fullScreenCover(isPresented: $showTVLogShare) {
            TVLogShareView(gameName: game?.name ?? "Jeu") { showTVLogShare = false }
        }
        .fullScreenCover(isPresented: $showGuide) {
            if let game { GameGuideViewer(titleId: game.id, name: game.name) { showGuide = false } }
        }
        .fullScreenCover(isPresented: $showTVImport, onDismiss: {
            refresh()
            // « Jouer » on the import page: start only once the cover is fully gone (two covers never stack).
            if playAfterTVImport {
                playAfterTVImport = false
                if let g = game { play(g) }
            }
        }) {
            if let game {
                TVRomfsImportView(game: game, onPlay: {
                    playAfterTVImport = true
                    showTVImport = false
                }, onClose: { showTVImport = false })
            }
        }
        .safeFileImporter(
            isPresented: $pickingImport,
            allowedContentTypes: [.data, .plainText]
        ) { result in
            let target = importTarget
            importTarget = nil
            switch result {
            case .success(let url):
                if let target { handlePickedImport(url, target: target) }
            case .failure(let err):
                let nsErr = err as NSError
                if nsErr.domain != NSCocoaErrorDomain || nsErr.code != NSUserCancelledError {
                    importError = err.localizedDescription
                }
            }
        }
    }

    private func cinemaBackdrop(game: GameEntry, palette: CoverPalette) -> some View {
        ZStack {
            CoverView(name: game.name, icon: game.icon, radius: 0, initialsSize: 96)
                .blur(radius: 48)
                .opacity(0.36)
                .ignoresSafeArea()
            LinearGradient(
                colors: [palette.glow.opacity(0.45), Theme.ground.opacity(0.88), Theme.ground],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        }
        .allowsHitTesting(false)
    }

    private func statusPill(game: GameEntry, palette: CoverPalette) -> some View {
        let ready = shaderPack.ready
        let dotTone = ready ? Theme.ok : Theme.warn
        let shaderSummary = ready ? String(localized: "Shaders prêts") : String(localized: "Shaders requis")
        return HStack(spacing: 6) {
            Circle().fill(dotTone).frame(width: 7, height: 7)
            Text(shaderSummary)
                .font(Theme.body(TVLayout.size(12, tv: 20), .semibold))
                .foregroundStyle(.white)
            if !lastSaved.isEmpty {
                Text("·").foregroundStyle(.white.opacity(0.45))
                Text(lastSaved)
                    .font(Theme.body(12))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule().fill(.ultraThinMaterial))
        .overlay(Capsule().strokeBorder(Theme.line))
    }

    private func shaderPrepProgressCard(game: GameEntry, palette: CoverPalette) -> AnyView? {
        let isRunning = prep.isCurrent(game.id)
        let plan = prep.plan(game.id)
        let incompletePlan = plan.map { $0.nothing == nil && $0.total > 0 && !prep.isComplete($0) } ?? false
        guard isRunning || incompletePlan else { return nil }

        let frac: Double
        let countLabel: String
        if isRunning {
            frac = prep.live.fraction
            countLabel = "\(prep.live.done) / \(prep.live.total) shaders"
        } else if let p = plan {
            frac = p.total > 0 ? Double(p.prepared) / Double(p.total) : 0
            countLabel = "\(p.prepared) / \(p.total) shaders"
        } else {
            return nil
        }
        let pct = Int((max(0, min(1, frac)) * 100).rounded())

        return AnyView(
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(palette.primary)
                    Text(isRunning ? "Préparation des shaders en cours" : "Shaders à préparer")
                        .font(Theme.display(14, .bold))
                        .foregroundStyle(Theme.text)
                    Spacer()
                    Text("\(pct) %")
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundStyle(palette.primary)
                }
                ProgressBar(value: max(0.03, frac), height: 7, tint: palette.bright)
                HStack {
                    Text(countLabel)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Theme.muted)
                    Spacer()
                    if isRunning {
                        Button(prep.userPaused ? "Reprendre" : "Pause") {
                            if prep.userPaused { prep.resume() } else { prep.pause() }
                        }
                        .font(Theme.display(12, .bold))
                        .foregroundStyle(palette.primary)
                        .tvPlayerButtonStyle()
                    } else if let p = plan {
                        Button("Préparer") {
                            prep.enqueue(game.id, name: game.name, scope: prep.defaultScope(p))
                        }
                        .font(Theme.display(12, .bold))
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(palette.primary))
                        .tvPlayerButtonStyle()
                    }
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(palette.primary.opacity(0.35), lineWidth: 1))
            )
        )
    }

    private var copiesLine: String {
        copies == 0 ? String(localized: "aucune copie") : copies == 1 ? String(localized: "1 copie") : String(localized: "\(copies) copies")
    }

    private func glassTile(_ head: LocalizedStringKey, symbol: String, line: Text, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: TVLayout.size(5, tv: 9)) {
                Image(systemName: symbol)
                    .font(.system(size: TVLayout.size(15, tv: 32), weight: .semibold))
                    .foregroundStyle(Theme.text)
                Text(head)
                    .font(Theme.body(TVLayout.size(13, tv: 25), .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                line
                    .font(Theme.body(TVLayout.size(10, tv: 19)))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .padding(TVLayout.size(12, tv: 20))
            .frame(maxWidth: .infinity, minHeight: TVLayout.size(86, tv: 160), alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.surface.opacity(0.55)))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.line))
            )
        }
        .tvPlayerButtonStyle()
        .accessibilityIdentifier(id)
    }

    private func refresh() {
        game = ExportedGame.entry
        guard let g = game else { return }
        hasGuide = GameGuide.hasContent(g.id)
        let live = Saves.all().first { $0.id.caseInsensitiveCompare(g.id) == .orderedSame }
        lastSaved = live?.date.map { String(localized: "Sauvegarde : \($0.formatted(.relative(presentation: .named)))") }
            ?? String(localized: "Aucune sauvegarde")
        copies = Saves.snapshots(for: g.id).count
        let preset = GameSettingsFile.presetDisplayName(GameSettingsFile.preset(g.id))
        let fpsVal = GameSettingsFile.effective(g.id, "fps")?.value
        let fps = (fpsVal != nil && fpsVal != "auto") ? String(localized: "\(fpsVal!) i/s") : String(localized: "fps du jeu")
        settingsLine = "\(preset) · \(fps)"
        Self.moveRootContainersIntoPlace()
        missingContainers = Self.missingContainerPaths()
        needsKeys = Self.requiresKeys()
        shaderPack.refresh()
        romfsReady = !ExportedGame.romfsAbsent || ExportedGame.ensureRomfsInPlace()
        prep.refreshPlan(g.id, force: false)
    }

    /// Something other than a panel covers the screen (share sheet, file picker, a copy in progress, the heat question): the controller buttons
    /// must not start a game or open a panel behind it.
    private var otherModalOpen: Bool {
        shareURL != nil || pickingImport || copyingFile || showTVImport || showTVLateImport || showTVLogShare || HeatGate.shared.ask != nil
    }

    private func syncGamepad() {
        if isPlaying {
            PlayerGamepadHelper.shared.detach()
        } else {
            PlayerGamepadHelper.shared.attach(
                onA: {
                    guard !isPlaying, panel == nil, !otherModalOpen else { return }
                    // A tvOS player without its RomFS.img: A opens the network import page instead of a
                    // « Jouer » that cannot start. iOS players never take this branch.
                    if ExportedGame.isTVPlayer, ExportedGame.romfsAbsent, !romfsReady { showTVImport = true }
                    else if ExportedGame.isTVPlayer, !shaderPack.ready {
                        // Same for the shader pack: A opens its QR upload page, not a Play that cannot start.
                        tvLateImportKind = "shader"
                        showTVLateImport = true
                    }
                    else if canPlay, let g = game { play(g) }
                },
                onX: { if !isPlaying, !chain.running, panel == nil, !otherModalOpen { panel = .settings } },
                onY: { if !isPlaying, !chain.running, panel == nil, !otherModalOpen { panel = .saves } },
                onB: {
                    guard !isPlaying, !chain.running, !otherModalOpen else { return }
                    if panel != nil { panel = nil }
                    else { panel = .diagnostics }
                }
            )
        }
    }

    static func missingContainerPaths() -> [String] {
        let containers = (ExportedGame.manifest?["containers"] ?? "").split(separator: ";").map(String.init).filter { !$0.isEmpty }
        guard !containers.isEmpty else { return [] }
        return containers.filter { !FileManager.default.fileExists(atPath: Engine.documents.appendingPathComponent($0).path) }
    }

    static func requiresKeys() -> Bool {
        let containers = (ExportedGame.manifest?["containers"] ?? "").split(separator: ";").map(String.init).filter { !$0.isEmpty }
        guard !containers.isEmpty else { return false }
        return containers.contains(where: { !$0.lowercased().hasSuffix(".nup") }) && !Engine.keysPresent
    }

    /// Moves any required container dropped at the root of `Documents/` into `Documents/games/...`.
    private static func moveRootContainersIntoPlace() {
        let containers = (ExportedGame.manifest?["containers"] ?? "").split(separator: ";").map(String.init).filter { !$0.isEmpty }
        guard !containers.isEmpty else { return }
        let fm = FileManager.default
        for rel in containers {
            let dest = Engine.documents.appendingPathComponent(rel)
            if fm.fileExists(atPath: dest.path) { continue }
            let fileName = URL(fileURLWithPath: rel).lastPathComponent
            let rootCandidate = Engine.documents.appendingPathComponent(fileName)
            if fm.fileExists(atPath: rootCandidate.path) {
                try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                _ = try? fm.moveItem(at: rootCandidate, to: dest)
            }
        }
    }

    private func playerReferenceFilesCard(palette: CoverPalette) -> some View {
        let allContainers = (ExportedGame.manifest?["containers"] ?? "").split(separator: ";").map(String.init).filter { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Theme.warn)
                Text("Fichiers du jeu requis")
                    .font(Theme.display(15, .bold))
                    .foregroundStyle(Theme.text)
                Spacer()
            }

            if !allContainers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(allContainers, id: \.self) { rel in
                        let present = !missingContainers.contains(rel)
                        HStack(spacing: 8) {
                            Image(systemName: present ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(present ? Theme.ok : Theme.warn)
                            Text(URL(fileURLWithPath: rel).lastPathComponent)
                                .font(Theme.body(12, .medium))
                                .foregroundStyle(Theme.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            if !present && missingContainers.count > 1 {
                                Button {
                                    // No Files picker on a TV: the QR page's container kind instead.
                                    if ExportedGame.isTVPlayer {
                                        tvLateImportKind = "container"
                                        showTVLateImport = true
                                    } else {
                                        importTarget = .container(rel)
                                        pickingImport = true
                                    }
                                } label: {
                                    Text("Importer")
                                        .font(Theme.body(11, .semibold))
                                        .foregroundStyle(palette.onAccent)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Capsule().fill(palette.bright))
                                }
                                .tvPlayerButtonStyle()
                                .disabled(copyingFile)
                            }
                        }
                    }
                }
            }

            if copyingFile {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressBar(value: max(0.03, copyProgress), height: 7, tint: palette.bright)
                    Text("Import en cours… \(Int((copyProgress * 100).rounded())) %")
                        .font(Theme.body(11, .semibold))
                        .foregroundStyle(Theme.muted)
                        .monospacedDigit()
                }
            }

            if let importError {
                Text(importError)
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.error)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                if missingContainers.count == 1, let nextMissing = missingContainers.first {
                    Button {
                        if ExportedGame.isTVPlayer {
                            tvLateImportKind = "container"
                            showTVLateImport = true
                        } else {
                            importTarget = .container(nextMissing)
                            pickingImport = true
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "doc.badge.plus").font(.system(size: 13, weight: .semibold))
                            Text("Importer le jeu…").font(Theme.body(13, .semibold))
                        }
                        .foregroundStyle(palette.onAccent)
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(Capsule().fill(palette.bright))
                    }
                    .tvPlayerButtonStyle()
                    .disabled(copyingFile)
                }

                if needsKeys {
                    Button {
                        // The QR page already takes prod.keys; the picker is a no-op on a TV.
                        if ExportedGame.isTVPlayer {
                            tvLateImportKind = "keys"
                            showTVLateImport = true
                        } else {
                            importTarget = .prodKeys
                            pickingImport = true
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "key.fill").font(.system(size: 13, weight: .semibold))
                            Text("Importer prod.keys…").font(Theme.body(13, .semibold))
                        }
                        .foregroundStyle(Theme.text)
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(Capsule().fill(Theme.raised))
                        .overlay(Capsule().strokeBorder(Theme.edge))
                    }
                    .tvPlayerButtonStyle()
                    .disabled(copyingFile)
                }
            }

            if ExportedGame.isTVPlayer {
                Text(verbatim: "电视没有文件选择器：点上面的导入按钮，用手机扫码上传文件。")
                    .font(Theme.body(11))
                    .foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Tu peux aussi déposer ces fichiers directement dans Fichiers › Sur mon \(DeviceCompat.deviceWord) › cette app.")
                    .font(Theme.body(11))
                    .foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.warn.opacity(0.45), lineWidth: 1))
        )
    }

    /// « Avant de jouer »: the files a light export left in iBuilderNX's `Exports/<game>/`, each with its state, where they are and how to bring
    /// them here. The cards below hold the import buttons.
    private func beforePlayCard(palette: CoverPalette) -> some View {
        let folder = ExportedGame.companionFolder ?? ""
        let id = ExportedGame.titleId?.uppercased() ?? ""
        var steps: [(name: String, done: Bool)] = []
        if ExportedGame.romfsAbsent { steps.append(("RomFS.img", romfsReady)) }
        if ExportedGame.shadersAbsent { steps.append(("\(id).shaders.tar", shaderPack.ready)) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "list.number")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(palette.bright)
                Text("Avant de jouer")
                    .font(Theme.display(15, .bold))
                    .foregroundStyle(Theme.text)
            }
            Text(steps.count > 1
                 ? "Cet IPA allégé ne contient pas ces fichiers. Importe-les une seule fois :"
                 : "Cet IPA allégé ne contient pas ce fichier. Importe-le une seule fois :")
                .font(Theme.body(12))
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                HStack(spacing: 8) {
                    Image(systemName: step.done ? "checkmark.circle.fill" : "\(i + 1).circle")
                        .font(.system(size: TVLayout.size(15, tv: 32), weight: .semibold))
                        .foregroundStyle(step.done ? Theme.ok : Theme.warn)
                    Text(step.name)
                        .font(.hyper(13, .semibold))
                        .foregroundStyle(Theme.text)
                    Spacer()
                    Text(step.done ? "importé" : "à importer")
                        .font(Theme.body(11, .semibold))
                        .foregroundStyle(step.done ? Theme.ok : Theme.warn)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Où les trouver")
                    .font(Theme.body(TVLayout.size(12, tv: 20), .semibold))
                    .foregroundStyle(Theme.text)
                Text("Dans l'app Fichiers › Sur mon \(DeviceCompat.deviceWord) › iBuilderNX › Exports › \(folder). iBuilderNX les y écrit à l'export de cet IPA.")
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Comment")
                    .font(Theme.body(TVLayout.size(12, tv: 20), .semibold))
                    .foregroundStyle(Theme.text)
                    .padding(.top, 2)
                if ExportedGame.isTVPlayer {
                    Text(verbatim: "点下方对应的导入按钮（RomFS.img / 扫码导入着色器包），电视会显示二维码；用手机扫码，把上面文件夹里的文件上传到电视，导入一次即可。")
                        .font(Theme.body(12))
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Touche « Importer » ci-dessous et choisis le fichier dans ce dossier, ou déplace-le dans Fichiers › Sur mon \(DeviceCompat.deviceWord) › cette app. Depuis un autre appareil : AirDrop puis « Enregistrer dans Fichiers ».")
                        .font(Theme.body(12))
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(palette.bright.opacity(0.45), lineWidth: 1))
        )
        .accessibilityIdentifier("player-before-play")
    }

    private func playerRomfsCard(palette: CoverPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "externaldrive.badge.plus")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Theme.warn)
                Text("RomFS.img requis")
                    .font(Theme.display(15, .bold))
                    .foregroundStyle(Theme.text)
                Spacer()
                if ExportedGame.omittedRomfsBytes > 0 {
                    Text(byteText(ExportedGame.omittedRomfsBytes))
                        .font(Theme.body(11, .semibold))
                        .foregroundStyle(Theme.muted)
                }
            }
            if ExportedGame.isTVPlayer {
                Text("Cet export allégé n'inclut pas RomFS.img. Envoie-le depuis ton téléphone (code QR) ou télécharge-le depuis ton serveur WebDAV.")
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Cet export allégé n'inclut pas RomFS.img. iBuilderNX l'a placé dans Fichiers › Sur mon \(DeviceCompat.deviceWord) › iBuilderNX › Exports › \(ExportedGame.companionFolder ?? ""). Importe-le ici, ou dépose-le dans Fichiers › Sur mon \(DeviceCompat.deviceWord) › cette app.")
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if copyingFile {
                ProgressBar(value: max(0.03, copyProgress), height: 7, tint: palette.bright)
            }
            if let importError {
                Text(importError)
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                // On a TV there is no file picker: the button opens the network import page instead.
                if ExportedGame.isTVPlayer { showTVImport = true }
                else {
                    importTarget = .romfs
                    pickingImport = true
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.badge.plus").font(.system(size: 13, weight: .semibold))
                    Text("Importer RomFS.img…").font(Theme.body(13, .semibold))
                }
                .foregroundStyle(palette.onAccent)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background(Capsule().fill(palette.bright))
                .opacity(copyingFile ? 0.45 : 1)
            }
            .tvPlayerButtonStyle()
            .disabled(copyingFile)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.warn.opacity(0.45), lineWidth: 1))
        )
    }

    private func handlePickedImport(_ url: URL, target: ImportTarget) {
        importError = nil
        let dest: URL
        switch target {
        case .romfs:
            if url.pathExtension.lowercased() != "img" {
                importError = String(localized: "Fichier invalide : sélectionne le fichier RomFS.img (.img).")
                return
            }
            dest = Engine.documents.appendingPathComponent("extract/RomFS.img")
        case .container(let rel):
            let matchedRel = missingContainers.first(where: {
                URL(fileURLWithPath: $0).lastPathComponent.caseInsensitiveCompare(url.lastPathComponent) == .orderedSame
            }) ?? rel
            let expectedExt = URL(fileURLWithPath: matchedRel).pathExtension.lowercased()
            if !expectedExt.isEmpty && url.pathExtension.lowercased() != expectedExt {
                importError = String(localized: "Extension attendue : .\(expectedExt).")
                return
            }
            dest = Engine.documents.appendingPathComponent(matchedRel)
        case .prodKeys:
            dest = Engine.keysURL
        }
        copyingFile = true
        copyProgress = 0
        let scoped = url.startAccessingSecurityScopedResource()
        Task.detached(priority: .userInitiated) {
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                var coordErr: NSError?
                var innerErr: Error?
                NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordErr) { readURL in
                    do {
                        switch target {
                        case .romfs:
                            guard ExportedGame.isValidFullRomfs(readURL) else {
                                throw NSError(domain: "ExportImport", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Ce fichier n'est pas une image RomFS.img valide (DMROMFS1).")])
                            }
                            _ = try GameImport.place(src: readURL, dest: dest, expected: 0, cancel: CancelFlag()) { done, total in
                                let frac = total > 0 ? min(1, Double(done) / Double(total)) : 0
                                Task { @MainActor in self.copyProgress = frac }
                            }
                            try? FileManager.default.removeItem(at: Engine.documents.appendingPathComponent("extract/RomFS.img.src"))
                        case .prodKeys:
                            let attrs = try FileManager.default.attributesOfItem(atPath: readURL.path)
                            let sz = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                            guard sz > 0 && sz <= 262_144,
                                  let text = try? String(contentsOf: readURL, encoding: .utf8),
                                  text.contains("master_key") else {
                                throw NSError(domain: "ExportImport", code: 2, userInfo: [NSLocalizedDescriptionKey: String(localized: "Ce fichier ne ressemble pas à un prod.keys valide.")])
                            }
                            // validated by the engine before it replaces the current prod.keys: a refused file leaves the old one and its keys
                            try Engine.installProdKeys(Data(contentsOf: readURL), reason: "player")
                            Task { @MainActor in self.copyProgress = 1 }
                        case .container:
                            _ = try GameImport.place(src: readURL, dest: dest, expected: 0, cancel: CancelFlag()) { done, total in
                                let frac = total > 0 ? min(1, Double(done) / Double(total)) : 0
                                Task { @MainActor in self.copyProgress = frac }
                            }
                        }
                    } catch {
                        innerErr = error
                    }
                }
                if let err = innerErr ?? coordErr { throw err }
                await MainActor.run {
                    self.copyingFile = false
                    self.copyProgress = 1
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.copyingFile = false
                    self.importError = error.localizedDescription
                }
            }
        }
    }

    /// An export that references the game's files (or DirectArchive DLCs) needs its containers in Documents, and `prod.keys`
    /// for a `.nsp`/`.xci`: said here, before a « Jouer » that could not read its game.
    static func missingGameFiles() -> String? {
        let containers = (ExportedGame.manifest?["containers"] ?? "").split(separator: ";").map(String.init).filter { !$0.isEmpty }
        guard !containers.isEmpty else { return nil }
        let gone = containers.filter { !FileManager.default.fileExists(atPath: Engine.documents.appendingPathComponent($0).path) }
        if !gone.isEmpty {
            return String(localized: "Les fichiers du jeu ne sont pas dans cet export : place \(gone.joined(separator: ", ")) dans Fichiers › Sur mon \(DeviceCompat.deviceWord) › cette app.")
        }
        if containers.contains(where: { !$0.lowercased().hasSuffix(".nup") }), !Engine.keysPresent {
            return String(localized: "prod.keys manque dans les Documents de cette app : le jeu ne peut pas être lu sans.")
        }
        return nil
    }

    private func shareLogs(_ game: GameEntry) {
        // On a TV the logs leave by QR code (`TVLogShare`): the phone downloads the zip.
        if ExportedGame.isTVPlayer { showTVLogShare = true; logsMessage = nil; return }
        if let url = PlayerLogs.zip(name: game.name) { shareURL = url; logsMessage = nil } else { logsMessage = String(localized: "Il n'y a pas encore de log.") }
    }
}

/// The last ten minutes of every log, as one zip the share sheet can take out (the same files the game sheet packs).
enum PlayerLogs {
    static func zip(name: String) -> URL? { DiagnosticLogs.zip(name: name) }   // scrubbed (LogRedactor)
}

@MainActor
private final class PlayerGamepadHelper {
    static let shared = PlayerGamepadHelper()

    private var connectObserver: NSObjectProtocol?
    #if canImport(GameController)
    private var wiredControllers: [ObjectIdentifier: GCController] = [:]
    #endif
    private var onA: (() -> Void)?
    private var onX: (() -> Void)?
    private var onY: (() -> Void)?
    private var onB: (() -> Void)?

    func attach(
        onA: @escaping () -> Void,
        onX: @escaping () -> Void,
        onY: @escaping () -> Void,
        onB: @escaping () -> Void
    ) {
        self.onA = onA
        self.onX = onX
        self.onY = onY
        self.onB = onB
        #if canImport(GameController)
        for controller in GCController.controllers() {
            wire(controller)
        }
        if connectObserver == nil {
            connectObserver = NotificationCenter.default.addObserver(
                forName: .GCControllerDidConnect,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let controller = note.object as? GCController else { return }
                Task { @MainActor in self?.wire(controller) }
            }
        }
        #endif
    }

    func detach() {
        onA = nil
        onX = nil
        onY = nil
        onB = nil
        if let connectObserver {
            NotificationCenter.default.removeObserver(connectObserver)
            self.connectObserver = nil
        }
        #if canImport(GameController)
        for controller in wiredControllers.values {
            guard let pad = controller.extendedGamepad else { continue }
            pad.buttonA.pressedChangedHandler = nil
            pad.buttonX.pressedChangedHandler = nil
            pad.buttonY.pressedChangedHandler = nil
            pad.buttonB.pressedChangedHandler = nil
        }
        wiredControllers.removeAll()
        #endif
    }

    #if canImport(GameController)
    private func wire(_ controller: GCController) {
        guard let pad = controller.extendedGamepad else { return }
        wiredControllers[ObjectIdentifier(controller)] = controller
        pad.buttonA.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor in self?.onA?() }
        }
        pad.buttonX.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor in self?.onX?() }
        }
        pad.buttonY.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor in self?.onY?() }
        }
        pad.buttonB.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor in self?.onB?() }
        }
    }
    #endif
}


/// The bare TV player: the Metal surface and the boot overlay, nothing else. Every extra
/// SwiftUI/UIKit symbol the phone player evaluates is a weak-import-to-zero risk in the
/// tvOS retarget, and none of it (touch pad, amiibo, HUD, tap controls) exists on a TV.
struct TVPlayerView: View {
    let gameID: String?
    var failure: String? = nil
    let onQuit: () -> Void
    /// Captured once at presentation: chain.running turns true during a first
    /// boot too, and that must not hide the boot panel mid-boot.
    @State private var resuming: Bool
    @StateObject private var screen = GameScreenModel()

    init(gameID: String?, failure: String? = nil, resuming: Bool = false, onQuit: @escaping () -> Void) {
        self.gameID = gameID
        self.failure = failure
        self.onQuit = onQuit
        _resuming = State(initialValue: resuming)
    }

    var body: some View {
        ZStack {
            GameScreen(model: screen, gameID: gameID, onQuit: onQuit)
                .ignoresSafeArea()
            BootOverlay(onDisplay: screen.onDisplay, resuming: resuming, failure: failure)
        }
        .background(Color.black.ignoresSafeArea())
        // Menu/B must never dismiss the player cover under a running engine:
        // B is a game button, quitting is L3+R3 (or the remote's Menu ask).
        .interactiveDismissDisabled(true)
        .onAppear { LaunchBreadcrumb.markPlay("play-tv-view") }
    }
}

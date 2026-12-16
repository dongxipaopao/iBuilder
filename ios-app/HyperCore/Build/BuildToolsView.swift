import SwiftUI

struct BuildToolsView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var chain: ChainRunner
    @State private var selectedId: String?
    @State private var inputPath: String?

    /// A file in imports/ or a game opened in place: the Build tab does not care which.
    private struct Choice: Identifiable {
        let id: String
        let label: String
        let entry: ImportEntry?
        let external: ExternalGame?
    }

    private var choices: [Choice] {
        library.imports.map { Choice(id: $0.id, label: "\($0.kind) · \($0.name)", entry: $0, external: nil) }
            + library.externals.map { Choice(id: $0.id, label: String(localized: "\($0.kind) · \($0.name) (sur place)"), entry: nil, external: $0) }
    }

    private var choice: Choice? {
        choices.first { $0.id == inputPath } ?? choices.first
    }
    @State private var bridgeReport: String?
    @State private var testing = false
    @State private var playing = false

    private var game: GameEntry? {
        library.games.first { $0.id == selectedId } ?? library.games.first
    }

    private var input: ImportEntry? { choice?.entry }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    whileRunning
                    chainCard
                    if let game {
                        if library.games.count > 1 { gamePicker }
                        flagsCard(game)
                        cacheCard(game)
                    } else {
                        Theme.card(Text("Ajoute un jeu dans la Bibliothèque pour régler ses accélérations.")
                            .font(.hyper(12)).foregroundStyle(Theme.muted))
                    }
                    if chain.frameworkBuilt {
                        Theme.card(
                            Button {
                                // The present path is settled before the player view builds its
                                // MTKView: A1 by default, A2 only when asked for and legal here.
                                GameLayerRegistry.requestedMode = Engine.metalFXRequestedMode(word: game?.flags ?? 0, gameID: game?.id)
                                playing = true
                            } label: {
                                Label("Jouer", systemImage: "play.circle.fill")
                                    .font(.hyper(14, .semibold))
                                    .frame(maxWidth: .infinity).padding(.vertical, 11)
                                    .background(RoundedRectangle(cornerRadius: 14).fill(Theme.ok.opacity(0.9)))
                                    .foregroundStyle(Theme.ground)
                            }
                            .buttonStyle(.plain))
                    }
                    bridgeCard
                    logsCard
                }
                .padding(.horizontal, Theme.inset)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
            .navigationBarHidden(true)
            .fullScreenCover(isPresented: $playing) {
                PlayerView(title: game?.name ?? String(localized: "Jeu"), gameID: game?.id, failure: chain.playFailure) {
                    if GameScreenController.debugPlayer || chain.playFailure != nil {
                        playing = false
                    } else {
                        Engine.quitGame { playing = false }
                    }
                }
                .onAppear { chain.play(game: game) }
            }
            .task {
                // A headless check for CI and for the simulator: launch with -bridgeTest and the
                // dlopen result is printed, then visible in the card.
                let args = ProcessInfo.processInfo.arguments
                if args.contains("-bridgeTest") { test() }
                if args.contains("-runChain"), !chain.running {
                    chain.start(game: game, container: input.map { URL(fileURLWithPath: $0.id) }, external: choice?.external)
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Outils de build").font(.hyper(28, .bold)).foregroundStyle(Theme.text)
            Text("Le socle garanti d'abord ; chaque accélération est un choix, jeu par jeu.")
                .font(.hyper(12)).foregroundStyle(Theme.muted)
            if let game {
                Text(engineLine(game))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Engine.engineEnv(word: game.flags).isEmpty ? Theme.dim : Theme.tint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var gamePicker: some View {
        Theme.card(
            HStack {
                Text("Jeu").font(.hyper(13)).foregroundStyle(Theme.muted)
                Spacer()
                Picker("Jeu", selection: Binding(
                    get: { selectedId ?? library.games.first?.id ?? "" },
                    set: { selectedId = $0 })) {
                    ForEach(library.games) { g in Text(g.name).tag(g.id) }
                }
                .pickerStyle(.menu).tint(Theme.text)
            })
    }

    // MARK: - Run

    private var whileRunning: some View {
        Group {
            if chain.running {
                Theme.card(
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: chain.stageFraction).tint(Theme.tint)
                        HStack {
                            Text(chain.stageCount > 0
                                 ? String(localized: "étape \(chain.stageIndex)/\(chain.stageCount) · \(chain.stageText)")
                                 : chain.stageText)
                                .font(.hyper(11)).foregroundStyle(Theme.muted)
                            Spacer()
                            Button {
                                chain.stop(cancel: true)
                            } label: {
                                Text("Annuler").font(.hyper(11, .semibold))
                                    .foregroundStyle(Theme.error)
                            }
                            .buttonStyle(.plain)
                        }
                    })
            }
        }
    }

    private var chainCard: some View {
        Theme.card(
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: Text("Chaîne"), caption: Text(verbatim: "ibuilder_run_chain"))

                if choices.isEmpty {
                    Text("Aucun fichier. Dépose un .nup, .nsp, .xci, .nsz ou .xcz dans games/ : la chaîne le lit elle-même, et le RomFS d'un .nsp/.xci y reste (DirectArchive).")
                        .font(.hyper(11)).foregroundStyle(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Picker("Entrée", selection: Binding(
                        get: { choice?.id ?? "" },
                        set: { inputPath = $0 })) {
                        ForEach(choices) { c in Text(c.label).tag(c.id) }
                    }
                    .pickerStyle(.menu).tint(Theme.text)
                }

                Button {
                    // Any card the library lists: a .nup is read as nup=, a .nsp/.xci/.nsz as nsp= (the
                    // chain detects the container; DirectArchive mounts its RomFS when it is in Documents).
                    chain.start(game: game,
                                container: input.map { URL(fileURLWithPath: $0.id) },
                                external: choice?.external)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill").font(.system(size: 11, weight: .bold))
                        Text("Lancer la chaîne").font(.hyper(13, .semibold))
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(chain.running ? Color.white.opacity(0.08) : Theme.tint.opacity(0.9)))
                    .foregroundStyle(chain.running ? Theme.dim : Theme.onAccent)
                }
                .buttonStyle(.plain)
                .disabled(chain.running)

                if !chain.lastResult.isEmpty {
                    Text(chain.lastResult)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.dim)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Text("Le traducteur branché est le pont NativeAOT (chargé en session Build uniquement) ; SPIRV-Cross, glslang et zsign passent par le shim C.")
                    .font(.hyper(11)).foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            })
    }

    /// What the toggles do in the engine, verbatim: the switch names it will receive, the flags that
    /// still have no switch, and the ones a dated decision closed.  "Écarté" is a verdict, not a
    /// postponement, so the two lists never mix.
    private func engineLine(_ game: GameEntry) -> String {
        let env = Engine.engineEnv(word: game.flags)
        let pending = Engine.unwiredFlags(word: game.flags)
        let closed = Engine.discardedFlags(word: game.flags)
        if env.isEmpty && pending.isEmpty && closed.isEmpty { return String(localized: "moteur : aucune accélération active") }
        var parts: [String] = []
        if !env.isEmpty { parts.append(String(localized: "moteur : \(env.map { "\($0.0)=\($0.1)" }.joined(separator: " "))")) }
        if !pending.isEmpty { parts.append(String(localized: "à câbler : \(pending.joined(separator: ", "))")) }
        if !closed.isEmpty { parts.append(String(localized: "écarté : \(closed.map(\.name).joined(separator: ", "))")) }
        return parts.joined(separator: " · ")
    }

    private func flagsCard(_ game: GameEntry) -> some View {
        Theme.card(
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: Text(verbatim: "HyperExperimentalFlags"), caption: Text(verbatim: "0x\(String(format: "%04x", game.flags))"))
                Text("Sans drapeau, le jeu tourne sur le socle garanti. Ces bits sont écrits dans hyperflags.tsv, à côté du jeu.")
                    .font(.hyper(11)).foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
                Text(engineLine(game))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.tint)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(Engine.flagsCatalogue.filter { $0.state == .wired || (game.flags & $0.bit != 0) }) { toggle in
                    VStack(alignment: .leading, spacing: 3) {
                        Toggle(isOn: Binding(
                            get: { game.flags & toggle.bit != 0 },
                            set: { library.setFlag(game: game, toggle: toggle, on: $0) })) {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(toggle.title).font(.hyper(13, .medium)).foregroundStyle(Theme.text)
                                    FlagBadge(state: toggle.state)
                                }
                                Text(toggle.detail).font(.hyper(10)).foregroundStyle(Theme.dim)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .toggleStyle(SwitchToggleStyle(tint: Theme.tint))
                        // A closed flag keeps its bit toggleable: turning it back off is legitimate,
                        // turning it on is inert — the line below says why, every time.
                        Text(toggle.statusLine)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(toggle.state.isDiscarded ? Theme.warn : Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 2)
                    }
                }
            })
    }

    private func cacheCard(_ game: GameEntry) -> some View {
        Theme.card(
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: "Cache de shaders")
                InfoRow(label: "Sous-dossier",
                        value: Engine.cacheDir(word: game.flags),
                        mono: true, tint: Theme.ok)
                Text("classic_v1 et bindless_v1 restent étanches (verrou #29), mais bindless tier 2 est écarté : aucun build ne choisit plus bindless_v1, le sous-dossier ne sert qu'aux fichiers écrits par une version antérieure.")
                    .font(.hyper(11)).foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            })
    }

    private var bridgeCard: some View {
        Theme.card(
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: Text("Traducteur de shaders"), caption: Text(verbatim: "NativeAOT · dlopen"))
                InfoRow(label: "Framework",
                        value: ShaderBridge.frameworkPresent ? "dans le bundle" : "absent",
                        tint: ShaderBridge.frameworkPresent ? Theme.ok : Theme.error)
                InfoRow(label: "État", value: ShaderBridge.shared.summary, mono: true, tint: Theme.dim)
                Text("Le pont .NET est embarqué mais jamais lié : dyld ne le charge pas au lancement, et il n'est ouvert que pendant un build.")
                    .font(.hyper(11)).foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    test()
                } label: {
                    HStack {
                        if testing { ProgressView().tint(Theme.text) }
                        Text(testing ? "Test…" : "Tester le pont (dlopen)")
                            .font(.hyper(13, .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.tint.opacity(0.85)))
                    .foregroundStyle(Theme.onAccent)
                }
                .buttonStyle(.plain)
                .disabled(testing)

                if let bridgeReport {
                    LogPane(title: "Résultat du test", source: .text(bridgeReport), maxLines: 40)
                }
            })
    }

    private var logsCard: some View {
        Theme.card(
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "Logs", caption: "ce run")
                LogPane(title: "ce run",
                        source: .text(chain.lines.isEmpty
                                      ? String(localized: "Les lignes du prochain run s'affichent ici ; les fichiers restent dans Documents.")
                                      : chain.lines.joined(separator: "\n")))
                LogPane(title: Text(verbatim: "pipeline.stages.log"), source: .file("pipeline.stages.log"))
                LogPane(title: Text(verbatim: "gameapp.chain.log"), source: .file("gameapp.chain.log"))
                // The guest's own stdout/stderr: when a game quits or dies at boot, this is where
                // the host says why.
                LogPane(title: Text(verbatim: "gameapp.guest.log"), source: .file("gameapp.guest.log"))
            })
    }

    private func test() {
        testing = true
        bridgeReport = nil
        Task.detached {
            let bridge = ShaderBridge.shared
            let ok = bridge.load()
            var lines: [String] = []
            lines.append("dlopen : \(ok ? "ok" : "échec")")
            if let v = bridge.version { lines.append("version : \(v)") }
            if let e = bridge.lastError { lines.append("erreur : \(e)") }
            if ok {
                // A deliberately invalid job file: the point is that the export runs, answers,
                // and hands its stderr back — not that a shader is translated.
                let t = bridge.translate(arguments: [
                    "dmsh_xlate", "/nonexistent/jobs.json", NSTemporaryDirectory(),
                ])
                lines.append("translate rc=\(t.rc)")
                if !t.stdout.isEmpty { lines.append("stdout: \(t.stdout.prefix(400))") }
                if !t.stderr.isEmpty { lines.append("stderr: \(t.stderr.prefix(400))") }
            }
            let report = lines.joined(separator: "\n")
            print("[ibuildernx] bridge test:\n\(report)")
            await MainActor.run {
                bridgeReport = report
                testing = false
            }
        }
    }
}

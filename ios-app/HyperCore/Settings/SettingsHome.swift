import MessageUI
import SwiftUI
import UniformTypeIdentifiers

/// Réglages tab, in the reference app's order: four tiles, the storage bar, the BUILD group, SOURCES,
/// DIAGNOSTICS, a footer.  Everything the previous Réglages held (storage, signature, profils en ligne, the
/// Memoryless card, the saves, the certificate import) is the « Avancé » row.
struct SettingsHome: View {
    var isActive: Bool = true
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var chain: ChainRunner
    @EnvironmentObject private var sources: SourceStore
    @EnvironmentObject private var shelf: Shelf
    @ObservedObject private var optimizeRequest = StorageOptimizeRequest.shared
    @ObservedObject private var prep = ShaderPrep.shared
    @State private var page: String?
    @State private var parallel = AppSettings.bool("parallel_shaders", default: true)
    @State private var lowPerf = AppSettings.bool("low_performance", default: false)
    @State private var optimized = AppSettings.bool("xlate_optimized", default: false)
    @State private var fast = AppSettings.bool("fast_build", default: false)
    @State private var gentleBg = AppSettings.bool("build_gentle_bg", default: false)
    @State private var keepCache = AppSettings.bool("shader_cache_keep", default: false)
    @State private var adaptiveThermal = AppSettings.bool("adaptive_thermal", default: false)
    @State private var fastBootMode = AppSettings.string("fast_boot_shaders") ?? "off"
    @State private var minifyAndDedup = AppSettings.bool("shader_minify", default: false)
    @State private var shaderCarve = AppSettings.bool("shader_carve", default: false)
    @State private var gameHUD = AppSettings.bool("game_hud", default: false)
    @State private var pipelinedPrep = AppSettings.bool("pipelined_metal_prep", default: false)
    @State private var autoOvernightPrep = AppSettings.bool("auto_overnight_prep", default: false)
    @State private var singleFileCas = AppSettings.bool("shader_single_file_cas", default: true)
    @State private var airEmit = AppSettings.bool("shader_air_emit", default: true)
    @State private var autoShaderPrep = AppSettings.bool("auto_shader_prep", default: true)
    @State private var shaderPull = AppSettings.bool("shader_pull", default: false)
    @State private var appleTurbo = AppSettings.bool("apple_silicon_turbo", default: false)
    @State private var mirrorEnabled = AppSettings.bool("shader_pack_mirror_enabled", default: false)
    @State private var mirrorURL = AppSettings.string("shader_pack_mirror_url") ?? ""
    @State private var autoSaveSourceId = AppSettings.string(AutoSaveSync.sourceKey) ?? ""
    @State private var shaderSyncSourceId = AppSettings.string(ShaderPackSyncLogic.settingKey) ?? ""
    @State private var buildAdvancedOpen = false
    @State private var buildExperimentalOpen = false
    @State private var notify = UIPrefs.notifyOnBuildEnd
    @State private var impactBadges = AppSettings.bool("perf_impact_badges", default: true)
    @State private var quitClosesApp = UIPrefs.quitClosesApp
    @State private var storage = StorageBar()
    /// the app language chosen in the « Langue » row (nil: « Système »), and whether the running app still shows another one
    @State private var appLanguageChoice = AppLanguageLogic.choice(UserDefaults.standard.string(forKey: AppLanguageLogic.choiceKey))
    @State private var appLanguagePending = false
    @State private var identity = -1
    @State private var info = ibuilder_address_space()
    @State private var haveInfo = false
    @State private var confirmClear = false
    @State private var shaderCache: Int64 = 0
    @State private var confirmShow = false
    @State private var shareURL: URL?
    @State private var airMailPayload: AirReportStore.Payload?
    @State private var buildingAirReport = false
    @State private var note = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Réglages").font(Theme.display(28, .bold)).foregroundStyle(Theme.text)
                    if SigningInspector.current.hasMismatch || SigningInspector.current.isWildcard {
                        Banner(text: "Profil décalé : le sélecteur copie au lieu d'ouvrir sur place", level: .warn, symbol: "exclamationmark.triangle.fill") {
                            GamesFolder.shared.openInFiles()
                        }
                    }
                    tiles
                    storageCard
                    buildGroup
                    sourcesCard
                    diagnostics
                    Text("Tes propres jeux et clés uniquement. Rien n'est inclus ni envoyé, sauf les sources NAS/iCloud que tu actives.")
                        .font(Theme.body(12)).foregroundStyle(Theme.dim)
                    if !note.isEmpty { Text(note).font(Theme.body(12)).foregroundStyle(Theme.ok) }
                }
                .padding(.horizontal, Theme.inset).padding(.top, 8).padding(.bottom, 24)
                .frame(maxWidth: 700).frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
            .background(Theme.ground.ignoresSafeArea())
            .preferredColorScheme(.dark)
            // Inside the stack, not only around it: the NavigationStack is hosted by UIKit and an
            // `.accessibilityHidden` set outside it does not reach its content, so VoiceOver read this tab
            // from under Bibliothèque/Build (the tabs stay mounted, RootView).
            .accessibilityHidden(!isActive)
            .navigationBarHidden(true)
            .navigationDestination(item: $page) { p in
                Group {
                    switch p {
                    case "sources": SourcesPage()
                    case "cles": KeysPage()
                    case "stockage": StoragePage()
                    case "labo": EngineLabView()
                    case "pourquoi": WhyView()
                    default: EmptyView()
                    }
                }
                .accessibilityHidden(!isActive) // a pushed page too (same reason as above)
            }
        }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .identityDidChange)) { _ in reload() }
        .onChange(of: isActive) { _, active in if active { reload() } }
        .onChange(of: showAdvanced) { _, shown in if !shown { reload() } }
        .onChange(of: optimizeRequest.pending, initial: true) { _, asked in if asked { showAdvanced = true } }
        .onChange(of: chain.runEndCount) { _, _ in reload() }
        .onChange(of: library.freeBytes) { _, _ in reload() }
        .onChange(of: sources.sources) { _, _ in validateAutoSaveTarget() }
        .onChange(of: shelf.settingsPage) { _, p in if let p { page = p; shelf.settingsPage = nil } }
        .task { if let p = shelf.settingsPage { page = p; shelf.settingsPage = nil } }
        .sheet(isPresented: $showAdvanced) { ToolsSheet { SettingsView().environmentObject(library) } }
        .sheet(isPresented: $showLog) { BuildLogSheet().environmentObject(chain) }
        .sheet(item: $shareURL) { ShareSheet(url: $0) }
        .sheet(item: $airMailPayload) { MailComposerSheet(payload: $0) }
        .alert("Vider le cache de shaders ?", isPresented: $confirmClear) {
            Button("Vider", role: .destructive) {
                // the state may have changed while the confirmation was up
                guard !busy else {
                    note = String(localized: "Un build, un jeu ou une préparation de shaders est en cours : rien n'est vidé.")
                    return
                }
                let n = Storage.clearShaderCache(); note = String(localized: "Cache libéré : \(byteText(n))"); reload()
            }
            Button("Annuler", role: .cancel) {}
        } message: { Text("Libère \(byteText(shaderCache)). Les jeux déjà construits gardent leurs shaders ; les prochains builds retraduisent chaque shader.") }
        .alert("Remontrer les jeux masqués ?", isPresented: $confirmShow) {
            Button("Les remontrer") { shelf.showHidden() }
            Button("Annuler", role: .cancel) {}
        }
    }

    /// Same rule as the storage page (G-1.27): a build, a game or a shader preparation reads the shader cache, so it is not emptied under them.
    private var busy: Bool { prep.busyElsewhere || prep.current != nil || RunJournal.running }
    @State private var showAdvanced = false
    @State private var showLog = false

    // MARK: Tiles

    private var tiles: some View {
        let cols = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
        return LazyVGrid(columns: cols, spacing: 12) {
            tile(String(localized: "Clés"), "key.fill", library.keysPresent ? String(localized: "Importées") : String(localized: "Manquantes"), library.keysPresent ? Theme.ok : Theme.error,
                 library.keysPresent ? String(localized: "prod.keys, sur cet \(DeviceCompat.deviceWord) seulement") : String(localized: "Touche pour importer ton prod.keys")) { page = "cles" }
            let certWarn = SigningInspector.current.isExpired || SigningInspector.current.isExpiringSoon
            let certNote: String = {
                if let exp = SigningInspector.current.expirationSummary, certWarn {
                    return String(localized: "Profil : \(exp)")
                }
                return identity == 1 ? String(localized: "Pour jouer dans iBuilderNX") : String(localized: "Utile seulement pour jouer dans iBuilderNX : sans lui, un build s'exporte")
            }()
            tile(String(localized: "Certificat"), "checkmark.seal.fill", identityText, certWarn ? Theme.warn : (identity == 1 ? Theme.ok : Theme.muted),
                 certNote) { showAdvanced = true }
            let availBytes = ibuilder_available_bytes()
            tile(String(localized: "Mémoire étendue"), "memorychip.fill", haveInfo ? (info.increased_memory == 1 ? String(localized: "Oui") : String(localized: "Non")) : "—",
                 haveInfo && info.increased_memory == 1 ? Theme.ok : Theme.warn,
                 availBytes > 0 ? String(localized: "Ce qu'iOS laisse au jeu : \(byteText(availBytes))") : String(localized: "Ce qu'iOS laisse au jeu")) { page = "cles" }
            tile(String(localized: "Adressage étendu"), "gauge.with.dots.needle.67percent", haveInfo ? byteText(Int64(info.largest)) : "—", haveInfo && info.extended == 1 ? Theme.ok : Theme.accent,
                 haveInfo ? (info.extended == 1 ? String(localized: "Plus grand trou : EVA oui") : String(localized: "Plus grand trou : EVA non")) : String(localized: "Indisponible ici")) { page = "cles" }
        }
    }

    /// The certificate tile's value, from the status `gameapp_identity_status` gave (1 in the Keychain, 0 not imported, else unreadable).
    private var identityText: String {
        identity == 1 ? String(localized: "Dans le Keychain") : identity == 0 ? String(localized: "Non importé") : identity < 0 ? "—" : String(localized: "Illisible")
    }

    /// The four strings are already localized (or data): shown as they are.
    private func tile(_ head: String, _ symbol: String, _ value: String, _ tone: Color, _ note: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(tone)
                    Text(verbatim: head.uppercased()).font(Theme.body(11, .semibold)).foregroundStyle(Theme.muted)
                }
                Text(verbatim: value).font(Theme.display(17, .semibold)).foregroundStyle(tone)
                Text(verbatim: note).font(Theme.body(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            .padding(14).frame(maxWidth: .infinity, minHeight: 100, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(tone.opacity(0.24), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: Storage

    struct StorageBar {
        var games: Int64 = 0, builds: Int64 = 0, shaders: Int64 = 0, apps: Int64 = 0, free: Int64 = 0, total: Int64 = 0
    }

    private var storageCard: some View {
        Button { page = "stockage" } label: {
            Theme.card(VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Stockage").font(Theme.body(13, .semibold)).foregroundStyle(Theme.text)
                    Spacer()
                    HStack(spacing: 4) {
                        Text(storage.total > 0 ? "\(byteText(storage.free)) libres sur \(byteText(storage.total))" : "\(byteText(library.freeBytes)) libres")
                            .font(Theme.body(12, .semibold)).foregroundStyle(Theme.muted)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.dim)
                    }
                }
                GeometryReader { g in
                    let total = Double(max(storage.total, 1))
                    let parts: [(Int64, Color)] = [(storage.games, Theme.accent), (storage.builds, Theme.ok), (storage.shaders, Theme.text.opacity(0.6)),
                                                   (storage.apps, Theme.text.opacity(0.34)), (storage.free, Color.white.opacity(0.16))]
                    HStack(spacing: 2) {
                        ForEach(Array(parts.enumerated()), id: \.offset) { _, p in
                            if p.0 > 0 { RoundedRectangle(cornerRadius: 2).fill(p.1).frame(width: max(3, g.size.width * Double(p.0) / total)) }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .frame(height: 8)
                FlowLegend(items: [(String(localized: "Jeux"), byteText(storage.games), Theme.accent), (String(localized: "Builds"), byteText(storage.builds), Theme.ok),
                                   (String(localized: "Shaders"), byteText(storage.shaders), Theme.text.opacity(0.6))]
                           + (storage.apps > 0 ? [(String(localized: "Exports"), byteText(storage.apps), Theme.text.opacity(0.34))] : [])
                           + [(String(localized: "Libre"), byteText(storage.free), Color.white.opacity(0.4))])
            })
        }
        .buttonStyle(.plain)
    }

    // MARK: Build group

    private var buildGroup: some View {
        let curPace = buildPaceSelection.wrappedValue
        return VStack(alignment: .leading, spacing: 10) {
            SectionLabel(title: "Moteur de Build")
            GroupCard {
                Button { applyRecommendedBuildSettings() } label: {
                    ListRow(title: "Appliquer les réglages recommandés", symbol: "wand.and.stars", chevron: false,
                            caption: "Cadence équilibrée, cache conservé et gouverneur thermique activés ; options expérimentales coupées.")
                }.buttonStyle(.plain)
                Hairline()
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("Cadence de build").font(Theme.body(14, .medium)).foregroundStyle(Theme.text)
                        InfoHintButton(
                            title: "Cadence de build",
                            message: "Doux : 1–2 tâches sur les cœurs éco, continue en arrière-plan. Équilibré : tous les cœurs (recommandé). Rapide : priorité haute (plus chaud)."
                        )
                    }
                    HStack(spacing: 8) {
                        ForEach([
                            ("gentle", "wind", String(localized: "Doux")),
                            ("balanced", "scalemass", String(localized: "Équilibré")),
                            ("fast", "bolt.fill", String(localized: "Rapide")),
                        ], id: \.0) { key, symbol, label in
                            let on = curPace == key
                            Button { buildPaceSelection.wrappedValue = key } label: {
                                VStack(spacing: 5) {
                                    Image(systemName: symbol)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(on ? Theme.accent : Theme.muted)
                                    HStack(spacing: 3) {
                                        Text(label)
                                            .font(Theme.body(12, .semibold))
                                            .foregroundStyle(on ? Theme.text : Theme.muted)
                                        if on {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 10, weight: .bold))
                                                .foregroundStyle(Theme.accent)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(on ? Theme.accent.opacity(0.14) : Theme.ground)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .strokeBorder(on ? Theme.accent.opacity(0.7) : Theme.line, lineWidth: 1)
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                Hairline()
                switchRow("Compilateur AIR automatique", "Compile chaque shader compatible en binaire AIR (.metallib) et bascule automatiquement en .metal sur les autres. Plus rapide au lancement et sans compilation en jeu.", $airEmit) { AppSettings.set("shader_air_emit", bool: $0) }
                Hairline()
                switchRow("Préparer les shaders .metal après le build", "Si le compilateur AIR n'a pas pu tout couvrir, prépare automatiquement le reliquat .metal en arrière-plan dès la fin du build.", $autoShaderPrep) { AppSettings.set("auto_shader_prep", bool: $0) }
                Hairline()
                switchRow("Garder le cache de traduction", "Un rebuild réutilise les shaders déjà traduits au lieu de tout retraduire (Ocarina sur Mac : 1 042 s → 41 s). Occupe jusqu'à 4 Go, les plus anciens sont retirés d'abord.", $keepCache) { AppSettings.set("shader_cache_keep", bool: $0) }
                Hairline()
                VStack(alignment: .leading, spacing: 6) {
                    Segmented(label: "Shaders construits avant le premier lancement",
                              caption: "Les shaders qui manquent se traduisent pendant la partie. S'applique au prochain build.",
                              options: [("off", "Tous"), ("seen", "Essentiels"), ("no_effects", "Sans effets")],
                              selection: Binding(get: { fastBootMode }, set: { fastBootMode = $0; AppSettings.set("fast_boot_shaders", string: $0) }))
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                Hairline()
                switchRow("Me prévenir à la fin d'un build", "Une notification quand un build ou la file se termine. iOS demande l'autorisation la première fois.", $notify) { on in
                    if on { BuildQueue.requestPermission { ok in notify = ok; UIPrefs.notifyOnBuildEnd = ok } } else { UIPrefs.notifyOnBuildEnd = false }
                }
                Hairline()
                switchRow("Estimations d'impact des réglages", "Sur la fiche d'un jeu, trois pastilles (images par seconde, chauffe, mémoire) estiment l'effet de ses réglages. Ce sont des ordres de grandeur, pas des mesures.", $impactBadges) { AppSettings.set("perf_impact_badges", bool: $0) }
                Hairline()
                switchRow("Fermer l'app en quittant un jeu", "Désactivé : Quitter arrête le jeu et te ramène dans iBuilderNX (rouvrir l'app pour lancer un autre jeu). Activé : Quitter ferme l'app, comme avant.", $quitClosesApp) { UIPrefs.quitClosesApp = $0 }
                Hairline()
                HStack {
                    Text("Cache de shaders : \(byteText(shaderCache))").font(Theme.display(16, .medium)).foregroundStyle(Theme.text)
                    Spacer()
                    Button("Vider") { confirmClear = true }.font(Theme.body(14, .medium)).foregroundStyle(Theme.muted)
                        .padding(.horizontal, 14).frame(height: 32).background(Capsule().fill(Theme.raised)).disabled(shaderCache == 0 || busy)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                Hairline()
                Button { withAnimation(.easeInOut(duration: 0.2)) { buildAdvancedOpen.toggle() } } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Options avancées du build").font(Theme.display(16, .medium)).foregroundStyle(Theme.text)
                            Text("Chauffe, taille des shaders, cache et miroir").font(Theme.body(12)).foregroundStyle(Theme.muted)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: buildAdvancedOpen ? "chevron.up" : "chevron.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.dim)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 13).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings-build-advanced")
                if buildAdvancedOpen {
                    Hairline()
                    switchRow("Gouverneur thermique", "Ralentit le build dès que l'\(DeviceCompat.deviceWord) chauffe (moins de tâches, petites pauses) au lieu de rester à pleine vitesse. Activé ou non, le build attend si l'\(DeviceCompat.deviceWord) devient critique. S'applique au prochain build.", $adaptiveThermal) { AppSettings.set("adaptive_thermal", bool: $0) }
                    Hairline()
                    switchRow("Barre de diagnostic en jeu", "La barre en haut de l'écran pendant la partie : temps GPU, thermique, chemin MetalFX et état de CoolBoost. Éteinte par défaut ; le compteur d'images par seconde a son propre réglage. Un toucher en jeu affiche aussi un bouton pour la masquer ou la montrer.", $gameHUD) { AppSettings.set("game_hud", bool: $0) }
                    Hairline()
                    switchRow("Réduire la taille des shaders", "Allège le code des shaders et partage les variantes identiques : plus de shaders tiennent dans le cache de Metal. S'applique au prochain build.", $minifyAndDedup) { on in
                        AppSettings.set("shader_minify", bool: on)
                        AppSettings.set("shader_dedup", bool: on)
                    }
                    Hairline()
                    switchRow("Pré-chauffe nocturne sur chargeur", "Planifie automatiquement la pré-compilation Metal la nuit sur secteur quand l'\(DeviceCompat.deviceWord) est froid.", $autoOvernightPrep) { AppSettings.set("auto_overnight_prep", bool: $0) }
                    Hairline()
                    switchRow("Cache de traduction en deux fichiers", "Au lieu d'environ 42 000 petits fichiers : les scans d'iOS sont plus rapides. S'applique au prochain build.", $singleFileCas) { AppSettings.set("shader_single_file_cas", bool: $0) }
                    Hairline()
                    switchRow("Shaders hybrides Metal 4 (_bp)", "Génère les variantes de secours (_bp, +27 % de taille et de temps de build) nécessaires au mode « Complet » des Pipelines Metal 4. Laisse désactivé pour le mode « Bases ». S'applique au prochain build.", $shaderPull) { AppSettings.set("shader_pull", bool: $0) }
                    Hairline()
                    mirrorRow
                }
                Hairline()
                Button { withAnimation(.easeInOut(duration: 0.2)) { buildExperimentalOpen.toggle() } } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Expérimental (build)").font(Theme.display(16, .medium)).foregroundStyle(Theme.warn)
                            Text("Turbo Apple Silicon, traducteur optimisé").font(Theme.body(12)).foregroundStyle(Theme.muted)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: buildExperimentalOpen ? "chevron.up" : "chevron.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.dim)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 13).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings-build-experimental")
                if buildExperimentalOpen {
                    Hairline()
                    Label("Options expérimentales de compilation : peuvent allonger le build ou provoquer des erreurs graphiques.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(Theme.body(11, .medium))
                        .foregroundStyle(Theme.warn)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                    Hairline()
                    switchRow("Turbo Apple Silicon (expérimental)", "Réécrit les boucles atomiques et active aussi la réduction des shaders et la pré-compilation Metal en parallèle. Gain non mesuré. S'applique au prochain build.", $appleTurbo) { on in
                        AppSettings.set("apple_silicon_turbo", bool: on)
                        if on {
                            minifyAndDedup = true
                            pipelinedPrep = true
                            AppSettings.set("shader_minify", bool: true)
                            AppSettings.set("shader_dedup", bool: true)
                            AppSettings.set("pipelined_metal_prep", bool: true)
                        }
                    }
                    Hairline()
                    switchRow("Traducteur optimisé (expérimental)", "Shaders plus petits et plus rapides, mais un jeu construit avec peut avoir des erreurs graphiques. S'applique au prochain build ; coupe-le et reconstruis si un jeu est abîmé.", $optimized) { AppSettings.set("xlate_optimized", bool: $0) }
                    Hairline()
                    switchRow("Pré-compilation Metal en parallèle", "Prépare les shaders prioritaires sur le GPU pendant que le CPU traduit le reste. Gain non mesuré.", $pipelinedPrep) { AppSettings.set("pipelined_metal_prep", bool: $0) }
                    Hairline()
                    switchRow("Recherche générique de shaders (expérimental)", "Automatique par défaut quand le format des shaders d'un jeu n'est pas reconnu. Activer cette option force la recherche octet par octet sur tous les fichiers non ouverts, même pour les formats connus (build plus long). S'applique au prochain build.", $shaderCarve) { AppSettings.set("shader_carve", bool: $0) }
                }
            }
        }
    }

    private var buildPaceSelection: Binding<String> {
        Binding(
            get: {
                MergedSettings.BuildPaceMode.read(
                    gentleBg: gentleBg,
                    lowPerf: lowPerf,
                    parallel: parallel,
                    fast: fast
                ).rawValue
            },
            set: { raw in
                guard let mode = MergedSettings.BuildPaceMode(rawValue: raw) else { return }
                let v = MergedSettings.BuildPaceMode.values(for: mode)
                gentleBg = v.gentleBg
                lowPerf = v.lowPerf
                parallel = v.parallel
                fast = v.fast
                AppSettings.set("build_gentle_bg", bool: v.gentleBg)
                AppSettings.set("low_performance", bool: v.lowPerf)
                AppSettings.set("parallel_shaders", bool: v.parallel)
                AppSettings.set("fast_build", bool: v.fast)
                ibuilder_set_gentle_build(v.gentleBg ? 1 : 0)
                ibuilder_set_fast_build(v.fast ? 1 : 0)
            }
        )
    }

    private var mirrorRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { mirrorEnabled }, set: {
                mirrorEnabled = $0
                AppSettings.set("shader_pack_mirror_enabled", bool: $0)
            })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Dépôt de packs de shaders (.shaders.tar)").font(Theme.display(16, .medium)).foregroundStyle(Theme.text)
                    Text("Télécharge un pack déjà traduit depuis ton serveur HTTPS (avec son fichier .sha256, obligatoire) avant de lancer la traduction sur l'\(DeviceCompat.deviceWord).")
                        .font(Theme.body(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(Theme.accent)
            if mirrorEnabled {
                TextField("https://exemple.local/shaders/", text: $mirrorURL)
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(Theme.text)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.ground))
                    .onSubmit { AppSettings.set("shader_pack_mirror_url", string: mirrorURL.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .onChange(of: mirrorURL) { _, v in AppSettings.set("shader_pack_mirror_url", string: v.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
        }
        .padding(16)
    }

    private func switchRow(_ title: LocalizedStringKey, _ caption: LocalizedStringKey, _ value: Binding<Bool>, _ onChange: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Text(title).font(Theme.body(15, .medium)).foregroundStyle(Theme.text)
                InfoHintButton(title: title, message: caption)
            }
            Spacer(minLength: 4)
            Toggle("", isOn: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = $0; onChange($0) }))
                .labelsHidden()
                .toggleStyle(SwitchToggleStyle(tint: Theme.accent))
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
    }

    // MARK: Sources

    private var sourcesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(title: "Sources")
            GroupCard {
                ForEach(sources.sources) { s in
                    Button { page = "sources" } label: {
                        ListRow(title: Text(verbatim: s.kind == .lan ? String(localized: "Réseau local") : s.kind == .sftp ? String(localized: "NAS (SFTP)") : s.kind == .webdav ? String(localized: "WebDAV") : s.location),
                                value: Text(verbatim: s.count == 1 ? String(localized: "\(s.name) · 1 jeu") : String(localized: "\(s.name) · \(s.count) jeux")),
                                symbol: s.kind == .lan ? "network" : s.kind == .sftp ? "externaldrive.connected.to.line.below" : s.kind == .webdav ? "globe" : "icloud")
                    }.buttonStyle(.plain)
                    Hairline()
                }
                if !UIPrefs.hidden.isEmpty {
                    Button { confirmShow = true } label: { ListRow(title: "Masqués de la bibliothèque", value: "\(UIPrefs.hidden.count) · les remontrer", symbol: "eye.slash") }.buttonStyle(.plain)
                    Hairline()
                }
                Button { page = "sources" } label: {
                    ListRow(title: "Ajouter une source", value: sources.sources.isEmpty ? "WebDAV, NAS (SFTP), iCloud, dossier" : nil, symbol: "plus")
                }.buttonStyle(.plain)
                // shown while a source is chosen even when none is usable now: its « (indisponible) » line is reachable and « Désactivé » can be picked
                if !UploadStore.shared.targets.isEmpty || !autoSaveSourceId.isEmpty {
                    Hairline()
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.triangle.2.circlepath.icloud")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Theme.muted)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sauvegarde auto des parties").font(Theme.body(15, .medium)).foregroundStyle(Theme.text)
                            Text("Envoie les nouvelles copies de sauvegarde vers ta NAS ou un dossier.")
                                .font(Theme.body(12)).foregroundStyle(Theme.muted)
                        }
                        Spacer(minLength: 8)
                        Picker("", selection: $autoSaveSourceId) {
                            Text("Désactivé").tag("")
                            ForEach(UploadStore.shared.targets) { t in
                                Text(verbatim: t.name).tag(t.id)
                            }
                            // a chosen source that is unusable for now (host key forgotten, password missing…) stays chosen: it is shown, not erased
                            if !autoSaveSourceId.isEmpty, !UploadStore.shared.targets.contains(where: { $0.id == autoSaveSourceId }),
                               let unusable = sources.sources.first(where: { $0.id == autoSaveSourceId }) {
                                Text("\(unusable.name) (indisponible)").tag(unusable.id)
                            }
                        }
                        .labelsHidden()
                        .tint(Theme.accent)
                        .onChange(of: autoSaveSourceId) { _, value in
                            AppSettings.set(AutoSaveSync.sourceKey, string: value)
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 11)
                }
                let nasTargets = UploadStore.shared.targets.filter { $0.kind == .sftp }
                if !nasTargets.isEmpty || !shaderSyncSourceId.isEmpty {
                    Hairline()
                    HStack(spacing: 10) {
                        Image(systemName: "cpu")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Theme.muted)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Synchroniser les packs de shaders sur le NAS").font(Theme.body(15, .medium)).foregroundStyle(Theme.text)
                            Text("Envoie le pack de shaders de chaque jeu construit vers ta NAS, et le récupère avant de traduire les shaders sur un autre appareil ou après une réinstallation.")
                                .font(Theme.body(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Picker("", selection: $shaderSyncSourceId) {
                            Text("Désactivé").tag("")
                            ForEach(nasTargets) { t in
                                Text(verbatim: t.name).tag(t.id)
                            }
                            if !shaderSyncSourceId.isEmpty, !nasTargets.contains(where: { $0.id == shaderSyncSourceId }),
                               let unusable = sources.sources.first(where: { $0.id == shaderSyncSourceId }) {
                                Text("\(unusable.name) (indisponible)").tag(unusable.id)
                            }
                        }
                        .labelsHidden()
                        .tint(Theme.accent)
                        .onChange(of: shaderSyncSourceId) { _, value in
                            AppSettings.set(ShaderPackSyncLogic.settingKey, string: value)
                            if !value.isEmpty, AppSettings.string("shader_cache_keep") == nil {
                                keepCache = true
                                AppSettings.set("shader_cache_keep", bool: true)
                            }
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 11)
                }
            }
        }
    }

    // MARK: Diagnostics

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(title: "Diagnostics")
            GroupCard {
                // The app's language: « Système » (iOS's list, as Réglages › iBuilderNX › Langue sets it) or one of the four shipped, written to the
                // app's own `AppleLanguages` (docs/LOCALIZATION.md); `Bundle.main` reads it at launch, so a change shows after a relaunch.
                Menu {
                    Button { setAppLanguage(nil) } label: {
                        if appLanguageChoice == nil { Label("Système", systemImage: "checkmark") } else { Text("Système") }
                    }
                    ForEach(AppLanguageLogic.codes, id: \.self) { code in
                        Button { setAppLanguage(code) } label: {
                            if appLanguageChoice == code { Label(AppLanguageLogic.ownName(code), systemImage: "checkmark") } else { Text(verbatim: AppLanguageLogic.ownName(code)) }
                        }
                    }
                    Divider()
                    Button { Self.openLanguageSettings() } label: { Label("Réglages iOS de l'app", systemImage: "gear") }
                } label: {
                    ListRow(title: "Langue", value: appLanguageValue, symbol: "globe", chevron: true,
                            caption: appLanguagePending ? "Ferme puis rouvre l'app pour changer de langue." : "La langue de l'app ; « Système » suit celle de l'iPhone.")
                }
                .buttonStyle(.plain).accessibilityIdentifier("settings-language")
                Hairline()
                Button { page = "cles" } label: { ListRow(title: "Cet \(DeviceCompat.deviceWord)", value: "clés, certificat, mémoire", symbol: DeviceCompat.deviceSymbol) }.buttonStyle(.plain)
                Hairline()
                Button { showLog = true } label: { ListRow(title: "Logs", value: chain.lines.isEmpty ? nil : (chain.lines.count == 1 ? String(localized: "1 ligne") : String(localized: "\(chain.lines.count) lignes")), symbol: "doc.text") }.buttonStyle(.plain)
                Hairline()
                Button { shareLogs() } label: { ListRow(title: "Partager les logs", symbol: "square.and.arrow.up") }.buttonStyle(.plain)
                Hairline()
                Button { sendAirReport() } label: {
                    ListRow(title: "Envoyer le rapport AIR",
                            value: buildingAirReport ? "…" : nil,
                            symbol: "envelope",
                            caption: "Statistiques .metallib et replis .metal par jeu, sans données privées.")
                }.buttonStyle(.plain).disabled(buildingAirReport).accessibilityIdentifier("settings-air-report")
                Hairline()
                Button { showAdvanced = true } label: { ListRow(title: "Avancé", value: "stockage, signature, preuves", symbol: "slider.horizontal.3") }.buttonStyle(.plain)
                Hairline()
                Button { page = "pourquoi" } label: { ListRow(title: "Pourquoi ?", value: "moteur choisi, lancements, fins de partie", symbol: "questionmark.bubble") }.buttonStyle(.plain)
                Hairline()
                Button { page = "labo" } label: { ListRow(title: "Labo moteur", value: "fonctions exportées, réglages en jeu", symbol: "cpu") }.buttonStyle(.plain)
                Hairline()
                ListRow(title: "Diagnostics cachés", value: "dossier .diag de l'app", chevron: false)
                Hairline()
                ListRow(title: "Version", value: Self.versionText, chevron: false)
            }
        }
    }

    // MARK: Language

    /// The language the app runs in (the one `Bundle.main` resolved among en / fr / es / zh-Hans), written in that language: « English »,
    /// « Français », « Español », « 简体中文 ».
    private static var currentLanguageName: String {
        let code = Bundle.main.preferredLocalizations.first ?? "en"
        return Locale(identifier: code).localizedString(forIdentifier: code)?.localizedCapitalized ?? code
    }

    /// « 1.0 (12) »: data, shown as it is.
    private static var versionText: String {
        "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))"
    }

    /// The row's value: the chosen language, or « Système (Français) ».
    private var appLanguageValue: String {
        if let c = appLanguageChoice { return AppLanguageLogic.ownName(c) }
        return String(localized: "Système (\(Self.currentLanguageName))")
    }

    /// The choice is written: `AppleLanguages` of the app's own domain (removed for « Système »: iOS's list shows through again).
    private func setAppLanguage(_ code: String?) {
        let d = UserDefaults.standard
        if let list = AppLanguageLogic.appleLanguages(for: code) {
            d.set(list, forKey: AppLanguageLogic.defaultsKey)
            d.set(code, forKey: AppLanguageLogic.choiceKey)
        } else {
            d.removeObject(forKey: AppLanguageLogic.defaultsKey)
            d.removeObject(forKey: AppLanguageLogic.choiceKey)
        }
        appLanguageChoice = AppLanguageLogic.choice(code)
        let system = (d.array(forKey: AppLanguageLogic.defaultsKey) as? [String]) ?? Locale.preferredLanguages
        appLanguagePending = AppLanguageLogic.needsRelaunch(choice: appLanguageChoice,
                                                             running: Bundle.main.preferredLocalizations.first ?? "en", system: system)
    }

    private static func openLanguageSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    // MARK: Actions

    private func applyRecommendedBuildSettings() {
        parallel = true
        lowPerf = false
        fast = false
        gentleBg = false
        keepCache = true
        fastBootMode = "off"
        adaptiveThermal = true
        airEmit = true
        autoShaderPrep = true
        shaderPull = false
        singleFileCas = true
        minifyAndDedup = false
        pipelinedPrep = false
        appleTurbo = false
        optimized = false
        shaderCarve = false

        AppSettings.set("parallel_shaders", bool: true)
        AppSettings.set("low_performance", bool: false)
        AppSettings.set("fast_build", bool: false)
        ibuilder_set_fast_build(0)
        AppSettings.set("build_gentle_bg", bool: false)
        ibuilder_set_gentle_build(0)
        AppSettings.set("shader_cache_keep", bool: true)
        AppSettings.set("fast_boot_shaders", string: "off")
        AppSettings.set("adaptive_thermal", bool: true)
        AppSettings.set("shader_air_emit", bool: true)
        AppSettings.set("auto_shader_prep", bool: true)
        AppSettings.set("shader_pull", bool: false)
        AppSettings.set("shader_single_file_cas", bool: true)
        AppSettings.set("shader_minify", bool: false)
        AppSettings.set("shader_dedup", bool: false)
        AppSettings.set("pipelined_metal_prep", bool: false)
        AppSettings.set("apple_silicon_turbo", bool: false)
        AppSettings.set("xlate_optimized", bool: false)
        AppSettings.set("shader_carve", bool: false)
        note = String(localized: "Réglages recommandés appliqués.")
    }

    /// Forgets the auto-save destination only when its source was deleted.  A source that is merely unusable for now (its SFTP host key was
    /// forgotten, its password is missing) keeps the choice: `AutoSaveSync` skips it until it is usable again.
    /// The same rule for the shader-pack NAS sync (`ShaderPackSync` skips an unusable source the same way).
    private func validateAutoSaveTarget() {
        autoSaveSourceId = validatedSourceChoice(AutoSaveSync.sourceKey)
        shaderSyncSourceId = validatedSourceChoice(ShaderPackSyncLogic.settingKey)
    }

    /// A source id saved under `key`, forgotten (and returned empty) only when that source was deleted.
    private func validatedSourceChoice(_ key: String) -> String {
        let saved = AppSettings.string(key) ?? ""
        if !saved.isEmpty && !sources.sources.contains(where: { $0.id == saved }) {
            AppSettings.set(key, string: "")
            return ""
        }
        return saved
    }

    private func reload() {
        parallel = AppSettings.bool("parallel_shaders", default: true)
        lowPerf = AppSettings.bool("low_performance", default: false)
        optimized = AppSettings.bool("xlate_optimized", default: false)
        fast = AppSettings.bool("fast_build", default: false)
        gentleBg = AppSettings.bool("build_gentle_bg", default: false)
        keepCache = AppSettings.bool("shader_cache_keep", default: false)
        adaptiveThermal = AppSettings.bool("adaptive_thermal", default: false)
        fastBootMode = AppSettings.string("fast_boot_shaders") ?? "off"
        minifyAndDedup = AppSettings.bool("shader_minify", default: false)
        shaderCarve = AppSettings.bool("shader_carve", default: false)
        gameHUD = AppSettings.bool("game_hud", default: false)
        pipelinedPrep = AppSettings.bool("pipelined_metal_prep", default: false)
        autoOvernightPrep = AppSettings.bool("auto_overnight_prep", default: false)
        singleFileCas = AppSettings.bool("shader_single_file_cas", default: true)
        airEmit = AppSettings.bool("shader_air_emit", default: true)
        autoShaderPrep = AppSettings.bool("auto_shader_prep", default: true)
        shaderPull = AppSettings.bool("shader_pull", default: false)
        appleTurbo = AppSettings.bool("apple_silicon_turbo", default: false)
        mirrorEnabled = AppSettings.bool("shader_pack_mirror_enabled", default: false)
        mirrorURL = AppSettings.string("shader_pack_mirror_url") ?? ""
        notify = UIPrefs.notifyOnBuildEnd
        validateAutoSaveTarget()
        var len = 0
        let st = gameapp_identity_status(&len)
        identity = Int(st)
        haveInfo = ibuilder_address_space_info(&info) == 0
        let games = library.imports.reduce(Int64(0)) { $0 + $1.size }
        Task.detached {
            let docs = Engine.documents
            let builds = Storage.sizeOffMain(docs.appendingPathComponent("extract")) + Storage.sizeOffMain(docs.appendingPathComponent("DmGameProbe.framework"))
                + Storage.sizeOffMain(BuildSlots.rootDir)
            let cache = Storage.sizeOffMain(docs.appendingPathComponent("shadercache"))
            let sh = Storage.sizeOffMain(docs.appendingPathComponent("shaders")) + cache
            let apps = Storage.sizeOffMain(docs.appendingPathComponent("Exports"))
            let attrs = try? FileManager.default.attributesOfFileSystem(forPath: docs.path)
            let total = (attrs?[.systemSize] as? Int64) ?? 0
            let free = Engine.freeBytes
            await MainActor.run {
                storage = StorageBar(games: games, builds: builds, shaders: sh, apps: apps, free: max(0, free), total: total)
                shaderCache = cache
            }
        }
    }

    private func shareLogs() {
        shareURL = DiagnosticLogs.zip(name: "iBuilderNX")   // scrubbed (LogRedactor)
    }

    private func sendAirReport() {
        guard !buildingAirReport else { return }
        buildingAirReport = true
        Task.detached {
            let payload = AirReportStore.preparePayload()
            await MainActor.run {
                buildingAirReport = false
                guard let payload else {
                    note = String(localized: "Impossible de préparer le rapport AIR.")
                    return
                }
                if MFMailComposeViewController.canSendMail() {
                    airMailPayload = payload
                } else {
                    shareURL = payload.url
                }
            }
        }
    }
}

/// Presents iOS Mail with the redacted AIR report attached (falls back to `ShareSheet` when Mail is unavailable).
private struct MailComposerSheet: UIViewControllerRepresentable {
    let payload: AirReportStore.Payload
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(url: payload.url, dismiss: dismiss) }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let vc = MFMailComposeViewController()
        vc.mailComposeDelegate = context.coordinator
        if let recipient = payload.recipient, !recipient.isEmpty {
            vc.setToRecipients([recipient])
        }
        vc.setSubject(payload.subject)
        vc.setMessageBody(payload.body, isHTML: false)
        if let data = try? Data(contentsOf: payload.url) {
            vc.addAttachmentData(data, mimeType: "text/plain", fileName: AirReportLogic.reportFileName)
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let url: URL
        let dismiss: DismissAction
        init(url: URL, dismiss: DismissAction) {
            self.url = url
            self.dismiss = dismiss
        }

        func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
            if TempSweepLogic.removeAfterShare(url, tmpRoot: FileManager.default.temporaryDirectory) {
                try? FileManager.default.removeItem(at: url)
            }
            dismiss()
        }
    }
}

/// The legend under the storage bar: a coloured dot, the name, the size.
struct FlowLegend: View {
    let items: [(String, String, Color)]
    var body: some View {
        let cols = [GridItem(.adaptive(minimum: 120), alignment: .leading)]
        LazyVGrid(columns: cols, alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                HStack(spacing: 5) {
                    Circle().fill(it.2).frame(width: 7, height: 7)
                    Text(verbatim: "\(it.0) \(it.1)").font(Theme.body(12, .medium)).foregroundStyle(Theme.muted)
                }
            }
        }
    }
}

// MARK: - Clés et certificat

struct KeysPage: View {
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var sideStoreCert = SideStoreCertImport.shared
    @State private var importing = false
    @State private var message = ""
    @State private var info = ibuilder_address_space()
    @State private var haveInfo = false
    @State private var identity = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Clés et certificat").font(Theme.display(28, .bold)).foregroundStyle(Theme.text)
                Theme.card(VStack(alignment: .leading, spacing: 10) {
                    check(library.keysPresent ? .good : .bad, Text(verbatim: "prod.keys"), library.keysPresent ? Self.keyCountText(Engine.keyCount) : String(localized: "manquant"))
                    check(identity == 1 ? .good : .none, Text("Certificat de signature"), identity == 1 ? String(localized: "dans le Keychain") : String(localized: "non importé (utile pour jouer dans l'app)"))
                    if let exp = SigningInspector.current.expirationSummary {
                        check((SigningInspector.current.isExpired || SigningInspector.current.isExpiringSoon) ? .bad : .good,
                              Text("Expiration du profil"), exp)
                    }
                    let incMem = (haveInfo && info.increased_memory == 1) || SigningInspector.current.hasIncreasedMemoryLimit == true
                    check(incMem ? .good : .warn, Text("Mémoire augmentée"), incMem ? String(localized: "oui") : (haveInfo ? String(localized: "non") : SigningInspector.current.increasedMemorySummary))
                    check(haveInfo && info.extended == 1 ? .good : .none, Text("Adressage étendu"), haveInfo ? (info.extended == 1 ? String(localized: "oui") : String(localized: "non")) : String(localized: "indisponible ici"))
                    let availBytes = ibuilder_available_bytes()
                    check(.none, Text("Plafond mémoire"), availBytes > 0 ? byteText(availBytes) : "—")
                    check(.none, Text("Plus grand espace d'adresses"), haveInfo ? byteText(Int64(info.largest)) : "—")
                    check(gameapp_gpu_bc_textures() == 1 ? .good : .warn, Text("Textures BC"), gameapp_gpu_bc_textures() == 1 ? String(localized: "matériel") : String(localized: "décodées sur le CPU (plus de mémoire)"))
                })
                HStack(spacing: 10) {
                    CapsuleButton(title: "Importer prod.keys", symbol: "key", height: 48, font: 15) { importing = true }
                    CapsuleButton(title: "SideStore", symbol: "arrow.down.app", kind: .secondary, height: 48, font: 15) { sideStoreCert.openSideStore() }
                }
                if !sideStoreCert.lastMessage.isEmpty {
                    Text(sideStoreCert.lastMessage).font(Theme.body(12))
                        .foregroundStyle(sideStoreCert.lastSuccess ? Theme.ok : Theme.warn)
                }
                if !message.isEmpty { Text(message).font(Theme.body(12)).foregroundStyle(Theme.muted) }
                Text("prod.keys ouvre les fichiers de jeu ; il reste sur cet \(DeviceCompat.deviceWord) (Documents/prod.keys), il n'est jamais envoyé. Le certificat est gardé dans le Keychain de l'app, avec sa phrase (importable en 1 tap depuis SideStore ou en .p12 dans Réglages › Avancé).")
                    .font(Theme.body(12)).foregroundStyle(Theme.dim)
            }
            .padding(Theme.inset)
        }
        .background(Theme.ground.ignoresSafeArea())
        .onAppear {
            haveInfo = ibuilder_address_space_info(&info) == 0
            var len = 0
            identity = Int(gameapp_identity_status(&len))
        }
        .onReceive(NotificationCenter.default.publisher(for: .identityDidChange)) { _ in
            var len = 0
            identity = Int(gameapp_identity_status(&len))
        }
        .safeFileImporter(isPresented: $importing, allowedContentTypes: [.data, .plainText]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                guard String(decoding: data.prefix(200_000), as: UTF8.self).contains("master_key") else {
                    message = String(localized: "Ce fichier ne ressemble pas à un prod.keys (aucune ligne master_key).")
                    return
                }
                // validated by the engine before it replaces the current prod.keys: a refused file leaves the old one and its keys
                try Engine.installProdKeys(data, reason: "import")
                NotificationCenter.default.post(name: Engine.prodKeysDidChange, object: nil)   // RootView refreshes the library (and the covers) on it
                message = Engine.keyCount == 1 ? String(localized: "prod.keys importé : 1 clé.") : String(localized: "prod.keys importé : \(Engine.keyCount) clés.")
            } catch { message = String(localized: "Import impossible : \(error.localizedDescription)") }
        }
    }

    enum Mark { case good, warn, bad, none }

    private static func keyCountText(_ n: Int) -> String { n == 1 ? String(localized: "1 clé") : String(localized: "\(n) clés") }

    /// `title` is a `Text` (« prod.keys » is a file name); `value` is already localized, or data.
    private func check(_ mark: Mark, _ title: Text, _ value: String) -> some View {
        let (sym, tone): (String, Color) = switch mark {
        case .good: ("checkmark", Theme.ok)
        case .warn: ("exclamationmark", Theme.warn)
        case .bad: ("xmark", Theme.error)
        case .none: ("circle.fill", Theme.dim)
        }
        return HStack(spacing: 10) {
            Image(systemName: sym).font(.system(size: mark == .none ? 5 : 12, weight: .bold)).foregroundStyle(tone).frame(width: 18)
            title.font(Theme.body(14)).foregroundStyle(Theme.text)
            Spacer()
            Text(verbatim: value).font(Theme.body(13)).foregroundStyle(tone == Theme.dim ? Theme.muted : tone).multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - Sources

struct SourcesPage: View {
    @EnvironmentObject private var sources: SourceStore
    @State private var addFolder = false
    @State private var removing: GameSource?
    @State private var sftpSheet: SFTPTarget?
    @State private var webdavSheet: WebDAVTarget?
    /// « Envoyer… » : the source a file is being picked for, and the picker
    @State private var sendTo: GameSource?
    @State private var sendPicker = false
    @State private var sentFromHere = Set<String>()
    @ObservedObject private var uploads = UploadStore.shared

    /// the NAS sheet: a new one, or an existing one (an empty `source` is a new one)
    struct SFTPTarget: Identifiable { let id = UUID(); let source: GameSource? }

    /// the WebDAV sheet, as the NAS one
    struct WebDAVTarget: Identifiable { let id = UUID(); let source: GameSource? }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Sources").font(Theme.display(28, .bold)).foregroundStyle(Theme.text)
                    InfoHintButton(
                        title: "Sources",
                        message: "Les jeux (.nsp, .xci, .nsz, .xcz, .nup) de ces sources s'affichent dans la bibliothèque, grisés tant que tu ne les as pas téléchargés. Rien n'est contacté tant que tu n'ajoutes rien."
                    )
                    Spacer()
                    if !sources.sources.isEmpty {
                        if sources.refreshing {
                            RoundIconButton(symbol: "xmark", size: 38, label: "Arrêter l'actualisation") { sources.cancelRefresh() }
                        } else {
                            RoundIconButton(symbol: "arrow.triangle.2.circlepath", size: 38, label: "Actualiser") { sources.refreshAll() }
                        }
                    }
                }

                UploadsCard()

                HStack(spacing: 6) {
                    SectionLabel(title: "WebDAV")
                    InfoHintButton(
                        title: "WebDAV",
                        message: "Un serveur WebDAV (la fonction WebDAV d'une NAS, Nextcloud, un partage Apache ou nginx) : adresse, utilisateur et mot de passe, ce dernier dans le Trousseau de cet \(DeviceCompat.deviceWord). Les jeux se téléchargent depuis le serveur, et les IPA exportés peuvent s'y envoyer."
                    )
                }
                GroupCard {
                    let servers = sources.sources.filter { $0.kind == .webdav }
                    ForEach(servers) { s in sourceRow(s); Hairline() }
                    Button { webdavSheet = WebDAVTarget(source: nil) } label: { ListRow(title: "Ajouter un serveur WebDAV…", symbol: "globe") }
                        .buttonStyle(.plain).accessibilityIdentifier("webdav-add")
                }

                HStack(spacing: 6) {
                    SectionLabel(title: "NAS (SFTP)")
                    InfoHintButton(
                        title: "NAS (SFTP)",
                        message: "Connexion chiffrée (SSH/SFTP) avec clé serveur épinglée. Le mot de passe ou la clé privée reste dans le Trousseau de cet \(DeviceCompat.deviceWord). « Envoyer… » permet aussi d'y déposer jeux, exports et sauvegardes."
                    )
                }
                GroupCard {
                    let nas = sources.sources.filter { $0.kind == .sftp }
                    ForEach(nas) { s in sourceRow(s); Hairline() }
                    Button { sftpSheet = SFTPTarget(source: nil) } label: { ListRow(title: "Ajouter une NAS…", symbol: "externaldrive.connected.to.line.below") }
                        .buttonStyle(.plain).accessibilityIdentifier("sftp-add")
                }

                HStack(spacing: 6) {
                    SectionLabel(title: "Dossiers : iCloud, Fichiers")
                    InfoHintButton(
                        title: "Dossiers locaux & iCloud",
                        message: "Choisis un dossier dans l'app Fichiers (iCloud Drive, Drive, Dropbox ou partage SMB). iBuilderNX garde un signet, lit le dossier et un niveau de sous-dossiers, et copie un jeu à la demande."
                    )
                }
                GroupCard {
                    let folders = sources.sources.filter { $0.kind == .folder }
                    ForEach(folders) { s in sourceRow(s); Hairline() }
                    if ImportMode.copyOnly {
                        ListRow(title: "Ajouter un dossier", value: "indisponible", symbol: "folder.badge.plus")
                        Text("Avec cette signature (FlareStore), iOS refuse d'ouvrir un dossier sur place. Dépose les jeux dans Fichiers › iBuilderNX › games, ou utilise le NAS SFTP.")
                            .font(Theme.body(12)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Button { addFolder = true } label: { ListRow(title: "Ajouter un dossier", value: nil, symbol: "folder.badge.plus") }.buttonStyle(.plain)
                    }
                }
            }
            .padding(Theme.inset)
        }
        .background(Theme.ground.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(item: $sftpSheet) { target in SFTPSetupSheet(editing: target.source).environmentObject(sources) }
        .sheet(item: $webdavSheet) { target in WebDAVSetupSheet(editing: target.source).environmentObject(sources) }
        .fileImporter(isPresented: $addFolder, allowedContentTypes: [.folder]) { r in
            if case .success(let url) = r { sources.addFolder(url) }
        }
        .safeFileImporter(isPresented: $sendPicker, allowedContentTypes: [.item]) { r in
            guard case .success(let url) = r, let target = sendTo else { return }
            let name = url.lastPathComponent
            let kind: UploadKind = GameImport.isGameFile(name) ? .game : .export
            sentFromHere.insert(UploadStore.key(file: url, kind: kind))
            uploads.upload(file: url, kind: kind, to: target.id, scoped: true)
        }
        .alert(uploads.last?.ok == false ? "Envoi impossible" : "Envoi", isPresented: Binding(get: { uploads.last.map { sentFromHere.contains($0.key) } ?? false }, set: { if !$0 { uploads.last = nil } })) {
            Button("OK") { uploads.last = nil }
        } message: { Text(uploads.last?.text ?? "") }
        .alert("Retirer cette source ?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { s in
            Button("Retirer", role: .destructive) { sources.remove(s.id) }
            Button("Annuler", role: .cancel) {}
        } message: { s in Text(verbatim: s.kind == .sftp ? String(localized: "\(s.name) n'apparaît plus dans la bibliothèque. Rien n'est supprimé, ni là-bas ni ici. Le mot de passe ou la clé est effacé du Trousseau.") : s.kind == .webdav ? String(localized: "\(s.name) n'apparaît plus dans la bibliothèque. Rien n'est supprimé, ni là-bas ni ici. Le mot de passe est effacé du Trousseau.") : String(localized: "\(s.name) n'apparaît plus dans la bibliothèque. Rien n'est supprimé, ni là-bas ni ici.")) }
    }

    private func sourceRow(_ s: GameSource) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: s.kind == .lan ? "network" : s.kind == .sftp ? "externaldrive.connected.to.line.below" : s.kind == .webdav ? "globe" : "icloud").foregroundStyle(Theme.muted).frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: s.kind == .folder ? "\(s.location) · \(s.name)" : "\(s.name) · \(s.location)").font(Theme.body(15, .medium)).foregroundStyle(Theme.text).lineLimit(2)
                    Text(verbatim: state(s)).font(Theme.body(12)).foregroundStyle(s.error == nil ? Theme.muted : Theme.error)
                }
                Spacer()
            }
            HStack(spacing: 10) {
                if sources.refreshing {
                    Button("Arrêter") { sources.cancelRefresh() }.font(Theme.body(13, .semibold)).foregroundStyle(Theme.warn)
                } else {
                    Button("Actualiser") { sources.refresh(s.id) }.font(Theme.body(13, .semibold)).foregroundStyle(Theme.accent)
                }
                if uploads.targets.contains(where: { $0.id == s.id }) {
                    Button("Envoyer…") { sendTo = s; sendPicker = true }.font(Theme.body(13, .semibold)).foregroundStyle(Theme.accent)
                        .accessibilityIdentifier("source-send")
                }
                if s.kind == .sftp {
                    Button("Modifier") { sftpSheet = SFTPTarget(source: s) }.font(Theme.body(13, .semibold)).foregroundStyle(Theme.accent)
                    if s.sftp?.hostKey.isEmpty == false {
                        Button("Oublier la clé") { sources.forgetHostKey(s.id) }.font(Theme.body(13, .semibold)).foregroundStyle(Theme.warn)
                    }
                }
                if s.kind == .webdav {
                    Button("Modifier") { webdavSheet = WebDAVTarget(source: s) }.font(Theme.body(13, .semibold)).foregroundStyle(Theme.accent)
                }
                Button("Retirer") { removing = s }.font(Theme.body(13, .semibold)).foregroundStyle(Theme.error)
            }
            .padding(.leading, 34)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func state(_ s: GameSource) -> String {
        if let e = s.error { return String(localized: "Actualisation impossible : \(e)") }
        guard let t = s.refreshed else { return String(localized: "Pas encore lu") }
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        let time = f.string(from: t)
        return s.count == 1 ? String(localized: "1 fichier · actualisé \(time)") : String(localized: "\(s.count) fichiers · actualisé \(time)")
    }
}

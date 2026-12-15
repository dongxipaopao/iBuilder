import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// The game's page: header with the cover, Play / Delete, three tiles, the settings the chain really reads,
/// the accelerations, saves, the update, the cover, the logs.
struct GameSheet: View {
    let item: ShelfItem
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var chain: ChainRunner
    @EnvironmentObject private var sources: SourceStore
    @EnvironmentObject private var queue: BuildQueue
    @EnvironmentObject private var shelf: Shelf
    @Environment(\.dismiss) private var dismiss
    @State private var snaps: [Saves.Snapshot] = []
    @State private var sizes: (build: Int64, shaders: Int64) = (0, 0)
    @State private var shareURL: URL?
    @State private var restoring: Saves.Snapshot?
    /// bumped when rows were written behind the segments' back (the advice, the diagnostic): the settings card reads them again
    @State private var tick = 0
    /// the answer of the last action on this page (a copy, a restore, the advice, the re-assembly), shown under the buttons
    @State private var feedback: (text: String, ok: Bool)?
    @State private var reassembling = false
    @State private var diagnosis: CrashDoctor.Diagnosis?
    @State private var confirmFix = false
    @State private var showMods = false
    @State private var pickingSaveImport = false
    @State private var showGuide = false
    @State private var guideLine = String(localized: "vide")
    @State private var modsLine = String(localized: "aucun")
    @State private var sheetTab: SheetTab = .perf
    @State private var sessionRecord: SessionRecord?
    @State private var shaderPlan: ShaderPrep.Plan?
    /// the memory advisory of this game on this device (`ibuilder_memory_fit`); nil until measured, `level == nil` where there is no verdict (the simulator)
    @State private var memoryFit: MemoryFit?
    @State private var customProfiles: [CustomProfile] = []
    @State private var captures: [URL] = []
    @State private var viewingCapture: URL?
    @State private var gfxFeatures = GameGfxFeatures(
        hasRuntimeFile: false,
        shadows: true, trilinear: true, aniso: true,
        tess: false, geo: false, bloom: false, cubemap: false
    )
    @State private var showRemoteBackups = false
    @State private var remoteBackups: [RemoteSourceFile] = []
    @State private var loadingRemoteBackups = false
    @State private var restoringRemoteBackup = false
    /// The NAS backup being fetched (its row shows the progress), its progress, cancel flag, the error of the last try, and the listing task.
    @State private var restoringBackupID: String?
    @State private var restoreProgress: Double = 0
    @State private var restoreCancel: CancelFlag?
    @State private var remoteBackupError: String?
    @State private var remoteBackupsTask: Task<Void, Never>?
    @ObservedObject private var upstream = UpstreamRefresh.shared
    /// A save of this game put on the NAS by another device after this one's last change (`SaveSyncCheck`); the person confirms before it replaces anything.
    @ObservedObject private var saveSync = SaveSyncCheck.shared
    @State private var confirmNasSave: SaveSyncCheck.Found?
    /// the updates / DLCs of this game a source holds and this device does not (failed, skipped or added since): « Disponible sur le NAS »
    @State private var nasOffer: SourceStore.CompanionChoice?

    enum SheetTab: String, CaseIterable, Identifiable {
        case perf = "Perf"
        case settings = "Réglages"
        case files = "Mods & Fichiers"
        var id: String { rawValue }
        var title: LocalizedStringKey { LocalizedStringKey(rawValue) }
    }

    private var id: String { item.game?.id ?? item.titleId ?? "" }
    private var game: GameEntry? {
        let tid = id
        return (tid.isEmpty ? nil : library.games.first { $0.id.caseInsensitiveCompare(tid) == .orderedSame }) ?? item.game
    }
    private var isBuilt: Bool { item.state == .built || (game?.built ?? false) }
    private var resolvedItem: ShelfItem {
        var copy = item
        if let game {
            copy.game = game
            // a built game the boot would refuse keeps « Build »: forcing « Jouer » here led to a boot that refused it (review of 16f4fa1, bug 3)
            if game.built, Shelf.bootRefusal(of: game) == nil { copy.state = .built }
        }
        return copy
    }

    var body: some View {
        let palette = CoverPalette.forItem(name: item.name, iconData: item.icon)
        return saveAlerts(for: sheetContent(palette: palette))
            .sheet(isPresented: $showRemoteBackups, onDismiss: { remoteBackupsTask?.cancel(); remoteBackupsTask = nil }) {
                RemoteSaveBackupsSheet(
                    gameName: item.name,
                    backups: remoteBackups,
                    loading: loadingRemoteBackups,
                    restoringID: restoringBackupID,
                    progress: restoreProgress,
                    error: remoteBackupError,
                    blocked: chain.running,
                    accent: palette.bright,
                    onRestore: { remote in restoreRemoteBackup(remote) },
                    onCancelRestore: { restoreCancel?.set() },
                    onClose: { showRemoteBackups = false }
                )
            }
    }

    /// The sheet's content before the save-restore alerts: the long modifier chain, split out of
    /// `body` so the compiler checks it as its own expression.  `palette` is passed in because
    /// the caller also needs it for the remote-backups sheet.
    @MainActor
    private func sheetContent(palette: CoverPalette) -> some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(spacing: 0) {
                    header(palette: palette)
                    VStack(spacing: 14) {
                        engineRebuildBanner(palette: palette)
                        tabPicker(palette: palette)
                        feedbackBanner
                        nasSaveBanner
                        // « Médecin automatique » (System/FlagDoctor.swift): after a failed play run, on every tab (a search runs over several launches)
                        if !id.isEmpty && !ExportedGame.isPlayer {
                            FlagDoctorCard(
                                titleID: id, gameName: item.name, built: isBuilt,
                                onLaunchTrial: {
                                    // the test's flag word is already in `library.games`: `resolvedItem` boots with it
                                    let playItem = resolvedItem
                                    dismiss()
                                    shelf.play(playItem)
                                },
                                onFeedback: { text, ok in
                                    feedback = (text, ok)
                                    tick += 1
                                })
                        }
                        switch sheetTab {
                        case .perf:
                            perfTab(palette: palette)
                        case .settings:
                            GameSettingsCard(id: id, refresh: $tick)
                        case .files:
                            tiles
                            PreFlightCard(item: item)
                            if let game, isBuilt { ShaderPrepSection(game: game) }
                            savesCard(palette: palette)
                            actionsCard
                            diagnosisCard
                            storageCard
                        }
                    }
                    .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 96)
                }
            }
            floatingCTA(palette: palette)
        }
        .background(Theme.sheet.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .environment(\.gameAccent, palette.bright)
        .environment(\.gameOnAccent, palette.onAccent)
        .onAppear {
            reload()
            loadPerfMeta()
            checkNasSave()
        }
        .onChange(of: item.id) { _, _ in
            feedback = nil
            memoryFit = nil
            reload()
            loadPerfMeta()
            checkNasSave()
        }
        .onChange(of: sheetTab) { _, newTab in
            if newTab == .perf {
                customProfiles = CustomProfilesStore.load(from: GameSettingsFile.customProfilesURL)
            }
        }
        .task(id: DiagnosisKey(rc: chain.lastRC, running: chain.running, game: chain.lastRunGameID)) { await loadDiagnosis() }
        .onChange(of: chain.runEndCount) { _, _ in
            library.refresh()
            reload()
        }
        .onChange(of: chain.running) { _, running in
            guard !running, reassembling else { return }
            reassembling = false
            let ok = chain.lastRC == 0
            let why = chain.lastResult.isEmpty ? String(localized: "voir les logs") : chain.lastResult
            feedback = (ok ? String(localized: "Moteur réassemblé : « \(item.name) » utilise le moteur actif.") : String(localized: "Réassemblage impossible : \(why)"), ok)
        }
        .confirmationDialog(diagnosis?.fix?.title ?? "", isPresented: $confirmFix, titleVisibility: .visible) {
            if let fix = diagnosis?.fix {
                Button(fix.title) {
                    let line = CrashDoctor.apply(fix, to: id)
                    feedback = (line, line == fix.done)
                    tick += 1
                }
            }
            Button("Annuler", role: .cancel) {}
        } message: { Text(diagnosis?.fix?.question ?? "") }
        .sheet(item: $shareURL) { url in ShareSheet(url: url) }
        .sheet(item: $viewingCapture) { url in
            CapturePreviewSheet(
                url: url,
                onShare: {
                    viewingCapture = nil
                    shareURL = url
                },
                onDelete: {
                    _ = GameCaptures.delete(url)
                    viewingCapture = nil
                    reload()
                }
            )
        }
        .safeFileImporter(isPresented: $pickingSaveImport, allowedContentTypes: JKSV.zipTypes, allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                guard !chain.running else {
                    feedback = (String(localized: "Un build ou un jeu tourne : importe quand il est fini."), false); return
                }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let r = JKSV.importBackup(from: url, titleID: id, gameName: item.name)
                feedback = (r.message, r.ok)
                reload()
            case .failure(let err):
                let nsErr = err as NSError
                if nsErr.domain != NSCocoaErrorDomain || nsErr.code != NSUserCancelledError {
                    feedback = (err.localizedDescription, false)
                }
            }
        }
        .sheet(isPresented: $showMods, onDismiss: { reload() }) {
            ModsSheet(name: item.name, titleId: id, built: item.state == .built) {
                dismiss(); shelf.enqueue(item, library: library, chain: chain, queue: queue)
            }
            .environment(\.gameAccent, palette.bright)
            .environment(\.gameOnAccent, palette.onAccent)
        }
        .sheet(isPresented: $showGuide, onDismiss: { refreshGuideLine() }) {
            GameGuideEditorSheet(name: item.name, titleId: id)
        }
        .onAppear { refreshGuideLine() }
        .onChange(of: [sources.files.count, sources.downloads.count, sources.queuedCompanions.count], initial: true) { _, _ in refreshNasOffer() }
        .onChange(of: item.id) { _, _ in refreshNasOffer() }
    }

    /// Applies the two save-restore alerts (local snapshot, NAS copy) to the sheet content.
    /// Split out of `body` so the compiler checks the generic `alert(presenting:)` calls as
    /// their own expression instead of as part of the long modifier chain.
    @MainActor
    private func saveAlerts(for view: some View) -> some View {
        view
            .alert("Restaurer cette sauvegarde ?", isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } }), presenting: restoring) { snap in
                Button("Restaurer") {
                    // a build or a game reads that save folder: never swapped under it (same guard as the NAS restore and the timeline)
                    guard !chain.running else {
                        feedback = (String(localized: "Un build est en cours : la sauvegarde ne peut pas être remplacée maintenant."), false); return
                    }
                    let r = Saves.restore(snap); feedback = (r.message, r.ok); reload()
                }
                Button("Annuler", role: .cancel) {}
            } message: { _ in Text("Elle remplace la sauvegarde actuelle ; l'état actuel est d'abord conservé (« avant-restauration »).") }
            .alert("Remplacer la sauvegarde de cet appareil ?", isPresented: Binding(get: { confirmNasSave != nil }, set: { if !$0 { confirmNasSave = nil } }), presenting: confirmNasSave) { found in
                Button("Remplacer") { restoreRemoteBackup(found.zip, pinFirst: true) }
                Button("Annuler", role: .cancel) {}
            } message: { found in
                Text("La sauvegarde de la NAS (\(found.manifest.deviceName), \(Self.relativeDateText(found.savedAt))) remplace celle de cet appareil. L'état actuel est d'abord gardé et épinglé (« avant-sync-nas »).")
            }
    }

    // MARK: Parts

    private func header(palette: CoverPalette) -> some View {
        let _ = shelf.prefsVersion
        let playtime = UIPrefs.formatPlaytime(UIPrefs.playtimeSeconds(for: id))
        let isFav = UIPrefs.isFavorite(item.favoriteKey)
        return ZStack(alignment: .bottomLeading) {
            CoverView(
                name: item.name,
                icon: item.icon,
                cloud: item.state == .cloudOnly || item.state == .downloading,
                radius: 0,
                initialsSize: 80
            )
                .frame(height: 196).frame(maxWidth: .infinity).clipped()
            LinearGradient(
                colors: [palette.glow.opacity(0.35), Color.black.opacity(0.84)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 196)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).font(Theme.display(24, .bold)).foregroundStyle(.white).lineLimit(2)
                HStack(spacing: 8) {
                    Text([item.titleId, item.meta.isEmpty ? nil : item.meta].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(.white.opacity(0.78)).lineLimit(2)
                    if !playtime.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "clock.fill").font(.system(size: 10))
                            Text(playtime).font(Theme.body(11, .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color.black.opacity(0.55)))
                    }
                }
            }
            .padding(.horizontal, 20).padding(.bottom, 14)
        }
        .overlay(alignment: .topLeading) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 44, height: 44).background(Circle().fill(Color.black.opacity(0.45)))
            }
            .buttonStyle(.plain).padding(12)
        }
        .overlay(alignment: .topTrailing) {
            Button { shelf.toggleFavorite(item) } label: {
                Image(systemName: isFav ? "star.fill" : "star")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isFav ? Theme.warn : .white)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Color.black.opacity(0.45)))
            }
            .buttonStyle(.plain).padding(12)
            .accessibilityLabel(isFav ? "Retirer des favoris" : "Épingler aux favoris")
        }
        .frame(height: 196)
    }

    private func tabPicker(palette: CoverPalette) -> some View {
        HStack(spacing: 4) {
            ForEach(SheetTab.allCases) { t in
                let active = sheetTab == t
                Button {
                    withAnimation(.snappy(duration: 0.2)) { sheetTab = t }
                } label: {
                    Text(t.title)
                        .font(Theme.body(13, .semibold))
                        .foregroundStyle(active ? palette.onAccent : Theme.text.opacity(0.78))
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .background(Capsule().fill(active ? palette.bright : Color.clear))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityHint(Text("Affiche cette section de la fiche du jeu."))
            }
        }
        .padding(4)
        .background(Capsule().fill(Theme.surface))
    }

    @ViewBuilder
    private func perfTab(palette: CoverPalette) -> some View {
        let _ = tick
        let rows = id.isEmpty ? [:] : GameSettingsFile.allEffectiveRows(id)
        let activePreset = id.isEmpty ? "standard" : GameSettingsFile.preset(id)

        if isBuilt && !id.isEmpty, let shaderPlan {
            GameAirBadgeCard(titleID: id, gameName: item.name, plan: shaderPlan, accent: palette.bright)
        }
        if let memoryFit, memoryFit.level != nil {
            MemoryFitView(fit: memoryFit)
        }
        if isBuilt && !id.isEmpty {
            AirStatusCard(titleID: id, flags: game?.flags ?? item.game?.flags ?? 0)
        }
        let matchedCustomID: String? = id.isEmpty ? nil : customProfiles.first {
            CustomProfilesStore.matches(
                profile: $0,
                basePreset: activePreset,
                effectiveRows: rows,
                supports40: GameSettingsFile.supports40(id),
                supportsSwitch2: GameSettingsFile.supportsSwitch2(id),
                supportsUnreal: GameSettingsFile.supportsUnreal(id),
                supportsDynRes: GameSettingsFile.supportsDynamicResolution(id),
                gfxFeatures: gfxFeatures,
                accepted: GameSettingsFile.accepted
            )
        }?.id

        SessionHistoryChartCard(
            record: sessionRecord,
            accent: palette.primary,
            onReduceHeat: id.isEmpty ? nil : {
                GameSettingsFile.set(id, "coolboost", "balanced")
                if gfxFeatures.shadows { GameSettingsFile.set(id, "skip_shadows", "rate2") }
                if gfxFeatures.trilinear { GameSettingsFile.set(id, "no_trilinear", "1") }
                tick += 1
                feedback = (String(localized: "Réglages anti-chauffe appliqués (CoolBoost, Ombres 1/2, Bilinéaire)."), true)
            }
        )

        if !id.isEmpty {
            // Quick profile pills (with long-press delete on custom profiles)
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach([
                        ("standard", String(localized: "Standard")),
                        ("memory", String(localized: "Mémoire")),
                        ("performance_8gb", String(localized: "Éco 8 Go")),
                        ("coolboost", "CoolBoost"),
                        ("turbo_fps", "Turbo FPS"),
                    ] + (GameSettingsFile.supports40(id) ? [("quality_40", String(localized: "Fluide 40"))] : []), id: \.0) { key, title in
                        let on = matchedCustomID == nil && activePreset == key
                        Button {
                            GameSettingsFile.applyBuiltInPreset(key, to: id)
                            tick += 1
                        } label: {
                            Text(title)
                                .font(Theme.body(12, .semibold))
                                .foregroundStyle(on ? palette.onPrimary : Theme.text)
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(Capsule().fill(on ? palette.primary : Theme.surface))
                        }
                        .buttonStyle(.plain)
                    }
                    ForEach(customProfiles) { cp in
                        let on = matchedCustomID == cp.id
                        Button {
                            GameSettingsFile.applyCustomProfile(cp, to: id)
                            tick += 1
                        } label: {
                            Text(cp.name)
                                .font(Theme.body(12, .semibold))
                                .foregroundStyle(on ? palette.onPrimary : Theme.text)
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(Capsule().fill(on ? palette.primary : Theme.raised))
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                _ = CustomProfilesStore.delete(id: cp.id, in: GameSettingsFile.customProfilesURL)
                                customProfiles = CustomProfilesStore.load(from: GameSettingsFile.customProfilesURL)
                            } label: { Label("Supprimer ce profil", systemImage: "trash") }
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)

            // Live impact estimation badges
            if !id.isEmpty, upstream.status.refreshedIds.contains(id.uppercased()) {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal.fill").font(.system(size: 11, weight: .bold))
                    Text("Profil en ligne à jour").font(Theme.body(12, .semibold))
                }
                .foregroundStyle(palette.bright)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(palette.bright.opacity(0.14)))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // optional (Réglages: « Estimations d'impact des réglages »): rough orders of magnitude from the effective rows, not measurements
            if AppSettings.bool("perf_impact_badges", default: true) {
                let impact = PerfImpactEstimator.estimate(preset: activePreset, rows: rows)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        impactBadgePill(impact.fps, accent: palette.bright)
                        impactBadgePill(impact.heat, accent: palette.bright)
                        impactBadgePill(impact.ram, accent: palette.bright)
                    }
                    Text("Estimation indicative, pas une mesure").font(Theme.body(11)).foregroundStyle(Theme.dim)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // 2x2 Tactile Optimization Tiles
            let shVal = rows["skip_shadows"] ?? "0"
            let biOn = (rows["no_trilinear"] ?? "0") == "1"
            let acVal = rows["aniso_cap"] ?? "auto"
            let cbVal = rows["coolboost"] ?? "off"

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                if gfxFeatures.shadows || shVal != "0" {
                    tactileTile(
                        title: "Ombres",
                        state: shVal == "0" ? String(localized: "Auto") : shVal == "rate2" ? "1/2" : shVal == "rate3" ? "1/3" : String(localized: "Off"),
                        impact: String(localized: "GPU −25 %"),
                        symbol: "shadow",
                        active: shVal != "0",
                        tint: palette.primary
                    ) {
                        let next = shVal == "0" ? "rate2" : shVal == "rate2" ? "1" : "0"
                        GameSettingsFile.set(id, "skip_shadows", next)
                        tick += 1
                    }
                }
                if gfxFeatures.trilinear || biOn {
                    tactileTile(
                        title: "Bilinéaire",
                        state: biOn ? String(localized: "Activé") : String(localized: "Non"),
                        impact: String(localized: "BP −50 %"),
                        symbol: "square.grid.3x3.topleft.filled",
                        active: biOn,
                        tint: palette.primary
                    ) {
                        GameSettingsFile.set(id, "no_trilinear", biOn ? "0" : "1")
                        tick += 1
                    }
                }
                if gfxFeatures.aniso || acVal != "auto" {
                    tactileTile(
                        title: "Anisotropie",
                        state: acVal == "auto" ? String(localized: "Jeu") : "≤ \(acVal)×",
                        impact: String(localized: "Mémoire −"),
                        symbol: "lines.measurement.horizontal",
                        active: acVal != "auto",
                        tint: palette.primary
                    ) {
                        let next = acVal == "auto" ? "2" : acVal == "2" ? "1" : "auto"
                        GameSettingsFile.set(id, "aniso_cap", next)
                        if next != "auto" { GameSettingsFile.remove(id, keys: ["aniso"]) }
                        tick += 1
                    }
                }
                tactileTile(
                    title: "CoolBoost",
                    state: (cbVal == "off" || cbVal == "0") ? String(localized: "Non") : cbVal == "max" ? String(localized: "Max") : String(localized: "Équilibré"),
                    impact: String(localized: "Chauffe −15 %"),
                    symbol: "snowflake",
                    active: cbVal != "off" && cbVal != "0",
                    tint: Theme.ok
                ) {
                    let next = (cbVal == "off" || cbVal == "0") ? "balanced" : cbVal == "balanced" ? "max" : "off"
                    GameSettingsFile.set(id, "coolboost", next)
                    tick += 1
                }
            }

            if !captures.isEmpty {
                capturesCard
            }
        }
    }

    private func impactBadgePill(_ badge: PerfImpactBadge, accent: Color) -> some View {
        let tone: Color = switch badge.tone {
        case .ok: Theme.ok
        case .accent: accent
        case .warn: Theme.warn
        case .neutral: Theme.muted
        }
        return HStack(spacing: 4) {
            Image(systemName: badge.symbol).font(.system(size: 10, weight: .bold))
            Text(badge.label).font(Theme.body(11, .semibold))
        }
        .foregroundStyle(tone)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Capsule().fill(tone.opacity(badge.tone == .neutral ? 0.10 : 0.16)))
    }

    private var capturesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(title: "Captures en jeu", trailing: String(captures.count))
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(captures) { url in
                        if let img = UIImage(contentsOfFile: url.path) {
                            Button { viewingCapture = url } label: {
                                Image(uiImage: img)
                                    .resizable()
                                    .aspectRatio(16 / 9, contentMode: .fill)
                                    .frame(width: 128, height: 72)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.surface))
    }

    private func tactileTile(
        title: LocalizedStringKey,
        state: String,
        impact: String,
        symbol: String,
        active: Bool,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(active ? tint : Theme.muted)
                    Spacer()
                    Circle()
                        .fill(active ? tint : Theme.raised)
                        .frame(width: 9, height: 9)
                }
                Text(title)
                    .font(Theme.body(14, .semibold))
                    .foregroundStyle(Theme.text)
                Text(state)
                    .font(Theme.body(12))
                    .foregroundStyle(active ? tint : Theme.muted)
                Text(impact)
                    .font(Theme.display(10, .bold))
                    .foregroundStyle(active ? tint : Theme.dim)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(active ? tint.opacity(0.16) : Theme.ground))
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(active ? tint.opacity(0.5) : Theme.line, lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    /// Only for a game on this device (a game still on a source gets them with its download).
    private func refreshNasOffer() {
        nasOffer = item.remote == nil && !id.isEmpty ? sources.companionChoice(forTitleId: id, title: item.name) : nil
    }

    /// « 1 mise à jour · 2 DLC »
    static func nasOfferLine(_ offer: SourceStore.CompanionChoice) -> String {
        let n = CompanionChoiceLogic.counts(offer.entries)
        var parts: [String] = []
        if n.updates == 1 { parts.append(String(localized: "1 mise à jour")) } else if n.updates > 1 { parts.append(String(localized: "\(n.updates) mises à jour")) }
        if n.dlcs > 0 { parts.append(String(localized: "\(n.dlcs) DLC")) }
        return parts.joined(separator: " · ")
    }

    private var actionsCard: some View {
        GroupCard {
            Button { dismiss(); shelf.pickingCover = item } label: { ListRow(title: "Choisir une couverture…", symbol: "photo") }
                .buttonStyle(.plain)
            Hairline()
            if item.kind != "NUP" {
                Button { dismiss(); shelf.pickingUpdate = item } label: {
                    ListRow(title: "Ajouter mise à jour ou DLC…", value: item.extras ?? String(localized: "aucune"), symbol: "plus.square.on.square")
                }.buttonStyle(.plain)
                Hairline()
                // B: an update / DLC that failed or was left on the source is said here and offered again (« Mises à jour et DLC », no « Jeu seul »)
                if let offer = nasOffer {
                    Button { dismiss(); sources.offerCompanions(forTitleId: offer.titleId, title: item.name) } label: {
                        ListRow(title: "Disponible sur le NAS", value: Self.nasOfferLine(offer), symbol: "externaldrive.connected.to.line.below")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("game-nas-companions")
                    Hairline()
                }
                DLCRow(item: item, id: id); Hairline()
            }
            if Mods.valid(id) {
                Button { showMods = true } label: { ListRow(title: "Mods et cheats", value: modsLine, symbol: "wand.and.stars") }
                    .buttonStyle(.plain).accessibilityIdentifier("game-mods")
                Hairline()
            }
            if !id.isEmpty {
                Button { showGuide = true } label: { ListRow(title: "Guide et carte", value: guideLine, symbol: "map") }
                    .buttonStyle(.plain).accessibilityIdentifier("game-guide")
                Hairline()
            }
            Button { shareLogs() } label: { ListRow(title: "Logs", value: "10 dernières minutes, un zip", symbol: "doc.text") }
                .buttonStyle(.plain)
            if !id.isEmpty {
                Hairline()
                Button { shareCompatCard() } label: {
                    ListRow(title: "Fiche du jeu", value: "ce qui a été mesuré, en texte", symbol: "list.bullet.clipboard",
                            caption: "Durée, images par seconde, chaleur et réglages de la dernière partie. Elle ne dit jamais « compatible » : seulement ce qui a été mesuré.")
                }
                .buttonStyle(.plain).accessibilityIdentifier("game-compat-card")
            }
            if isBuilt, let g = game, !ExportedGame.isPlayer {
                Hairline()
                Button {
                    dismiss()
                    shelf.exporting = g
                } label: {
                    ListRow(title: "Exporter en IPA…", value: "LiveContainer / SideStore", symbol: "square.and.arrow.up.on.square")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("game-export-ipa")
            }
            if !id.isEmpty, ShaderPackTransfer.hasInstalledPack(titleID: id, flags: game?.flags ?? 0) {
                let packExt = ".shaders.tar"
                Hairline()
                Button { exportShaderPack() } label: {
                    ListRow(title: "Partager le pack de shaders", value: packExt, symbol: "square.and.arrow.up",
                            caption: "Exporte les shaders déjà traduits via AirDrop ou Fichiers pour un autre \(DeviceCompat.deviceWord) (aucun fichier du jeu).")
                }
                .buttonStyle(.plain)
            }
            if !id.isEmpty {
                let airOff = GameSettingsFile.value(id, "air_emit") == "0"
                Hairline()
                HStack(spacing: 8) {
                    Button {
                        if airOff {
                            _ = GameSettingsFile.remove(id, keys: ["air_emit"])
                            feedback = (String(localized: "Compilateur AIR automatique réactivé pour ce jeu."), true)
                        } else {
                            _ = GameSettingsFile.set(id, "air_emit", "0")
                            feedback = (String(localized: "Compilateur AIR désactivé pour ce jeu : reconstruit en .metal au prochain build."), true)
                        }
                        tick += 1
                    } label: {
                        ListRow(
                            title: "Compilateur AIR",
                            value: airOff ? String(localized: "Forcé .metal") : String(localized: "Auto"),
                            valueTint: airOff ? Theme.warn : Theme.ok,
                            symbol: "cpu",
                            chevron: false
                        )
                    }
                    .buttonStyle(.plain)
                    InfoHintButton(
                        title: "Compilateur AIR (par jeu)",
                        message: "Auto compile en binaire AIR sur \(DeviceCompat.deviceWord) avec repli .metal automatique. Bascule sur Forcé .metal uniquement si ce jeu présente un bug visuel ou graphique avec AIR."
                    )
                    .padding(.trailing, 14)
                }
            }
            Hairline()
            Button { dismiss(); shelf.enqueue(item, library: library, chain: chain, queue: queue) } label: {
                ListRow(title: "Reconstruire (mettre en file)", symbol: "arrow.clockwise")
            }.buttonStyle(.plain).disabled(item.importEntry == nil && item.external == nil)
            // a game of a previous engine whose library is of another shader chain: this host would refuse its library, only a rebuild moves it
            if isBuilt, !id.isEmpty, !resolvedItem.previousEngineOtherChain {
                Hairline()
                Button { reassembling = true; chain.reassembleHost(for: id) } label: {
                    ListRow(title: "Réassembler le moteur", value: chain.running && reassembling ? "en cours…" : nil, symbol: "bolt.shield", chevron: false,
                            caption: "Refait seulement le fichier du moteur de ce jeu, avec le moteur actif : plus rapide qu'une reconstruction, rien d'autre n'est retraité.")
                }
                .buttonStyle(.plain).disabled(chain.running)
                .accessibilityIdentifier("game-reassemble")
            }
        }
    }

    private func floatingCTA(palette: CoverPalette) -> some View {
        let local = item.importEntry != nil || item.game != nil || item.external != nil
        // the memory advisory, before Play, only when the game will not fit this device; it never disables the button
        let memoryWarning = resolvedItem.state == .built ? memoryFit.flatMap { MemoryFitLogic.playWarning($0, device: DeviceCompat.deviceWord) } : nil
        return VStack(spacing: 8) {
        if let memoryWarning {
            Label(memoryWarning, systemImage: "memorychip")
                .font(Theme.body(12))
                .foregroundStyle(Theme.warn)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("game-memory-warning")
        }
        HStack(spacing: 10) {
            switch resolvedItem.state {
            case .built:
                let canPlay = !chain.running && DeviceCompat.canRun
                Button { dismiss(); shelf.play(resolvedItem) } label: {
                    Label(chain.running ? "Build en cours…" : "Jouer", systemImage: "play.fill")
                        .font(Theme.display(16, .bold))
                        .foregroundStyle(canPlay ? palette.onPrimary : Theme.dim)
                        .frame(maxWidth: .infinity).frame(height: 50)
                        .background(Capsule().fill(canPlay ? palette.primary : Theme.raised))
                }
                .buttonStyle(.plain).disabled(!canPlay)
            case .notBuilt:
                let ok = (library.keysPresent || item.kind == "NUP") && DeviceCompat.canRun
                Button { dismiss(); shelf.build(item, library: library, chain: chain, queue: queue) } label: {
                    Label(chain.running ? "Mettre en file" : "Build", systemImage: chain.running ? "list.number" : "hammer.fill")
                        .font(Theme.display(16, .bold))
                        .foregroundStyle(ok ? palette.onPrimary : Theme.dim)
                        .frame(maxWidth: .infinity).frame(height: 50)
                        .background(Capsule().fill(ok ? palette.primary : Theme.raised))
                }
                .buttonStyle(.plain).disabled(!ok)
            case .paused:
                let canResume = !chain.running && DeviceCompat.canRun
                Button { dismiss(); shelf.resume(item, library: library, chain: chain, queue: queue) } label: {
                    Label("Reprendre", systemImage: "play.fill")
                        .font(Theme.display(16, .bold))
                        .foregroundStyle(canResume ? Theme.onAccent : Theme.dim)
                        .frame(maxWidth: .infinity).frame(height: 50)
                        .background(Capsule().fill(canResume ? Theme.warn : Theme.raised))
                }
                .buttonStyle(.plain).disabled(!canResume)
            case .building:
                Button { dismiss(); shelf.requestedBuildTab = "builds"; shelf.requestedTab = "Build" } label: {
                    Label("Voir le build", systemImage: "list.bullet.rectangle")
                        .font(Theme.display(16, .bold))
                        .foregroundStyle(Theme.text)
                        .frame(maxWidth: .infinity).frame(height: 50)
                        .background(Capsule().fill(Theme.raised))
                }
                .buttonStyle(.plain)
            case .cloudOnly:
                Button { if let r = item.remote { sources.download(r) }; dismiss() } label: {
                    Label("Télécharger", systemImage: "icloud.and.arrow.down")
                        .font(Theme.display(16, .bold))
                        .foregroundStyle(palette.onPrimary)
                        .frame(maxWidth: .infinity).frame(height: 50)
                        .background(Capsule().fill(palette.primary))
                }
                .buttonStyle(.plain)
            case .downloading:
                let canCancel = sources.downloads[item.remote?.id ?? ""]?.cancellable ?? false
                Button { if let r = item.remote { sources.cancel(r) }; dismiss() } label: {
                    Label("Annuler", systemImage: "xmark")
                        .font(Theme.display(16, .bold))
                        .foregroundStyle(Theme.error)
                        .frame(maxWidth: .infinity).frame(height: 50)
                        .background(Capsule().fill(Theme.raised))
                }
                .buttonStyle(.plain).disabled(!canCancel)
            }
            if local && resolvedItem.state != .building {
                Button { shelf.confirmDelete = item; dismiss() } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.error)
                        .frame(width: 50, height: 50)
                        .background(Circle().fill(Theme.raised))
                }
                .buttonStyle(.plain).disabled(chain.running)
            }
        }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private func loadPerfMeta() {
        customProfiles = CustomProfilesStore.load(from: GameSettingsFile.customProfilesURL)
        let tid = id
        let built = isBuilt
        let docs = Engine.documents
        let bundle = Bundle.main.bundleURL
        if !tid.isEmpty {
            // the memory advisory: the core reads the game's table and measures this device (os_proc_available_memory, the address space), off the main thread
            Task.detached(priority: .utility) {
                let fit = MemoryFitView.load(titleID: tid, documents: docs, bundle: bundle)
                await MainActor.run { self.memoryFit = fit }
            }
        }
        Task.detached(priority: .userInitiated) {
            let rec = tid.isEmpty ? nil : SessionTelemetryStore.load(titleID: tid, documentsDir: docs)
            let gfx = GameGfxFeatureDetector.detect(titleID: tid, documentsDir: docs, bundleDir: bundle)
            let plan = (!tid.isEmpty && built) ? await ShaderPrep.shared.planNow(tid) : nil
            await MainActor.run {
                self.sessionRecord = rec
                self.gfxFeatures = gfx
                self.shaderPlan = plan
            }
        }
    }

    private var tiles: some View {
        HStack(spacing: 10) {
            tile("Shaders", sizes.shaders > 0 ? byteText(sizes.shaders) : "—")
            tile("Sauvegardes", snaps.isEmpty ? String(localized: "Aucune") : (snaps.count == 1 ? String(localized: "1 copie") : String(localized: "\(snaps.count) copies")))
            tile("Build", sizes.build > 0 ? byteText(sizes.build) : "—")
        }
    }

    private func tile(_ label: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(Theme.body(11)).foregroundStyle(Theme.muted)
            Text(value).font(Theme.display(16, .semibold)).foregroundStyle(Theme.text).lineLimit(1).minimumScaleFactor(0.7)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surface))
    }

    /// « Ancien moteur » above the tabs (`EngineRebuildBannerLogic`): why « Jouer » became « Build », or that a game still playable with its own engine
    /// gets the new engine only once rebuilt, with « Reconstruire » right there.
    private func engineRebuildBanner(palette: CoverPalette) -> some View {
        let state = resolvedItem.state
        let banner = EngineRebuildBannerLogic.banner(
            staleReason: state == .notBuilt ? item.staleReason : nil,
            previousEngineNote: state == .built ? (resolvedItem.previousEngineNote ?? item.previousEngineNote) : nil,
            busy: state == .building || state == .paused,
            isPlayer: ExportedGame.isPlayer)
        return Group {
            if let banner {
                let must = banner.kind == .mustRebuild
                let tint = must ? Theme.warn : Theme.accent
                let canRebuild = (item.importEntry != nil || item.external != nil)
                    && (library.keysPresent || item.kind == "NUP") && DeviceCompat.canRun
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(banner.title, systemImage: must ? "exclamationmark.arrow.triangle.2.circlepath" : "arrow.triangle.2.circlepath")
                            .font(Theme.body(14, .semibold)).foregroundStyle(tint)
                        Text(banner.detail)
                            .font(Theme.body(13)).foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                        if let reason = banner.reason {
                            Text(verbatim: reason)
                                .font(Theme.body(11)).foregroundStyle(Theme.dim)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: EngineRebuildBannerLogic.accessibilityText(banner)))
                    .accessibilityHint(Text(verbatim: banner.reason ?? ""))
                    .accessibilityAddTraits(.isHeader)
                    Button {
                        dismiss()
                        if must { shelf.build(item, library: library, chain: chain, queue: queue) }
                        else { shelf.enqueue(item, library: library, chain: chain, queue: queue) }
                    } label: {
                        Label(chain.running ? String(localized: "Reconstruire (mettre en file)") : String(localized: "Reconstruire"),
                              systemImage: "arrow.clockwise")
                            .font(Theme.body(14, .semibold))
                            .foregroundStyle(canRebuild ? palette.onPrimary : Theme.dim)
                            .frame(maxWidth: .infinity).frame(minHeight: 44)
                            .background(Capsule().fill(canRebuild ? palette.primary : Theme.raised))
                    }
                    .buttonStyle(.plain).disabled(!canRebuild)
                    .accessibilityIdentifier("game-engine-rebuild")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tint.opacity(0.14)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(tint.opacity(0.5), lineWidth: 1))
                .accessibilityIdentifier("game-engine-banner")
            }
        }
    }

    /// « Une sauvegarde plus récente est sur le NAS » : a row, not an alert; nothing moves until the person confirms.
    private var nasSaveBanner: some View {
        Group {
            if !ExportedGame.isPlayer, let found = saveSync.newer(for: id) {
                let busy = restoringBackupID == found.zip.id
                VStack(alignment: .leading, spacing: 8) {
                    Label(String(localized: "Une sauvegarde plus récente est sur la NAS (\(found.manifest.deviceName), \(Self.relativeDateText(found.savedAt)))."),
                          systemImage: "externaldrive.badge.icloud")
                        .font(Theme.body(13, .medium)).foregroundStyle(Theme.accent)
                        .fixedSize(horizontal: false, vertical: true)
                    if busy {
                        HStack(spacing: 10) {
                            ProgressView(value: restoreProgress)
                            Button("Annuler") { restoreCancel?.set() }.font(Theme.body(13, .semibold))
                        }
                    } else {
                        HStack(spacing: 16) {
                            Button("Restaurer") { confirmNasSave = found }
                                .font(Theme.body(13, .semibold)).disabled(chain.running || restoringRemoteBackup)
                            Button("Ignorer") { saveSync.dismiss(found) }
                                .font(Theme.body(13, .medium)).foregroundStyle(Theme.dim)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.accent.opacity(0.12)))
                .accessibilityIdentifier("game-nas-save")
            }
        }
    }

    /// In the background, never while a build or a game runs; throttled (a minute here, ten in the foreground).
    private func checkNasSave() {
        guard isBuilt, !id.isEmpty, !chain.running, shelf.playing == nil else { return }
        SaveSyncCheck.shared.check(titleIDs: [id], interval: 60)
    }

    private var feedbackBanner: some View {
        Group {
            if let feedback {
                Label(feedback.text, systemImage: feedback.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(Theme.body(13, .medium)).foregroundStyle(feedback.ok ? Theme.ok : Theme.error)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill((feedback.ok ? Theme.ok : Theme.error).opacity(0.12)))
                    .accessibilityIdentifier("game-feedback")
            }
        }
    }

    private struct DiagnosisKey: Hashable { let rc: Int32?; let running: Bool; let game: String? }

    /// Only the game whose run failed, only for a real failure; the logs are read off the main thread.
    private func loadDiagnosis() async {
        // a failed hot re-assembly is not a failed build: its own message says why (the logs of the last build would tell another story)
        guard !chain.running, !chain.lastRunWasReassembly, let rc = chain.lastRC, CrashDoctor.isFailure(rc), !id.isEmpty,
              let failed = chain.lastRunGameID, failed.caseInsensitiveCompare(id) == .orderedSame else { diagnosis = nil; return }
        diagnosis = await CrashDoctor.diagnose(rc: rc, container: chain.lastRunContainer)
    }

    @ViewBuilder private var diagnosisCard: some View {
        if let d = diagnosis {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "stethoscope").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.warn).frame(width: 22)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(d.headline).font(Theme.body(15, .semibold)).foregroundStyle(Theme.warn)
                        Text(d.explanation).font(Theme.body(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let fix = d.fix {
                    CapsuleButton(title: fix.title, kind: .secondary, height: 40, font: 14) { confirmFix = true }
                        .accessibilityIdentifier("diagnosis-fix")
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.surface))
            .accessibilityIdentifier("game-diagnosis")
        }
    }

    @ViewBuilder private func remoteSaveAction(_ accentColor: Color) -> some View {
        if isBuilt && !id.isEmpty && !UploadStore.shared.targets.isEmpty {
            Button { openRemoteBackups() } label: {
                Text(verbatim: "从 NAS 还原").font(Theme.body(15, .semibold)).lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(chain.running ? Theme.dim : accentColor)
            }.buttonStyle(.plain).disabled(chain.running)
        }
    }
    private func saveTimelineAction() -> some View { SaveTimelineButton(titleID: id, gameName: item.name) { reload() } }
    private func shareSaveAction(_ accentColor: Color) -> some View {
        Button { shareLiveSave() } label: {
            Text(verbatim: "分享存档").font(Theme.body(15, .semibold)).lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(accentColor)
        }.buttonStyle(.plain).disabled(id.isEmpty)
    }
    private func importSaveAction(_ accentColor: Color) -> some View {
        Button { pickingSaveImport = true } label: {
            Text(verbatim: "导入存档").font(Theme.body(15, .semibold)).lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(chain.running ? Theme.dim : accentColor)
        }.buttonStyle(.plain).disabled(id.isEmpty || chain.running)
    }
    private func coverSaveAction(_ accentColor: Color) -> some View {
        Button { dismiss(); shelf.pickingCover = item } label: {
            Text(verbatim: "上传封面").font(Theme.body(15, .semibold)).lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(accentColor)
        }.buttonStyle(.plain).disabled(id.isEmpty)
            .accessibilityIdentifier("game-saves-cover")
    }
    private func copySaveAction(_ accentColor: Color) -> some View {
        Button { copySave() } label: {
            Text(verbatim: "做副本").font(Theme.body(15, .semibold)).lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(accentColor)
        }.buttonStyle(.plain).disabled(id.isEmpty)
    }

    private func saveActionChip<Content: View>(_ accentColor: Color, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .background(Capsule().fill(accentColor.opacity(0.14)))
            .contentShape(Capsule())
    }

    private func savesCard(palette: CoverPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Save actions as a 3-column chip grid (0.3.43): in one HStack the
            // Chinese labels wrapped character-by-character into vertical text
            // on a 375-393 pt iPhone (ViewThatFits thought that "fit").
            // Grid cells give every label its full width on one line; with the
            // NAS action there are six chips (3+3), without it five (3+2).
            SectionLabel(title: "存档")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 200), spacing: 8)], spacing: 8) {
                saveActionChip(palette.bright) { saveTimelineAction() }
                saveActionChip(palette.bright) { importSaveAction(palette.bright) }
                saveActionChip(palette.bright) { shareSaveAction(palette.bright) }
                saveActionChip(palette.bright) { coverSaveAction(palette.bright) }
                saveActionChip(palette.bright) { copySaveAction(palette.bright) }
                if isBuilt && !id.isEmpty && !UploadStore.shared.targets.isEmpty {
                    saveActionChip(palette.bright) { remoteSaveAction(palette.bright) }
                }
            }
            Text(verbatim: "导入存档可选 .zip、文件夹，或单个存档文件（如 MUD64.8），不用先压缩；导入前自动备份原存档。")
                .font(Theme.body(13)).foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
            CoverLibraryStrip(titleID: id) {
                library.refresh()
                feedback = ("封面已更换。", true)
            }
            if snaps.isEmpty {
                Text("Aucune copie. Une copie se fait toute seule avant chaque partie, et au lancement suivant si la sauvegarde a changé ; la frise garde tout sur 24 h, puis une copie par jour pendant 2 semaines, puis une par semaine.").font(Theme.body(12)).foregroundStyle(Theme.muted)
            }
            ForEach(snaps.prefix(5)) { s in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.relativeDateText(s.date))
                            .font(Theme.body(15, .semibold))
                            .foregroundStyle(Theme.text)
                        Text(verbatim: "\(Saves.humanStamp.string(from: s.date)) · \(s.origin.label) · \(byteText(s.bytes))")
                            .font(Theme.body(12))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button("Restaurer") { restoring = s }.font(Theme.body(14, .semibold)).foregroundStyle(palette.bright)
                    Button {
                        let r = Saves.exportArchive(s, gameName: item.name)
                        if let u = r.url { shareURL = u; feedback = (r.message, true) }
                        else { feedback = (r.message, false) }
                    } label: {
                        Image(systemName: "square.and.arrow.up").foregroundStyle(Theme.muted)
                    }
                    SendToSourceMenu(file: s.payload, kind: .save, title: s.folder, components: UploadStore.components(for: s)) {
                        HStack(spacing: 4) {
                            Image(systemName: "icloud.and.arrow.up").font(.system(size: 11, weight: .semibold))
                            Text("Envoyer").font(Theme.body(11, .semibold))
                        }
                        .foregroundStyle(palette.bright)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(palette.bright.opacity(0.16)))
                    }
                    Button { if Saves.delete(s) { reload() } } label: { Image(systemName: "trash").foregroundStyle(Theme.error.opacity(0.8)) }
                }
                .buttonStyle(.plain)
            }
            if snaps.count > 5 { Text(snaps.count == 6 ? String(localized: "+ 1 autre dans Réglages › Avancé › Stockage") : String(localized: "+ \(snaps.count - 5) autres dans Réglages › Avancé › Stockage")).font(Theme.body(11)).foregroundStyle(Theme.dim) }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.surface))
    }

    private var storageCard: some View {
        let local = item.importEntry != nil || item.game != nil || item.external != nil
        let totalGameBytes = item.size + sizes.build + sizes.shaders
        return GroupCard {
            HStack(spacing: 10) {
                ListRow(
                    title: "Taille du jeu",
                    value: totalGameBytes > 0 ? byteText(totalGameBytes) : "—",
                    symbol: "internaldrive",
                    chevron: false
                )
                if local && resolvedItem.state != .building {
                    Button {
                        shelf.confirmDelete = item
                        dismiss()
                    } label: {
                        Image(systemName: "trash.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.error)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Theme.error.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                    .disabled(chain.running)
                    .padding(.trailing, 14)
                    .accessibilityLabel("Supprimer le jeu")
                    .accessibilityIdentifier("game-storage-delete")
                }
            }
            Hairline()
            ListRow(title: "Fichier du jeu", value: item.size > 0 ? byteText(item.size) : "—", chevron: false)
            Hairline()
            ListRow(title: "Build", value: sizes.build > 0 ? byteText(sizes.build) : "—", chevron: false)
            if let note = item.engineNote {
                Hairline()
                ListRow(title: Text("Moteur du build"), value: Text("à jour"), valueTint: Theme.ok, chevron: false, caption: Text(verbatim: note))
            } else if let note = item.previousEngineNote {
                Hairline()
                ListRow(title: Text("Moteur du build"), value: Text("précédent"), valueTint: Theme.warn, chevron: false, caption: Text(verbatim: note))
            }
            Hairline()
            ListRow(title: "Libre sur cet \(DeviceCompat.deviceWord)", value: byteText(library.freeBytes), chevron: false)
        }
    }

    private func shareLiveSave() {
        let r = Saves.exportArchive(titleID: id, gameName: item.name)
        if let u = r.url {
            shareURL = u
            feedback = (r.message, true)
        } else {
            feedback = (r.message, false)
        }
    }

    private func copySave() {
        if Saves.snapshot(titleID: id, origin: .manuelle) != nil {
            feedback = (String(localized: "Copie de la sauvegarde faite."), true)
        } else {
            feedback = (String(localized: "Pas de copie : ce jeu n'a pas encore de sauvegarde."), false)
        }
        reload()
    }

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()

    fileprivate static func relativeDateText(_ date: Date) -> String {
        relativeDateFormatter.localizedString(for: date, relativeTo: Date())
    }

    private func refreshGuideLine() {
        guard !id.isEmpty else { return }
        let s = GameGuideLogic.summary(notes: !GameGuide.notes(id).isEmpty, images: GameGuide.images(id).count)
        guard let s else { guideLine = String(localized: "vide"); return }
        var parts: [String] = []
        if s.notes { parts.append(String(localized: "notes")) }
        if s.images == 1 { parts.append(String(localized: "1 image")) } else if s.images > 1 { parts.append(String(localized: "\(s.images) images")) }
        guideLine = parts.joined(separator: " · ")
    }

    private func reload() {
        if game == nil || !(game?.built ?? false) { library.refresh() }
        snaps = id.isEmpty ? [] : Saves.snapshots(for: id)
        captures = id.isEmpty ? [] : GameCaptures.list(for: id)
        let mods = Mods.list(titleId: id)
        let on = mods.filter(\.enabled).count
        if mods.isEmpty { modsLine = String(localized: "aucun") }
        else if on == 0 { modsLine = mods.count == 1 ? String(localized: "1 désactivé") : String(localized: "\(mods.count) désactivés") }
        else { modsLine = on == 1 ? String(localized: "1 actif") : String(localized: "\(on) actifs") }
        if Mods.rebuildNeeded(titleId: id), item.state == .built { modsLine += " · " + String(localized: "à reconstruire") }
        let gid = id
        Task.detached {
            let build = gid.isEmpty ? 0 : Storage.sizeOffMain(Engine.gameDir(gid))
            let sh = gid.isEmpty ? 0 : Self.shaderBytes(forTitleID: gid)
            await MainActor.run { sizes = (build, sh) }
        }
    }

    /// Sums shader packs stored under `Documents/shaders/<profile>/<tid>` (and legacy `Documents/shaders/<tid>`).
    nonisolated private static func shaderBytes(forTitleID tid: String) -> Int64 {
        let fm = FileManager.default
        let root = Engine.documents.appendingPathComponent("shaders", isDirectory: true)
        var total: Int64 = 0
        let direct = root.appendingPathComponent(tid, isDirectory: true)
        if fm.fileExists(atPath: direct.path) {
            total += Storage.sizeOffMain(direct)
        }
        if let profiles = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for profileDir in profiles {
                guard profileDir.lastPathComponent.caseInsensitiveCompare(tid) != .orderedSame else { continue }
                let isDir = (try? profileDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                let candidate = profileDir.appendingPathComponent(tid, isDirectory: true)
                if fm.fileExists(atPath: candidate.path) {
                    total += Storage.sizeOffMain(candidate)
                }
            }
        }
        return total
    }

    private func openRemoteBackups() {
        let tid = id
        guard !tid.isEmpty else { return }
        remoteBackupsTask?.cancel()
        remoteBackups = []
        remoteBackupError = nil
        loadingRemoteBackups = true
        showRemoteBackups = true
        remoteBackupsTask = Task {
            let found = await SourceRemoteFiles.listSaveBackups(titleID: tid)
            guard !Task.isCancelled else { return }   // a newer listing (or the sheet closing) owns the state now
            remoteBackups = found
            loadingRemoteBackups = false
        }
    }

    /// `pinFirst`: the NAS-newer-save path: the current save is first snapshotted and pinned (« avant-sync-nas »); the page shows the errors (no list is open).
    private func restoreRemoteBackup(_ remote: RemoteSourceFile, pinFirst: Bool = false) {
        let tid = id
        let gameName = item.name
        guard !tid.isEmpty, !restoringRemoteBackup else { return }
        // said, not swallowed: a build may have started after the list was opened
        guard !chain.running else {
            remoteBackupError = String(localized: "Un build est en cours : la sauvegarde ne peut pas être remplacée maintenant.")
            if pinFirst { feedback = (remoteBackupError ?? "", false); remoteBackupError = nil }
            return
        }
        let cancel = CancelFlag()
        restoringRemoteBackup = true
        restoringBackupID = remote.id
        restoreProgress = 0
        restoreCancel = cancel
        remoteBackupError = nil
        Task {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("nas-save-\(UUID().uuidString).zip")
            let dl = await SourceRemoteFiles.download(remote, to: tmp, cancel: cancel) { done, total in
                let fraction = total > 0 ? min(1, Double(done) / Double(total)) : 0
                Task { @MainActor in if restoringBackupID == remote.id { restoreProgress = fraction } }
            }
            if case .failure(let err) = dl {
                try? FileManager.default.removeItem(at: tmp)
                restoringRemoteBackup = false
                restoringBackupID = nil
                restoreCancel = nil
                // the list stays open with the reason: another backup (or another try) is one tap away
                remoteBackupError = err.isCancelled ? nil : err.text
                if pinFirst { feedback = remoteBackupError.map { ($0, false) }; remoteBackupError = nil }
                return
            }
            // the download took time: a build (or a hot re-assembly) may have started meanwhile and now reads that save folder
            if chain.running || cancel.isSet {
                try? FileManager.default.removeItem(at: tmp)
                restoringRemoteBackup = false
                restoringBackupID = nil
                restoreCancel = nil
                remoteBackupError = cancel.isSet ? nil
                    : String(localized: "Un build est en cours : la sauvegarde ne peut pas être remplacée maintenant.")
                if pinFirst { feedback = remoteBackupError.map { ($0, false) }; remoteBackupError = nil }
                return
            }
            // nothing is lost: the current save is kept (manual, pinned) before the NAS one takes its place; no snapshot, no replacement
            if pinFirst, FileManager.default.fileExists(atPath: Saves.liveSave(tid).path) {
                guard let kept = Saves.snapshot(titleID: tid, origin: .manuelle, label: "avant-sync-nas") else {
                    try? FileManager.default.removeItem(at: tmp)
                    restoringRemoteBackup = false
                    restoringBackupID = nil
                    restoreCancel = nil
                    feedback = (String(localized: "Impossible de garder la sauvegarde actuelle : restauration annulée."), false)
                    return
                }
                if !Saves.setPinned(kept, true) { RunJournal.app("sync NAS : snapshot \(kept.folder) créé mais non épinglé (\(tid))") }
            }
            let outcome: (String, Bool) = await Task.detached(priority: .userInitiated) {
                defer { try? FileManager.default.removeItem(at: tmp) }
                switch dl {
                case .success(let zipURL):
                    let res = JKSV.importBackup(from: zipURL, titleID: tid, gameName: gameName)
                    return (res.message, res.ok)
                case .failure(let err):
                    return (err.text, false)
                }
            }.value
            restoringRemoteBackup = false
            restoringBackupID = nil
            restoreCancel = nil
            if outcome.1 {
                showRemoteBackups = false
                feedback = outcome
                SaveSyncCheck.shared.clear(titleID: tid)
            } else if pinFirst {
                feedback = outcome
            } else {
                remoteBackupError = outcome.0
            }
            reload()
        }
    }

    private func exportShaderPack() {
        let tid = id
        let flags = game?.flags ?? 0
        Task {
            switch await ShaderPackTransfer.exportPack(titleID: tid, flags: flags) {
            case .success(let url):
                shareURL = url
            case .failure(let err):
                feedback = (err.localizedDescription, false)
            }
        }
    }

    /// The game's card (`CompatCardLogic`) as a text file to share: measurements only, scrubbed like the logs.
    private func shareCompatCard() {
        let tid = id
        let name = item.name
        let docs = Engine.documents
        Task.detached(priority: .userInitiated) {
            let facts = CompatCardLogic.Facts(
                title: name, titleID: tid, appVersion: HostSurfaceProbe.appVersion, device: DeviceCompat.hardwareModel(),
                engine: HostSurfaceProbe.engineName(path: HostSurfaceProbe.activeEnginePath()),
                session: SessionTelemetryStore.load(titleID: tid, documentsDir: docs),
                settings: GameSettingsFile.allExplicitRows(tid))
            let text = LogRedactor.redact(CompatCardLogic.text(facts))
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent("logs-\(Int(Date().timeIntervalSince1970))-card", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent("\(name.replacingOccurrences(of: "/", with: "-")) - fiche.txt")
            let ok = (try? text.write(to: dest, atomically: true, encoding: .utf8)) != nil
            await MainActor.run { if ok { shareURL = dest } else { feedback = (String(localized: "La fiche n'a pas pu être écrite."), false) } }
        }
    }

    /// The tail of every log, as one zip the share sheet can take out (scrubbed: DiagnosticLogs, LogRedactor).
    private func shareLogs() {
        shareURL = DiagnosticLogs.zip(name: item.name)
    }
}

extension URL: Identifiable { public var id: String { absoluteString } }

extension Storage {
    /// `size(of:)` is main-actor in `Storage`; the sheet measures big folders off the main thread.
    nonisolated static func sizeOffMain(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        let e = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .totalFileAllocatedSizeKey], options: [], errorHandler: nil)
        while let f = e?.nextObject() as? URL {
            let v = try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
            total += Int64(v?.totalFileAllocatedSize ?? v?.fileSize ?? 0)
        }
        return total
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        // A file the app wrote in tmp/ only to share it goes once the sheet is done (shared or dismissed): it used to stay until iOS
        // emptied tmp/, hundreds of megabytes for a shader pack. The user's own files (captures, IPAs in Documents) are never touched.
        let url = self.url
        vc.completionWithItemsHandler = { _, _, _, _ in
            if TempSweepLogic.removeAfterShare(url, tmpRoot: FileManager.default.temporaryDirectory) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return vc
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

private struct CapturePreviewSheet: View {
    let url: URL
    let onShare: () -> Void
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.ground.ignoresSafeArea()
                if let img = UIImage(contentsOfFile: url.path) {
                    Image(uiImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding()
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Fermer") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(action: onShare) { Image(systemName: "square.and.arrow.up") }
                    Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Cover chooser

/// « Choisir une couverture… »: the Photos picker (no permission prompt) or a file; aspect preserved,
/// longest side capped at 2560, JPEG 0.92, written as `games/<id>/cover.jpg` (a wide high-resolution
/// image then renders as a full-frame clear Top Shelf on export).  `icon.jpg` (the package's own) is what the library shows,
/// the library prefers `cover.jpg` over it, and a build never touches `cover.jpg`.
struct CoverChooser: ViewModifier {
    @EnvironmentObject private var shelf: Shelf
    @EnvironmentObject private var library: LibraryStore
    @State private var photos = false
    @State private var files = false
    @State private var pendingFilesPicker = false
    @State private var photo: PhotosPickerItem?

    func body(content: Content) -> some View {
        content
            .confirmationDialog("Choisir une couverture", isPresented: Binding(get: { shelf.pickingCover != nil && !photos && !files && !pendingFilesPicker },
                                                                              set: { if !$0 && !photos && !files && !pendingFilesPicker { shelf.pickingCover = nil } }),
                                titleVisibility: .visible) {
                Button("Photothèque…") { photos = true }
                Button("Fichiers…") {
                    if ImportMode.copyOnly {
                        pendingFilesPicker = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            files = true
                            pendingFilesPicker = false
                        }
                    } else {
                        files = true
                    }
                }
                if let it = shelf.pickingCover, let id = it.game?.id ?? it.titleId,
                   FileManager.default.fileExists(atPath: Engine.gameDir(id).appendingPathComponent("cover.jpg").path) {
                    Button("Retirer la couverture choisie", role: .destructive) { remove(id) }
                }
                Button("Annuler", role: .cancel) { shelf.pickingCover = nil }
            } message: { Text(shelf.pickingCover?.name ?? "") }
            .photosPicker(isPresented: $photos, selection: $photo, matching: .images)
            .onChange(of: photo) { _, new in
                guard let new else { return }
                Task {
                    if let data = try? await new.loadTransferable(type: Data.self) { apply(data) }
                    photo = nil; photos = false
                }
            }
            .onChange(of: photos) { _, on in if !on && !files { if photo == nil { shelf.pickingCover = nil } } }
            .safeFileImporter(isPresented: $files, allowedContentTypes: [.image]) { result in
                if case .success(let url) = result {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) { apply(data) } else { shelf.pickingCover = nil }
                } else {
                    shelf.pickingCover = nil
                }
                files = false
            }
    }

    private func apply(_ data: Data) {
        defer { shelf.pickingCover = nil }
        guard let item = shelf.pickingCover, let id = item.game?.id ?? item.titleId, UIImage(data: data) != nil else {
            shelf.notice = String(localized: "Couverture non changée : ce jeu n'a pas d'identifiant de titre ou l'image est illisible.")
            return
        }
        guard CoverUpload.write(data, titleID: id) else {
            shelf.notice = String(localized: "Couverture non changée : ce jeu n'a pas d'identifiant de titre ou l'image est illisible.")
            return
        }
        shelf.notice = String(localized: "« \(item.name) » a la couverture que tu as choisie.")
        library.refresh()
    }

    private func remove(_ id: String) {
        let dir = Engine.gameDir(id)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("cover.jpg"))
        shelf.notice = String(localized: "Couverture retirée : l'icône du paquet revient.")
        shelf.pickingCover = nil
        library.refresh()
    }
}

extension View { func coverChooser() -> some View { modifier(CoverChooser()) } }

private struct GameAirBadgeCard: View {
    let titleID: String
    let gameName: String
    let plan: ShaderPrep.Plan
    let accent: Color
    @ObservedObject private var prep = ShaderPrep.shared
    @Environment(\.gameOnAccent) private var gameOnAccent

    var body: some View {
        let totalAll = plan.airCount + plan.total
        let airPct = totalAll > 0 ? Int((Double(plan.airCount) * 100.0 / Double(totalAll)).rounded()) : 0
        let queued = prep.current == titleID || prep.queue.contains { $0.id.caseInsensitiveCompare(titleID) == .orderedSame }
        let complete = ShaderPrep.shared.isComplete(plan)

        HStack(spacing: 10) {
            Image(systemName: plan.airCount > 0 ? "cpu.fill" : "sparkles")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(plan.total == 0 && plan.airCount > 0 ? Theme.ok : accent)

            VStack(alignment: .leading, spacing: 2) {
                if plan.airCount > 0 && plan.total == 0 {
                    Text("AIR 100 %")
                        .font(Theme.display(13, .bold))
                        .foregroundStyle(Theme.ok)
                    Text("Prêt sans compilation en jeu")
                        .font(Theme.body(11))
                        .foregroundStyle(Theme.muted)
                } else if plan.airCount > 0 {
                    Text("AIR \(airPct) % · .metal \(plan.prepared)/\(plan.total)")
                        .font(Theme.display(13, .bold))
                        .foregroundStyle(Theme.text)
                    Text(complete ? "Reliquat .metal prêt" : "Préparation .metal requise")
                        .font(Theme.body(11))
                        .foregroundStyle(Theme.muted)
                } else {
                    Text(".metal · \(plan.prepared)/\(plan.total) préparés")
                        .font(Theme.display(13, .bold))
                        .foregroundStyle(Theme.text)
                    Text(complete ? "Shaders prêts" : "Compilation .metal recommandée")
                        .font(Theme.body(11))
                        .foregroundStyle(Theme.muted)
                }
            }

            Spacer()

            if !complete && plan.total > 0 {
                if queued {
                    Text("En cours…")
                        .font(Theme.body(11, .semibold))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(accent.opacity(0.16)))
                } else {
                    Button("Préparer") {
                        ShaderPrep.shared.enqueue(titleID, name: gameName, scope: ShaderPrep.shared.defaultScope(plan))
                    }
                    .font(Theme.display(12, .bold))
                    .foregroundStyle(gameOnAccent)
                    .padding(.horizontal, 12).frame(height: 28)
                    .background(Capsule().fill(accent))
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.surface)
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.line))
        )
    }
}

private struct RemoteSaveBackupsSheet: View {
    let gameName: String
    let backups: [RemoteSourceFile]
    let loading: Bool
    /// The backup being fetched and restored: only its row shows the progress.
    let restoringID: String?
    let progress: Double
    let error: String?
    /// A build runs: nothing can be restored now (the rows say so instead of doing nothing).
    let blocked: Bool
    let accent: Color
    let onRestore: (RemoteSourceFile) -> Void
    let onCancelRestore: () -> Void
    let onClose: () -> Void
    @State private var confirmCandidate: RemoteSourceFile?

    private var restoring: Bool { restoringID != nil }

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(Theme.body(13)).foregroundStyle(Theme.error)
                } else if blocked && !restoring {
                    Label("Un build est en cours : la restauration attendra qu'il soit fini.", systemImage: "hourglass")
                        .font(Theme.body(13)).foregroundStyle(Theme.warn)
                }
                if loading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Recherche des sauvegardes sur la NAS…").font(Theme.body(14)).foregroundStyle(Theme.muted)
                    }
                } else if backups.isEmpty {
                    Text("Aucune sauvegarde trouvée dans SaveBackups pour « \(gameName) ».")
                        .font(Theme.body(14))
                        .foregroundStyle(Theme.muted)
                } else {
                    ForEach(backups) { entry in
                        Button { confirmCandidate = entry } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(entry.name).font(Theme.body(14, .semibold)).foregroundStyle(Theme.text)
                                        Text(verbatim: "\(entry.sourceName) · \(byteText(entry.size))")
                                            .font(Theme.body(12)).foregroundStyle(Theme.muted)
                                    }
                                    Spacer()
                                    if restoringID == entry.id {
                                        Text(verbatim: "\(Int((progress * 100).rounded())) %")
                                            .font(Theme.body(12, .semibold)).foregroundStyle(Theme.muted).monospacedDigit()
                                    } else {
                                        Text("Restaurer").font(Theme.body(13, .semibold))
                                            .foregroundStyle(restoring || blocked ? Theme.dim : accent)
                                    }
                                }
                                if restoringID == entry.id {
                                    ProgressView(value: progress)
                                }
                            }
                        }
                        .disabled(restoring || blocked)
                    }
                }
            }
            .navigationTitle("Sauvegardes NAS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if restoring {
                        Button("Annuler", role: .cancel, action: onCancelRestore)
                    } else {
                        Button("Fermer", action: onClose)
                    }
                }
            }
            .alert(
                "Restaurer cette sauvegarde ?",
                isPresented: Binding(get: { confirmCandidate != nil }, set: { if !$0 { confirmCandidate = nil } }),
                presenting: confirmCandidate
            ) { entry in
                Button("Restaurer") {
                    confirmCandidate = nil
                    onRestore(entry)
                }
                Button("Annuler", role: .cancel) { confirmCandidate = nil }
            } message: { entry in
                Text("« \(entry.name) » remplacera la sauvegarde actuelle (une copie « avant-import » est d'abord conservée).")
            }
        }
        .interactiveDismissDisabled(restoring)
        .preferredColorScheme(.dark)
    }
}

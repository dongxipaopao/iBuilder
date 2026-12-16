import SwiftUI
import UniformTypeIdentifiers

/// What a launch does about the run before it, once per process, from whichever library is shown first (the portrait one, or the iPhone's
/// landscape console one): the verdict on a run iOS ended (`RunJournal.previousRun`), the build to resume, the flag doctor's test boot.
@MainActor
enum LaunchRecovery {
    private static var done = false

    /// The verdict to show, the first time only; nil after (or when the previous run ended cleanly).
    static func run(library: LibraryStore, chain: ChainRunner, queue: BuildQueue, shelf: Shelf) async -> RunJournal.Verdict? {
        ResumeBuild.shared.load(library: library)
        guard !done else { return nil }
        done = true
        let previous = RunJournal.previousRun()
        ResumeBuild.shared.load(library: library)
        ResumeBuild.shared.presentAtLaunch(library: library, chain: chain, queue: queue)
        // « Médecin automatique »: the result of a test boot that ended with the process, or the crash a play run left (System/FlagDoctor.swift)
        if let line = await FlagDoctor.shared.afterLaunch(verdict: RunJournal.lastVerdict, library: library) {
            library.refresh()
            shelf.notice = line
        }
        return previous
    }
}

/// Library: NXPocketApple-inspired Cover Flow (1:1 uncropped square cover with peeking neighbors,
/// ambient cover-tinted stage glow, Outfit/DM Sans typography, pagination dots, and paired Détails + Play/Build/Download pills),
/// or a crisp 1:1 square grid.
struct LibraryView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var chain: ChainRunner
    @EnvironmentObject private var sources: SourceStore
    @EnvironmentObject private var queue: BuildQueue
    @EnvironmentObject private var shelf: Shelf
    @ObservedObject private var games = GamesFolder.shared
    @ObservedObject private var remoteCovers = RemoteCovers.shared
    @State private var grid = UIPrefs.libraryGrid
    @State private var showSearch = false
    @State private var searchText = ""
    @State private var filter: LibraryFilter = .all
    @State private var sortMode: LibrarySort = LibrarySort(rawValue: UIPrefs.librarySort) ?? .recent
    @State private var previous: RunJournal.Verdict?
    @State private var copyChoice = false
    @State private var pickFolder = false
    @State private var folderSheet: FolderImportModel?
    @State private var howTo = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.padLayout) private var pad

    enum LibraryFilter: String, CaseIterable, Identifiable {
        case all = "Tous"
        case ready = "Prêts"
        case switch2 = "Switch 2"
        case unbuilt = "À construire"
        var id: String { rawValue }
        var title: LocalizedStringKey { LocalizedStringKey(rawValue) }
    }

    private var items: [ShelfItem] {
        shelf.items(library: library, sources: sources, chain: chain, queue: queue).filter { !$0.isCompanion }
    }
    /// what the filter, the search and the sort keep of `all` (the shelf's items, computed ONCE per render by `body`: the shelf walks every
    /// game, import and remote file)
    private func filteredItems(_ all: [ShelfItem]) -> [ShelfItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = all.filter { item in
            let matchFilter: Bool = {
                switch filter {
                case .all: return true
                case .ready: return item.state == .built
                case .switch2: return item.kind == "NUP" || (item.titleId?.uppercased().hasPrefix("04") ?? false)
                case .unbuilt: return item.state == .notBuilt || item.state == .paused
                }
            }()
            guard matchFilter else { return false }
            if q.isEmpty { return true }
            return item.name.localizedCaseInsensitiveContains(q)
                || (item.titleId?.localizedCaseInsensitiveContains(q) ?? false)
        }
        return Shelf.sort(filtered, by: sortMode)
    }

    private var hasActiveFilterOrSearch: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || filter != .all || sortMode != .recent
    }

    var body: some View {
        let _ = shelf.prefsVersion
        let _ = remoteCovers.revision
        let allItems = items
        let shown = filteredItems(allItems)
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header(count: allItems.count, local: allItems.filter { $0.game != nil || $0.importEntry != nil }.count)
                    banners
                    if !allItems.isEmpty && !pad && (showSearch || hasActiveFilterOrSearch) {
                        searchAndFilters
                    }
                    if allItems.isEmpty {
                        emptyCard
                    } else if pad {
                        PadLibrary(items: allItems)
                    } else if shown.isEmpty {
                        Text("Aucun jeu ne correspond à ce filtre.")
                            .font(Theme.body(13))
                            .foregroundStyle(Theme.muted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 36)
                    } else if grid {
                        GridView(items: shown)
                    } else {
                        Spacer(minLength: 0)
                        CoverFlowStage(items: shown)
                        Spacer(minLength: 0)
                    }
                    ExportedAppsSection()
                    if let notice = shelf.notice {
                        Text(notice).font(Theme.body(12)).foregroundStyle(Theme.muted).frame(maxWidth: .infinity)
                            .onTapGesture { shelf.notice = nil }
                    }
                }
                .padding(.horizontal, Theme.inset)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .frame(maxWidth: pad ? .infinity : 700)
                .frame(minHeight: geometry.size.height, alignment: .top)
                .frame(maxWidth: .infinity)
            }
        }
        .scrollIndicators(.hidden)
        .refreshable { games.scan(); library.refresh(); sources.refreshAll() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { games.scan(); library.refresh() } }
        .onChange(of: games.files) { _, _ in library.refresh() }
        .onChange(of: library.imports) { _, imports in remoteCovers.scanLocalImports(imports) }
        .onAppear { games.prepare(); library.refresh(); remoteCovers.scanLocalImports(library.imports) }
        .task {
            if let v = await LaunchRecovery.run(library: library, chain: chain, queue: queue, shelf: shelf) { previous = v }
        }
        .confirmationDialog("Cette installation ne permet pas l'ouverture sur place", isPresented: $copyChoice, titleVisibility: .visible) {
            Button("Ouvrir le dossier Games (aucune copie)") { games.openInFiles() }
            Button("Choisir un fichier (copie temporaire)") { presentPicker() }
            Button("Annuler", role: .cancel) { }
        } message: {
            Text("Le sélecteur copiera le jeu dans l'app (espace libre : \(byteText(library.freeBytes))), puis le déplacera dans games. Déposer directement dans games ne copie rien.")
        }
        .alert("Ajouter depuis Fichiers", isPresented: $howTo) {
            Button("Ouvrir Fichiers") { games.openInFiles() }
            Button("Fermer", role: .cancel) {}
        } message: {
            Text("Dans Fichiers, touche longuement le jeu, Partager, iBuilderNX : il est ajouté là où il est, sans copie. Plusieurs fichiers (un jeu, sa mise à jour et ses DLC) peuvent être partagés ensemble.")
        }
        .fileImporter(isPresented: $pickFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { folderSheet = FolderImportModel(folder: url) }
        }
        .sheet(item: $folderSheet) { model in
            FolderImportSheet(model: model).environmentObject(sources).environmentObject(library)
        }
    }

    // MARK: Header

    private func header(count: Int, local: Int) -> some View {
        HStack(alignment: .center, spacing: 10) {
            appMark(size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text("Bibliothèque")
                    .font(Theme.display(26, .bold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle(count, local: local))
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if !pad {
                if count > 0 {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { showSearch.toggle() }
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle((showSearch || hasActiveFilterOrSearch) ? Theme.accent : Theme.text)
                            .frame(width: 40, height: 40)
                            .background(Theme.raised, in: Circle())
                            .overlay(Circle().strokeBorder((showSearch || hasActiveFilterOrSearch) ? Theme.accent.opacity(0.45) : Theme.line))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Rechercher ou filtrer")
                    .accessibilityValue(Text(showSearch ? "Affiché" : "Masqué"))
                    .accessibilityHint(Text("Affiche ou masque la recherche et les filtres de la bibliothèque."))
                }

                Menu {
                    Button { addFile() } label: { Label("Ajouter un fichier de jeu", systemImage: "doc.badge.plus") }
                    if ImportMode.copyOnly {
                        Button { howTo = true } label: { Label("Dossier indisponible avec cette signature : dépose dans Fichiers", systemImage: "folder.badge.questionmark") }
                    } else {
                        Button { pickFolder = true } label: { Label("Ajouter depuis un dossier sans copier", systemImage: "folder.badge.plus") }
                    }
                    Button { shelf.requestedTab = "Sources" } label: { Label("Depuis WebDAV, un NAS ou iCloud", systemImage: "icloud") }
                    Button { howTo = true } label: { Label("Comment ajouter depuis Fichiers", systemImage: "square.and.arrow.up") }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(Theme.onAccent)
                        .frame(width: 40, height: 40)
                        .background(Theme.deepAccent, in: Circle())
                }
                .accessibilityLabel("Ajouter un jeu")

                if count > 0 {
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) {
                            grid.toggle()
                            UIPrefs.libraryGrid = grid
                        }
                    } label: {
                        Image(systemName: grid ? "rectangle.stack.fill" : "square.grid.2x2.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.text)
                            .frame(width: 40, height: 40)
                            .background(Theme.raised, in: Circle())
                            .overlay(Circle().strokeBorder(Theme.line))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cinéma ou grille")
                    .accessibilityValue(Text(grid ? "Grille" : "Cinéma"))
                    .accessibilityHint(Text("Bascule entre l'affichage en grille et l'affichage en carrousel."))
                }
            }
        }
    }

    @ViewBuilder
    private func appMark(size: CGFloat) -> some View {
        if let img = UIImage(named: "AppIcon") {
            Image(uiImage: img)
                .resizable()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).strokeBorder(Theme.line))
                .accessibilityHidden(true)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(Theme.raised)
                    .overlay(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).strokeBorder(Theme.line))
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: size * 0.48, weight: .semibold))
                    .foregroundStyle(Theme.accent)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        }
    }

    private func addFile() {
        let signing = SigningInspector.current
        if signing.hasMismatch || signing.isWildcard { copyChoice = true } else { presentPicker() }
    }

    private func presentPicker() {
        PickerPresenter.shared.present { url in
            library.registerPicked(url)
            games.scan()
            library.refresh()
        } onCancel: { }
    }

    private var searchAndFilters: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.muted)
                TextField("Rechercher un jeu…", text: $searchText)
                    .font(Theme.body(14))
                    .foregroundStyle(Theme.text)
                    .autocorrectionDisabled()
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.dim)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.surface)
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line))
            )

            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    Menu {
                        ForEach(LibrarySort.allCases) { m in
                            Button {
                                sortMode = m
                                UIPrefs.librarySort = m.rawValue
                            } label: {
                                if sortMode == m {
                                    Label(m.title, systemImage: "checkmark")
                                } else {
                                    Text(m.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.system(size: 11, weight: .semibold))
                            Text(sortMode.title)
                                .font(Theme.body(12, .semibold))
                        }
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Theme.raised))
                    }
                    ForEach(LibraryFilter.allCases) { f in
                        let on = filter == f
                        Button {
                            withAnimation(.snappy(duration: 0.18)) { filter = f }
                        } label: {
                            Text(f.title)
                                .font(Theme.body(12, .semibold))
                                .foregroundStyle(on ? Theme.onAccent : Theme.text.opacity(0.82))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(on ? Theme.accent : Theme.surface))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }

    private func subtitle(_ count: Int, local: Int) -> String {
        var parts = [count == 0 ? String(localized: "Aucun jeu") : count == 1 ? String(localized: "1 jeu") : String(localized: "\(count) jeux")]
        if local > 0 { parts.append(String(localized: "\(local) sur l'\(DeviceCompat.deviceWord)")) }
        parts.append(library.freeBytes > 0 ? String(localized: "\(byteText(library.freeBytes)) libres") : String(localized: "espace inconnu"))
        return parts.joined(separator: " · ")
    }

    // MARK: Banners

    @ViewBuilder private var banners: some View {
        CompatBanner()
        if !library.keysPresent {
            Banner(text: "prod.keys manquant — importe-le", level: .error, symbol: "xmark") {
                shelf.requestedTab = "Réglages"
            }
        }
        ResumeBanner()
        if let previous, ResumeBuild.shared.note == nil {
            Banner(text: "iOS a mis fin au dernier run (\(previous.kindText)) — voir le log", level: .warn, symbol: "exclamationmark.triangle.fill") {
                shelf.requestedBuildTab = "builds"
                shelf.requestedTab = "Build"
                self.previous = nil
            }
        }
    }

    private var emptyCard: some View {
        VStack(spacing: 14) {
            appMark(size: 64)
            Text("Aucun jeu pour l'instant")
                .font(Theme.display(20, .semibold))
                .foregroundStyle(Theme.text)
            Text("Ajoute un .nsp, .xci, .nsz, .xcz ou .nup avec le « + », ou configure WebDAV, un NAS ou iCloud dans Réglages : ses jeux s'affichent ici.")
                .font(Theme.body(13))
                .foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            CapsuleButton(title: "Ajouter un jeu", symbol: "plus", height: 48) { shelf.requestedTab = "Build" }
                .frame(maxWidth: 240)
        }
        .padding(28)
        .frame(maxWidth: .infinity)
        .shellStitched(radius: 22)
        .padding(.top, 28)
    }
}

/// A tinted bar under the header: ✗ red, ! amber.
struct Banner: View {
    enum Level { case error, warn }
    let text: Text
    let level: Level
    let symbol: String
    let action: () -> Void

    init(text: Text, level: Level, symbol: String, action: @escaping () -> Void) {
        self.text = text; self.level = level; self.symbol = symbol; self.action = action
    }
    init(text: LocalizedStringKey, level: Level, symbol: String, action: @escaping () -> Void) {
        self.init(text: Text(text), level: level, symbol: symbol, action: action)
    }
    @_disfavoredOverload init<S: StringProtocol>(text: S, level: Level, symbol: String, action: @escaping () -> Void) {
        self.init(text: Text(verbatim: String(text)), level: level, symbol: symbol, action: action)
    }
    var body: some View {
        let tone = level == .error ? Theme.error : Theme.warn
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 13, weight: .bold)).foregroundStyle(tone)
                text.font(Theme.body(13, .medium)).foregroundStyle(tone).multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(tone.opacity(0.8))
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tone.opacity(0.15)))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Pills and tones

extension ShelfItem {
    var pill: (text: String, tone: Color) {
        switch state {
        case .cloudOnly: return (whereText ?? String(localized: "Dans le cloud"), Theme.dim)
        case .downloading: return (String(localized: "Téléchargement \(Int(progress * 100)) %"), Theme.accent)
        case .building: return (String(localized: "Build \(Int(progress * 100)) %"), Theme.accent)
        case .paused: return (String(localized: "En pause"), Theme.warn)
        case .notBuilt: return staleReason == nil ? (String(localized: "Pas construit"), Theme.accent) : (String(localized: "À reconstruire"), Theme.warn)
        case .built:
            if updateAvailable { return (String(localized: "Mise à jour"), Theme.accent) }
            return previousEngineNote == nil ? (String(localized: "Prêt"), Theme.ok) : (String(localized: "Prêt · moteur précédent"), Theme.ok)
        }
    }

    var meta: String {
        var parts: [String] = []
        if let version, !version.isEmpty { parts.append(version) }
        if let t = titleId, t.count == 16, t.hasPrefix("0100") || t.hasPrefix("0400") || kind == "NUP" {
            parts.append(kind == "NUP" ? "Switch 2 · .nup" : (kind.isEmpty ? "Switch" : "Switch · .\(kind.lowercased())"))
        } else if !kind.isEmpty { parts.append(".\(kind.lowercased())") }
        if let extras { parts.append(extras) }
        if size > 0 { parts.append(byteText(size)) }
        switch state {
        case .cloudOnly: parts.append(whereText ?? String(localized: "dans le cloud"))
        case .downloading: if let t = progressText { parts = [whereText ?? "", t] }
        default: parts.append(staleReason ?? state.word)
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

// MARK: - Buttons of a state

struct StateButtons: View {
    let item: ShelfItem
    var height: CGFloat = 54
    var font: CGFloat = 16
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var chain: ChainRunner
    @EnvironmentObject private var sources: SourceStore
    @EnvironmentObject private var queue: BuildQueue
    @EnvironmentObject private var shelf: Shelf

    var body: some View {
        HStack(spacing: 10) {
            if item.state == .built {
                RoundIconButton(symbol: "slider.horizontal.3", size: height, label: "Réglages de ce jeu") { shelf.sheet = item }
            }
            switch item.state {
            case .cloudOnly:
                CapsuleButton(title: "Télécharger", symbol: "icloud.and.arrow.down", height: height, font: font) {
                    if let r = item.remote { sources.download(r) }
                }
            case .downloading:
                CapsuleButton(title: "Annuler", symbol: "xmark", kind: .secondary, height: height, font: font - 1,
                              enabled: sources.downloads[item.remote?.id ?? ""]?.cancellable ?? false) {
                    if let r = item.remote { sources.cancel(r) }
                }
            case .building:
                CapsuleButton(title: "Voir le build", symbol: "list.bullet.rectangle", kind: .secondary, height: height, font: font - 1) {
                    shelf.requestedBuildTab = "builds"
                    shelf.requestedTab = "Build"
                }
            case .paused:
                CapsuleButton(title: "Reprendre", symbol: "play.fill", height: height, font: font, enabled: !chain.running && DeviceCompat.canRun) {
                    shelf.resume(item, library: library, chain: chain, queue: queue)
                }
            case .notBuilt:
                CapsuleButton(title: chain.running ? "Mettre en file" : "Build", symbol: chain.running ? "list.number" : "hammer.fill",
                              height: height, font: font, enabled: (library.keysPresent || item.kind == "NUP") && DeviceCompat.canRun) {
                    shelf.build(item, library: library, chain: chain, queue: queue)
                }
            case .built:
                CapsuleButton(title: "Jouer", symbol: "play.fill", height: height, font: font, enabled: !chain.running && DeviceCompat.canRun) {
                    shelf.play(item)
                }
            }
        }
    }
}

// MARK: - Long-press menu

struct ItemMenu: View {
    let item: ShelfItem
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var chain: ChainRunner
    @EnvironmentObject private var sources: SourceStore
    @EnvironmentObject private var queue: BuildQueue
    @EnvironmentObject private var shelf: Shelf

    var body: some View {
        let local = item.importEntry != nil || item.game != nil || item.external != nil
        let isFav = UIPrefs.isFavorite(item.favoriteKey)
        Button { shelf.toggleFavorite(item) } label: {
            Label(isFav ? "Retirer des favoris" : "Épingler aux favoris", systemImage: isFav ? "star.slash" : "star.fill")
        }
        switch item.state {
        case .built:
            Button { shelf.play(item) } label: { Label("Jouer", systemImage: "play.fill") }.disabled(chain.running)
            Button { shelf.sheet = item } label: { Label("Fiche Perf & Réglages", systemImage: "slider.horizontal.3") }
            if let tid = item.game?.id ?? item.titleId, !tid.isEmpty {
                Menu {
                    Button { GameSettingsFile.applyBuiltInPreset("standard", to: tid); shelf.notice = String(localized: "Profil Standard appliqué.") } label: { Text("Standard") }
                    Button { GameSettingsFile.applyBuiltInPreset("memory", to: tid); shelf.notice = String(localized: "Profil Mémoire appliqué.") } label: { Text("Mémoire") }
                    Button { GameSettingsFile.applyBuiltInPreset("performance_8gb", to: tid); shelf.notice = String(localized: "Profil Éco 8 Go appliqué.") } label: { Text("Éco 8 Go") }
                    if GameSettingsFile.supports40(tid) {
                        Button { GameSettingsFile.applyBuiltInPreset("quality_40", to: tid); shelf.notice = String(localized: "Profil Fluide 40 appliqué.") } label: { Text("Fluide 40") }
                    }
                    Button { GameSettingsFile.applyBuiltInPreset("coolboost", to: tid); shelf.notice = String(localized: "Profil CoolBoost appliqué.") } label: { Text("CoolBoost") }
                    Button { GameSettingsFile.applyBuiltInPreset("turbo_fps", to: tid); shelf.notice = String(localized: "Profil Turbo FPS appliqué.") } label: { Text("Turbo FPS") }
                    let customs = CustomProfilesStore.load(from: GameSettingsFile.customProfilesURL)
                    if !customs.isEmpty {
                        Divider()
                        ForEach(customs) { cp in
                            Button {
                                GameSettingsFile.applyCustomProfile(cp, to: tid)
                                shelf.notice = String(localized: "Profil « \(cp.name) » appliqué.")
                            } label: { Text(cp.name) }
                        }
                    }
                } label: {
                    Label("Profil rapide", systemImage: "speedometer")
                }
            }
            if let g = item.game { ShaderPrepMenuItem(game: g) }
            if let g = item.game, !ExportedGame.isPlayer {
                Button { shelf.exporting = g } label: { Label("Exporter en IPA…", systemImage: "square.and.arrow.up") }
            }
        case .notBuilt:
            Button { shelf.build(item, library: library, chain: chain, queue: queue) } label: {
                Label(chain.running ? "Mettre en file" : "Build", systemImage: "hammer.fill")
            }
        case .paused:
            Button { shelf.resume(item, library: library, chain: chain, queue: queue) } label: { Label("Reprendre", systemImage: "play.fill") }
            let discard = PartialBuild.offer(for: item, chain: chain)
            Button(role: .destructive) {
                PartialBuild.confirm(item, library: library, chain: chain, queue: queue) { shelf.notice = $0 }
            } label: { Label(PartialBuild.title, systemImage: "trash") }
                .disabled(discard != .offered)
        case .building:
            Button { shelf.requestedBuildTab = "builds"; shelf.requestedTab = "Build" } label: { Label("Voir le build", systemImage: "list.bullet.rectangle") }
        case .cloudOnly:
            Button { if let r = item.remote { sources.download(r) } } label: { Label("Télécharger", systemImage: "icloud.and.arrow.down") }
        case .downloading:
            Button { if let r = item.remote { sources.cancel(r) } } label: { Label("Annuler le téléchargement", systemImage: "xmark") }
        }
        if local && item.state != .building {
            if item.game != nil || item.importEntry != nil {
                Button { shelf.pickingCover = item } label: { Label("Choisir une couverture…", systemImage: "photo") }
            }
            if (item.importEntry != nil || item.external != nil) && item.kind != "NUP" {
                Button { shelf.pickingUpdate = item } label: { Label("Ajouter mise à jour ou DLC…", systemImage: "plus.square.on.square") }
                if let tid = item.game?.id ?? item.titleId, !tid.isEmpty {
                    Button { shelf.pickingDLC = item } label: { Label("Gérer les DLC…", systemImage: "puzzlepiece.extension") }
                }
            }
            if item.state == .built, item.importEntry != nil || item.external != nil {
                Button { shelf.enqueue(item, library: library, chain: chain, queue: queue) } label: { Label("Reconstruire (mettre en file)", systemImage: "arrow.clockwise") }
            } else if item.state == .notBuilt {
                Button { shelf.enqueue(item, library: library, chain: chain, queue: queue) } label: { Label("Ajouter à la file de build", systemImage: "list.number") }
            }
            if item.importEntry != nil, sources.files.contains(where: { $0.name.caseInsensitiveCompare(item.fileName ?? "") == .orderedSame }) {
                Button { shelf.removeDownload(item, library: library, sources: sources, chain: chain) } label: { Label("Retirer le téléchargement (reste dans le cloud)", systemImage: "icloud.slash") }
            }
            Button(role: .destructive) { shelf.confirmDelete = item } label: { Label("Supprimer…", systemImage: "trash") }
                .disabled(item.state == .building)
        } else if item.state == .cloudOnly {
            Button(role: .destructive) { shelf.hide(item) } label: { Label("Masquer de la bibliothèque", systemImage: "eye.slash") }
        }
    }
}

/// A cover with its state pill (top left), the cloud badge (top right) and a progress bar (bottom).
struct CoverCard: View {
    let item: ShelfItem
    var body: some View {
        ZStack {
            CoverView(name: item.name, icon: item.icon, cloud: item.state == .cloudOnly || item.state == .downloading,
                      radius: 38, initialsSize: 64)
            LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 38, style: .continuous))
                .opacity(item.state == .building || item.state == .downloading ? 1 : 0)
        }
        .overlay(alignment: .topLeading) {
            CoverPill(text: item.pill.text, tone: item.pill.tone).padding(12)
        }
        .overlay(alignment: .topTrailing) {
            if item.state == .cloudOnly || item.state == .downloading {
                Image(systemName: "icloud").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                    .frame(width: 36, height: 36).background(Circle().fill(Theme.ground.opacity(0.72))).padding(12)
            }
        }
        .overlay(alignment: .bottom) {
            if item.state == .building || item.state == .downloading {
                ProgressBar(value: item.progress).padding(.horizontal, 18).padding(.bottom, 16)
            }
        }
        .shadow(color: .black.opacity(0.35), radius: 14, y: 8)
    }
}

struct ProgressBar: View {
    let value: Double
    var height: CGFloat = 4
    var tint: Color = Theme.accent
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.10))
                Capsule().fill(tint).frame(width: max(height, g.size.width * min(1, max(0, value))))
            }
        }
        .frame(height: height)
    }
}

// MARK: - NXPocketApple Mario Cover Flow

struct CoverFlowStage: View {
    let items: [ShelfItem]
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var chain: ChainRunner
    @EnvironmentObject private var sources: SourceStore
    @EnvironmentObject private var queue: BuildQueue
    @EnvironmentObject private var shelf: Shelf
    @AppStorage("libraryFocusID") private var focusID = ""
    @State private var scrolledID: String?

    private var focused: ShelfItem? {
        items.first { $0.id == focusID } ?? items.first
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 0) {
                        ForEach(items) { item in
                            coverCell(item)
                                .frame(width: 230, height: 230)
                                .padding(.horizontal, 6)
                                .scrollTransition(axis: .horizontal) { content, phase in
                                    content
                                        .scaleEffect(phase.isIdentity ? 1.06 : 0.82)
                                        .opacity(phase.isIdentity ? 1 : 0.55)
                                        .rotation3DEffect(.degrees(phase.value * -24), axis: (0, 1, 0), perspective: 0.6)
                                }
                                .id(item.id)
                        }
                    }
                    .frame(height: 280)
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, max(0, (geometry.size.width - 242) / 2), for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollPosition(id: $scrolledID, anchor: .center)
            }
            .frame(height: 292)
            .padding(.horizontal, -Theme.inset)
            .onAppear { syncFocus() }
            .onChange(of: items.map(\.id)) { _, _ in syncFocus() }
            .onChange(of: focused?.icon) { _, _ in updateGlow() }
            .onChange(of: scrolledID) { _, id in
                if let id {
                    focusID = id
                    updateGlow()
                }
            }

            if let item = focused {
                stage(item)
            }
        }
    }

    private func syncFocus() {
        let targetID = focused?.id ?? ""
        if scrolledID != targetID {
            scrolledID = targetID
        }
        updateGlow()
    }

    private func updateGlow() {
        guard let item = focused else {
            shelf.focusedGlow = Theme.accent
            return
        }
        shelf.focusedGlow = CoverPalette.forItem(name: item.name, iconData: item.icon).glow
    }

    private func coverCell(_ item: ShelfItem) -> some View {
        let palette = CoverPalette.forItem(name: item.name, iconData: item.icon)
        let isFav = UIPrefs.isFavorite(item.favoriteKey)
        return Button {
            if item.id == focused?.id {
                shelf.sheet = item
            } else {
                withAnimation(.easeOut(duration: 0.3)) { scrolledID = item.id }
            }
        } label: {
            CoverView(
                name: item.name,
                icon: item.icon,
                cloud: item.state == .cloudOnly || item.state == .downloading,
                radius: 38,
                initialsSize: 64
            )
            .frame(width: 230, height: 230)
            .overlay(RoundedRectangle(cornerRadius: 38, style: .continuous).strokeBorder(Theme.line))
            .overlay(alignment: .topLeading) {
                if isFav {
                    Image(systemName: "star.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Theme.warn)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.black.opacity(0.68)))
                        .padding(14)
                }
            }
            .overlay(alignment: .topTrailing) {
                if item.state == .cloudOnly || item.state == .downloading {
                    Image(systemName: "icloud")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.black.opacity(0.68)))
                        .padding(14)
                }
            }
            .overlay(alignment: .bottom) {
                if item.state == .building || item.state == .downloading {
                    ProgressBar(value: item.progress, height: 5, tint: palette.bright)
                        .padding(.horizontal, 22)
                        .padding(.bottom, 16)
                }
            }
            .shadow(color: palette.glow.opacity(0.45), radius: 26, y: 18)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.name)
        .contextMenu { ItemMenu(item: item) }
    }

    private func stage(_ item: ShelfItem) -> some View {
        let palette = CoverPalette.forItem(name: item.name, iconData: item.icon)
        return VStack(spacing: 6) {
            Text(item.name)
                .font(Theme.display(30, .bold))
                .foregroundStyle(Theme.text)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.7)

            Text(stageSubtitle(item))
                .font(Theme.body(13))
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            if item.state == .downloading, let dl = item.downloadState {
                Button {
                    shelf.requestedBuildTab = "transfers"
                    shelf.requestedTab = "Build"
                } label: {
                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            Text("\(Int((dl.fraction * 100).rounded())) %")
                                .font(Theme.display(12, .bold))
                                .foregroundStyle(Theme.accent)
                            Text(DownloadMetricsFormatter.formatTransferred(done: dl.done, total: dl.total))
                                .font(Theme.body(11, .medium))
                                .foregroundStyle(Theme.text)
                            if dl.rate > 0 {
                                Text("· \(DownloadMetricsFormatter.formatSpeed(dl.rate))")
                                    .font(Theme.body(11, .medium))
                                    .foregroundStyle(Theme.muted)
                            }
                            let eta = DownloadMetricsFormatter.formatETA(dl.etaSeconds)
                            if eta != "—" {
                                Text("· \(eta)")
                                    .font(Theme.body(11, .medium))
                                    .foregroundStyle(Theme.muted)
                            }
                        }
                        .monospacedDigit()
                        ProgressBar(value: dl.fraction, height: 6, tint: palette.bright)
                            .frame(maxWidth: 260)
                    }
                    .padding(.top, 4)
                }
                .buttonStyle(.plain)
            }

            dots.padding(.vertical, 14)

            HStack(spacing: 14) {
                Button { shelf.sheet = item } label: {
                    Text("Détails")
                        .font(Theme.body(15, .semibold))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 24)
                        .frame(height: 56)
                        .background(Color.black.opacity(0.35), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14)))
                }
                .buttonStyle(.plain)

                primaryStagePill(item, palette: palette)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
        .animation(.easeInOut(duration: 0.25), value: item.id)
    }

    private func stageSubtitle(_ item: ShelfItem) -> String {
        var parts: [String] = []
        if let version = item.version, !version.isEmpty {
            parts.append(version)
        }
        if item.size > 0 {
            parts.append(byteText(item.size))
        }
        let tid = item.game?.id ?? item.titleId ?? ""
        if !tid.isEmpty, let rec = SessionTelemetryStore.load(titleID: tid, documentsDir: Engine.documents), rec.avgFps > 0 {
            parts.append(String(format: "%.0f i/s", rec.avgFps))
        }
        let playtime = tid.isEmpty ? "" : UIPrefs.formatPlaytime(UIPrefs.playtimeSeconds(for: tid))
        if !playtime.isEmpty {
            parts.append(playtime)
        }
        if item.state == .cloudOnly {
            parts.append(item.whereText ?? String(localized: "Sur la NAS"))
        } else if item.state == .notBuilt || item.state == .paused {
            parts.append(item.staleReason ?? item.state.word)
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func primaryStagePill(_ item: ShelfItem, palette: CoverPalette) -> some View {
        switch item.state {
        case .built:
            let disabled = chain.running || !DeviceCompat.canRun
            Button { shelf.play(item) } label: {
                HStack(spacing: 9) {
                    Image(systemName: "play.fill").font(.system(size: 16))
                    Text("Jouer").font(Theme.body(17, .semibold))
                }
                .foregroundStyle(palette.onAccent)
                .padding(.horizontal, 30)
                .frame(height: 56)
                .background(palette.bright, in: Capsule())
                .shadow(color: palette.glow.opacity(0.55), radius: 14, y: 8)
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .opacity(disabled ? 0.45 : 1)

        case .notBuilt:
            let enabled = (library.keysPresent || item.kind == "NUP") && DeviceCompat.canRun
            Button { shelf.build(item, library: library, chain: chain, queue: queue) } label: {
                HStack(spacing: 9) {
                    Image(systemName: chain.running ? "list.number" : "hammer.fill").font(.system(size: 15))
                    Text(chain.running ? "File" : "Build").font(Theme.body(17, .semibold))
                }
                .foregroundStyle(palette.onAccent)
                .padding(.horizontal, 28)
                .frame(height: 56)
                .background(palette.bright, in: Capsule())
                .shadow(color: palette.glow.opacity(0.55), radius: 14, y: 8)
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.45)

        case .paused:
            let disabled = chain.running || !DeviceCompat.canRun
            Button { shelf.resume(item, library: library, chain: chain, queue: queue) } label: {
                HStack(spacing: 9) {
                    Image(systemName: "play.fill").font(.system(size: 16))
                    Text("Reprendre").font(Theme.body(17, .semibold))
                }
                .foregroundStyle(Theme.onAccent)
                .padding(.horizontal, 28)
                .frame(height: 56)
                .background(Theme.warn, in: Capsule())
                .shadow(color: Theme.warn.opacity(0.45), radius: 14, y: 8)
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .opacity(disabled ? 0.45 : 1)

        case .building:
            Button {
                shelf.requestedBuildTab = "builds"
                shelf.requestedTab = "Build"
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "list.bullet.rectangle").font(.system(size: 15))
                    Text("Build \(Int(item.progress * 100)) %").font(Theme.body(16, .semibold))
                }
                .foregroundStyle(palette.onAccent)
                .padding(.horizontal, 26)
                .frame(height: 56)
                .background(palette.bright, in: Capsule())
                .shadow(color: palette.glow.opacity(0.45), radius: 14, y: 8)
            }
            .buttonStyle(.plain)

        case .cloudOnly:
            Button { if let r = item.remote { sources.download(r) } } label: {
                HStack(spacing: 9) {
                    Image(systemName: "arrow.down.circle.fill").font(.system(size: 16))
                    Text("Télécharger").font(Theme.body(16, .semibold))
                }
                .foregroundStyle(palette.onAccent)
                .padding(.horizontal, 26)
                .frame(height: 56)
                .background(palette.bright, in: Capsule())
                .shadow(color: palette.glow.opacity(0.45), radius: 14, y: 8)
            }
            .buttonStyle(.plain)

        case .downloading:
            let canCancel = sources.downloads[item.remote?.id ?? ""]?.cancellable ?? false
            Button { if let r = item.remote { sources.cancel(r) } } label: {
                HStack(spacing: 8) {
                    Image(systemName: "xmark").font(.system(size: 15, weight: .bold))
                    Text("Annuler").font(Theme.body(16, .semibold))
                }
                .foregroundStyle(Theme.error)
                .padding(.horizontal, 26)
                .frame(height: 56)
                .background(Theme.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.error.opacity(0.35)))
            }
            .buttonStyle(.plain)
            .disabled(!canCancel)
        }
    }

    private var dots: some View {
        let ids = items.map(\.id)
        let current = ids.firstIndex(of: focused?.id ?? "") ?? 0
        let first = max(0, min(current - 4, ids.count - 9))
        let window = Array(ids.indices[first..<min(ids.count, first + 9)])
        return HStack(spacing: 6) {
            ForEach(window, id: \.self) { index in
                Capsule()
                    .fill(index == current ? Theme.text : Color.white.opacity(0.3))
                    .frame(width: index == current ? 22 : 6, height: 6)
            }
        }
        .animation(.easeOut(duration: 0.25), value: current)
        .accessibilityHidden(true)
    }
}

// MARK: - 1:1 Square Grid View

struct GridView: View {
    let items: [ShelfItem]
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var chain: ChainRunner
    @EnvironmentObject private var sources: SourceStore
    @EnvironmentObject private var queue: BuildQueue
    @EnvironmentObject private var shelf: Shelf
    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 16, alignment: .top)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 20) {
            ForEach(items) { item in
                card(item)
                    .onTapGesture { shelf.sheet = item }
                    .contextMenu { ItemMenu(item: item) }
            }
        }
    }

    private func card(_ item: ShelfItem) -> some View {
        let isFav = UIPrefs.isFavorite(item.favoriteKey)
        return VStack(alignment: .leading, spacing: 8) {
            CoverView(
                name: item.name,
                icon: item.icon,
                cloud: item.state == .cloudOnly || item.state == .downloading,
                radius: 20,
                initialsSize: 44
            )
            .aspectRatio(1, contentMode: .fit)
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.line))
            .overlay(alignment: .topLeading) {
                if isFav {
                    Image(systemName: "star.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.warn)
                        .padding(5)
                        .background(Circle().fill(Color.black.opacity(0.75)))
                        .padding(8)
                }
            }
            .overlay(alignment: .topTrailing) {
                if item.state == .cloudOnly || item.state == .downloading {
                    Image(systemName: "icloud")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.black.opacity(0.72)))
                        .padding(8)
                }
            }
            .overlay(alignment: .bottom) {
                if item.state == .building || item.state == .downloading {
                    ProgressBar(value: item.progress, height: 4)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                }
            }
            .shadow(color: .black.opacity(0.4), radius: 10, y: 5)

            Text(item.name)
                .font(Theme.display(14, .bold))
                .foregroundStyle(Theme.text)
                .lineLimit(2)
                .multilineTextAlignment(.leading)

            Text(gridMeta(item))
                .font(Theme.body(11))
                .foregroundStyle(item.state == .downloading || item.state == .building ? Theme.accent : Theme.muted)
                .lineLimit(1)

            gridButtons(item)
        }
        .contentShape(Rectangle())
    }

    private func gridMeta(_ item: ShelfItem) -> String {
        if item.state == .downloading || item.state == .building {
            return item.progressText ?? item.pill.text
        }
        var parts: [String] = []
        if let v = item.version, !v.isEmpty { parts.append(v) }
        if item.size > 0 { parts.append(byteText(item.size)) }
        if parts.isEmpty { parts.append(item.pill.text) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func gridButtons(_ item: ShelfItem) -> some View {
        switch item.state {
        case .built:
            CapsuleButton(title: "Jouer", symbol: "play.fill", height: 36, font: 13, enabled: !chain.running && DeviceCompat.canRun) { shelf.play(item) }
        case .notBuilt:
            CapsuleButton(title: chain.running ? "File" : "Build", symbol: "hammer.fill", height: 36, font: 13, enabled: (library.keysPresent || item.kind == "NUP") && DeviceCompat.canRun) {
                shelf.build(item, library: library, chain: chain, queue: queue)
            }
        case .paused:
            CapsuleButton(title: "Reprendre", symbol: "play.fill", height: 36, font: 13, enabled: !chain.running && DeviceCompat.canRun) {
                shelf.resume(item, library: library, chain: chain, queue: queue)
            }
        case .building:
            CapsuleButton(title: "Voir", symbol: "list.bullet.rectangle", kind: .secondary, height: 36, font: 13) { shelf.requestedBuildTab = "builds"; shelf.requestedTab = "Build" }
        case .cloudOnly:
            CapsuleButton(title: "Télécharger", symbol: "icloud.and.arrow.down", height: 36, font: 13) { if let r = item.remote { sources.download(r) } }
        case .downloading:
            CapsuleButton(title: "Annuler", symbol: "xmark", kind: .secondary, height: 36, font: 13,
                          enabled: sources.downloads[item.remote?.id ?? ""]?.cancellable ?? false) { if let r = item.remote { sources.cancel(r) } }
        }
    }
}

import SwiftUI

/// « Frise des sauvegardes » : a game's snapshots as a vertical timeline, newest on top.  Each copy says when, why (auto, avant-import,
/// avant-restauration, manuelle), its name, its size and what it changed against the copy before it; and offers restore (the current
/// state is snapshotted first, so a restore is itself undoable), pin, rename, delete and « Comparer ».
///
/// The copies are content-addressed (`System/SaveVault.swift`): an unchanged save costs a manifest, so automatic copies before each game
/// and at the next launch are cheap; the retention (24 h whole, a day for 2 weeks, a week after) never touches a pinned or manual one.
/// Opening the timeline migrates the game's legacy full copies in the background first.
///
/// `SaveTimelineButton` is the entry point a game page shows: it carries its own sheet, so the page adds one line.
struct SaveTimelineButton: View {
    let titleID: String
    let gameName: String
    /// called when the timeline closes (the page lists the newest copies: they may have changed)
    var onClose: (() -> Void)? = nil
    @EnvironmentObject private var chain: ChainRunner
    @Environment(\.gameAccent) private var accent
    @Environment(\.gameOnAccent) private var onAccent
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            Text("Frise").font(Theme.body(15, .semibold)).lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(titleID.isEmpty ? Theme.dim : accent)
        }
        .buttonStyle(.plain)
        .disabled(titleID.isEmpty)
        .accessibilityLabel(Text("Frise des sauvegardes"))
        .accessibilityIdentifier("save-timeline-open")
        .sheet(isPresented: $open, onDismiss: { onClose?() }) {
            SaveTimelineView(titleID: titleID, gameName: gameName)
                .environmentObject(chain)
                .environment(\.gameAccent, accent)
                .environment(\.gameOnAccent, onAccent)
        }
    }
}

struct SaveTimelineView: View {
    let titleID: String
    let gameName: String

    @EnvironmentObject private var chain: ChainRunner
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gameAccent) private var accent

    @State private var snaps: [Saves.Snapshot] = []
    /// per snapshot (same order): what it changed against the one before it
    @State private var deltas: [SaveVault.Diff?] = []
    @State private var storedBytes: Int64 = 0
    @State private var loading = true
    @State private var feedback: (text: String, ok: Bool)?
    @State private var restoreCandidate: Saves.Snapshot?
    @State private var deleteCandidate: Saves.Snapshot?
    @State private var renaming: Saves.Snapshot?
    @State private var renameText = ""
    @State private var comparing = false
    @State private var picked: [String] = []
    @State private var comparison: Comparison?
    @State private var comparingLive = false
    /// save profiles (SaveProfilesLogic): pinned snapshots named by the profile; the live save is the active one's
    @State private var profiles: [SaveProfilesLogic.Profile] = []
    @State private var activeProfile: String?
    @State private var naming = false
    @State private var profileName = ""
    @State private var switchCandidate: SaveProfilesLogic.Profile?
    @State private var blankConfirm = false

    struct Comparison: Identifiable {
        let id = UUID()
        let from: String
        let to: String
        let diff: SaveVault.Diff
    }

    var body: some View {
        NavigationStack {
            timelineProfileAlerts(for: timelineSaveAlerts(for:
                ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    summary
                    profilesCard
                    if chain.running {
                        Label("Un build est en cours : la restauration attendra qu'il soit fini.", systemImage: "hourglass")
                            .font(Theme.body(13)).foregroundStyle(Theme.warn)
                    }
                    if let feedback {
                        Label(feedback.text, systemImage: feedback.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(Theme.body(13)).foregroundStyle(feedback.ok ? Theme.ok : Theme.error)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("save-timeline-feedback")
                    }
                    if comparing {
                        Text(picked.isEmpty ? String(localized: "Touche deux copies à comparer.") : String(localized: "Encore une copie à choisir."))
                            .font(Theme.body(13, .semibold)).foregroundStyle(accent)
                    }
                    timelineContent
                }
                .padding(Theme.inset)
            }
            .scrollIndicators(.hidden)
            .background(Theme.sheet.ignoresSafeArea())
            .navigationTitle("Frise des sauvegardes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fermer") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(comparing ? "Terminer" : "Comparer") {
                        comparing.toggle()
                        picked = []
                    }
                    .disabled(snaps.count < 2 && !comparing)
                    .accessibilityIdentifier("save-timeline-compare")
                }
            }
                ))
            .sheet(item: $comparison) { c in
                SaveDiffSheet(from: c.from, to: c.to, diff: c.diff)
            }
        }
        .preferredColorScheme(.dark)
        .task { await load() }
    }

    /// The timeline's loading / empty / list branches, split out of `body` so the compiler
    /// checks the `VStack` result builder and the `ForEach` as their own expression.
    @MainActor
    @ViewBuilder
    private var timelineContent: some View {
        if loading {
            HStack(spacing: 10) {
                ProgressView()
                Text("Préparation de la frise…").font(Theme.body(14)).foregroundStyle(Theme.muted)
            }
        } else if snaps.isEmpty {
            Text("Aucune copie pour l'instant. Une copie se fait toute seule avant chaque partie, et au lancement suivant si la sauvegarde a changé.")
                .font(Theme.body(13)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(spacing: 0) {
                ForEach(Array(snaps.enumerated()), id: \.element.id) { i, s in
                    row(s, delta: i < deltas.count ? deltas[i] : nil, first: i == 0, last: i == snaps.count - 1, oldest: i == snaps.count - 1)
                }
            }
            .accessibilityIdentifier("save-timeline-list")
        }
    }

    /// The first three alerts (restore / delete / save-as-profile), split out of `body` so the
    /// compiler checks the generic `alert(presenting:)` calls as their own expression.
    @MainActor
    private func timelineSaveAlerts(for view: some View) -> some View {
        view
            .alert("Restaurer cette copie ?", isPresented: Binding(get: { restoreCandidate != nil }, set: { if !$0 { restoreCandidate = nil } }),
                   presenting: restoreCandidate) { snap in
                Button("Restaurer") { restore(snap) }
                Button("Annuler", role: .cancel) {}
            } message: { snap in
                Text("La copie du \(Saves.humanStampPrecise.string(from: snap.date)) remplacera la sauvegarde actuelle. L'état actuel est d'abord conservé (« avant-restauration ») : la restauration peut elle-même être annulée.")
            }
            .alert("Supprimer cette copie ?", isPresented: Binding(get: { deleteCandidate != nil }, set: { if !$0 { deleteCandidate = nil } }),
                   presenting: deleteCandidate) { snap in
                Button("Supprimer", role: .destructive) { delete(snap) }
                Button("Annuler", role: .cancel) {}
            } message: { snap in
                Text("La copie du \(Saves.humanStampPrecise.string(from: snap.date)) sera supprimée. Les contenus qu'elle partage avec d'autres copies restent. Cela ne peut pas être annulé.")
            }
            .alert(activeProfile == nil ? "Enregistrer comme profil" : "Nouveau profil", isPresented: $naming) {
                TextField("Nom du profil", text: $profileName)
                Button("Enregistrer") { saveNewProfile() }
                Button("Annuler", role: .cancel) {}
            } message: {
                Text("La sauvegarde actuelle devient ce profil. Elle n'est pas modifiée.")
            }
    }

    /// The last three alerts (switch profile / start blank / rename), split out of `body` for
    /// the same reason.  Applied after `timelineSaveAlerts`, so the alert order is unchanged.
    @MainActor
    private func timelineProfileAlerts(for view: some View) -> some View {
        view
            .alert("Charger ce profil ?", isPresented: Binding(get: { switchCandidate != nil }, set: { if !$0 { switchCandidate = nil } }),
                   presenting: switchCandidate) { p in
                Button("Charger") { switchTo(p) }
                Button("Annuler", role: .cancel) {}
            } message: { p in
                if let activeProfile {
                    Text("La sauvegarde actuelle est d'abord enregistrée dans « \(activeProfile) », puis « \(p.name) » la remplace.")
                } else {
                    Text("« \(p.name) » remplace la sauvegarde actuelle, qui est d'abord conservée dans la frise (« avant-restauration »).")
                }
            }
            .alert("Repartir d'une sauvegarde vide ?", isPresented: $blankConfirm) {
                Button("Vider la sauvegarde", role: .destructive) { startBlank() }
                Button("Annuler", role: .cancel) {}
            } message: {
                if let activeProfile {
                    Text("La sauvegarde actuelle est d'abord enregistrée dans « \(activeProfile) ». Le jeu repart ensuite de zéro.")
                } else {
                    Text("La sauvegarde actuelle est d'abord conservée dans la frise. Le jeu repart ensuite de zéro.")
                }
            }
            .alert("Renommer la copie", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { snap in
                TextField("Nom", text: $renameText)
                Button("Renommer") { rename(snap) }
                Button("Annuler", role: .cancel) {}
            } message: { _ in
                Text("Un nom court pour la retrouver dans la frise (vide : aucun nom).")
            }
    }

    // MARK: Parts

    private var summary: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: gameName).font(Theme.display(20, .bold)).foregroundStyle(Theme.text).lineLimit(2)
            Text(verbatim: summaryLine).font(Theme.body(13)).foregroundStyle(Theme.muted)
            Text("Une copie inchangée ne coûte presque rien : les fichiers identiques ne sont gardés qu'une fois. Tout est gardé sur 24 h, puis une copie par jour pendant 2 semaines, puis une par semaine ; les copies manuelles et épinglées restent.")
                .font(Theme.body(12)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                CapsuleButton(title: "Faire une copie", symbol: "plus.circle", kind: .secondary, height: 36, font: 13, expand: false) { takeManual() }
                    .accessibilityIdentifier("save-timeline-snapshot")
                Spacer(minLength: 0)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.surface)
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.line)))
    }

    private var profilesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Profils").font(Theme.display(16, .semibold)).foregroundStyle(Theme.text)
                Spacer(minLength: 8)
                if let activeProfile {
                    Label(activeProfile, systemImage: "person.crop.circle.fill").font(Theme.body(12, .semibold)).foregroundStyle(accent).lineLimit(1)
                }
            }
            Text("Plusieurs parties pour un même jeu : chaque profil garde sa sauvegarde. Changer de profil enregistre d'abord la partie en cours.")
                .font(Theme.body(12)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            ForEach(profiles) { p in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: p.name).font(Theme.body(14, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                        Text(Saves.humanStampPrecise.string(from: p.date)).font(Theme.body(11)).foregroundStyle(Theme.muted)
                    }
                    Spacer(minLength: 8)
                    if p.name == activeProfile {
                        Text("En cours").font(Theme.body(12, .semibold)).foregroundStyle(accent)
                    } else {
                        Button("Charger") { switchCandidate = p }
                            .font(Theme.body(13, .semibold)).disabled(chain.running)
                            .accessibilityIdentifier("save-profile-load")
                    }
                }
            }
            HStack(spacing: 10) {
                CapsuleButton(title: activeProfile == nil ? "Enregistrer comme profil" : "Nouveau profil", symbol: "person.crop.circle.badge.plus",
                              kind: .secondary, height: 34, font: 13, expand: false) { profileName = ""; naming = true }
                    .accessibilityIdentifier("save-profile-new")
                if let activeProfile {
                    CapsuleButton(title: "Enregistrer", symbol: "square.and.arrow.down", kind: .secondary, height: 34, font: 13, expand: false) {
                        let r = Saves.saveProfile(titleID: titleID, name: activeProfile)
                        feedback = (r.message, r.ok)
                        reload()
                    }
                    .accessibilityIdentifier("save-profile-save")
                }
                Spacer(minLength: 0)
            }
            Button("Repartir d'une sauvegarde vide…") { blankConfirm = true }
                .font(Theme.body(12, .semibold)).foregroundStyle(Theme.muted).disabled(chain.running)
                .accessibilityIdentifier("save-profile-blank")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.surface)
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.line)))
    }

    private func saveNewProfile() {
        guard SaveProfilesLogic.canCreate(profileName, among: profiles) else {
            feedback = (SaveProfilesLogic.clean(profileName) == nil
                        ? String(localized: "Donne un nom au profil.")
                        : String(localized: "Un profil porte déjà ce nom."), false)
            return
        }
        let r = Saves.saveProfile(titleID: titleID, name: profileName)
        feedback = (r.message, r.ok)
        reload()
    }

    private func switchTo(_ p: SaveProfilesLogic.Profile) {
        guard !chain.running else {
            feedback = (String(localized: "Un build est en cours : la sauvegarde ne peut pas être remplacée maintenant."), false)
            return
        }
        let r = Saves.switchProfile(titleID: titleID, to: p.name)
        feedback = (r.message, r.ok)
        reload()
    }

    private func startBlank() {
        guard !chain.running else {
            feedback = (String(localized: "Un build est en cours : la sauvegarde ne peut pas être remplacée maintenant."), false)
            return
        }
        let r = Saves.startBlankProfile(titleID: titleID)
        feedback = (r.message, r.ok)
        reload()
    }

    private var summaryLine: String {
        let n = snaps.count
        let copies = n == 1 ? String(localized: "1 copie") : String(localized: "\(n) copies")
        let logical = snaps.reduce(Int64(0)) { $0 + $1.bytes }
        guard storedBytes > 0 else { return copies }
        return String(localized: "\(copies) · \(Self.size(storedBytes)) sur l'\(DeviceCompat.deviceWord) (\(Self.size(logical)) sans partage)")
    }

    private func row(_ s: Saves.Snapshot, delta: SaveVault.Diff?, first: Bool, last: Bool, oldest: Bool) -> some View {
        let selected = picked.contains(s.id)
        let tint = originTint(s.origin)
        return HStack(alignment: .top, spacing: 12) {
            // the rail: a line through every copy, a dot per copy (a pin when pinned)
            VStack(spacing: 0) {
                Rectangle().fill(first ? Color.clear : Theme.edge).frame(width: 2, height: 16)
                ZStack {
                    Circle().fill(s.pinned ? accent : tint).frame(width: 14, height: 14)
                    if s.pinned { Image(systemName: "pin.fill").font(.system(size: 7, weight: .bold)).foregroundStyle(Theme.onAccent) }
                }
                Rectangle().fill(last ? Color.clear : Theme.edge).frame(width: 2).frame(maxHeight: .infinity)
            }
            .frame(width: 16)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: Self.relative.localizedString(for: s.date, relativeTo: Date()))
                        .font(Theme.body(15, .semibold)).foregroundStyle(Theme.text)
                    if s.pinned {
                        Image(systemName: "pin.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(accent)
                            .accessibilityLabel(Text("épinglée"))
                    }
                    Spacer(minLength: 6)
                    StatusPill(text: s.origin.label, tint: tint)
                }
                HStack(alignment: .top, spacing: 10) {
                    if let thumb = Self.loadThumbnail(for: s) {
                        Image(uiImage: thumb)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 76, height: 43)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.line))
                            .accessibilityLabel(Text("Miniature du point de sauvegarde"))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: Saves.humanStampPrecise.string(from: s.date)).font(Theme.body(12)).foregroundStyle(Theme.muted)
                        if let label = s.label, !label.isEmpty, label != s.origin.rawValue {
                            Text(verbatim: "« \(label) »").font(Theme.body(13, .medium)).foregroundStyle(Theme.text)
                        }
                        Text(verbatim: meta(s, delta: delta, oldest: oldest)).font(Theme.body(12)).foregroundStyle(Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !comparing {
                    HStack(spacing: 14) {
                        Button("Restaurer") { restoreCandidate = s }
                            .font(Theme.body(13, .semibold)).foregroundStyle(chain.running ? Theme.dim : accent)
                            .disabled(chain.running)
                            .accessibilityIdentifier("save-timeline-restore")
                        Spacer(minLength: 0)
                        Menu {
                            Button { pin(s, !s.pinned) } label: {
                                Label(s.pinned ? "Désépingler" : "Épingler", systemImage: s.pinned ? "pin.slash" : "pin")
                            }
                            Button {
                                renameText = s.label ?? ""
                                renaming = s
                            } label: { Label("Renommer…", systemImage: "pencil") }
                            if !oldest {
                                Button { compareWithPrevious(s) } label: { Label("Comparer avec la précédente", systemImage: "arrow.left.arrow.right") }
                            }
                            Button { compareWithLive(s) } label: { Label("Comparer avec la sauvegarde actuelle", systemImage: "doc.on.doc") }
                            Divider()
                            Button(role: .destructive) { deleteCandidate = s } label: { Label("Supprimer…", systemImage: "trash") }
                        } label: {
                            Image(systemName: "ellipsis.circle").font(.system(size: 18, weight: .medium)).foregroundStyle(Theme.muted)
                                .frame(width: 32, height: 28)
                        }
                        .accessibilityLabel(Text("Actions"))
                        .accessibilityIdentifier("save-timeline-actions")
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(selected ? accent.opacity(0.14) : Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(selected ? accent : Theme.line, lineWidth: selected ? 1.5 : 1))
            .padding(.bottom, last ? 0 : 10)
        }
        .contentShape(Rectangle())
        .onTapGesture { if comparing { pick(s) } }
        .accessibilityIdentifier("save-timeline-row")
    }

    /// « 4,2 Mo · 12 fichiers · +1,2 Ko · 3 fichiers changés »
    private func meta(_ s: Saves.Snapshot, delta: SaveVault.Diff?, oldest: Bool) -> String {
        var parts = [Self.size(s.bytes), s.fileCount == 1 ? String(localized: "1 fichier") : String(localized: "\(s.fileCount) fichiers")]
        if !s.isDeduplicated {
            parts.append(String(localized: "copie complète (migration en attente)"))
        } else if let d = delta {
            if d.byteDelta != 0 { parts.append((d.byteDelta > 0 ? "+" : "−") + Self.size(abs(d.byteDelta))) }
            switch d.count {
            case 0: parts.append(String(localized: "aucun changement"))
            case 1: parts.append(String(localized: "1 fichier changé"))
            default: parts.append(String(localized: "\(d.count) fichiers changés"))
            }
        } else if oldest {
            parts.append(String(localized: "première copie"))
        }
        return parts.joined(separator: " · ")
    }

    private func originTint(_ origin: Saves.Origin) -> Color {
        switch origin {
        case .manuelle: Theme.ok
        case .auto: Theme.muted
        case .avantRestauration, .avantImport: Theme.warn
        case .profil: Theme.tint
        }
    }

    // MARK: Actions

    private func load() async {
        loading = true
        _ = await Saves.migrate(titleID: titleID)
        reload()
        loading = false
    }

    private func reload() {
        snaps = Saves.snapshots(for: titleID)
        profiles = Saves.profiles(for: titleID)
        activeProfile = Saves.activeProfile(for: titleID)
        deltas = SaveVault.deltas(newestFirst: snaps.map(\.entries))
        picked = picked.filter { id in snaps.contains { $0.id == id } }
        let folder = Saves.snapshotsDir(for: titleID)
        Task.detached(priority: .utility) {
            let bytes = Saves.storedBytes(folder)
            await MainActor.run { storedBytes = bytes }
        }
    }

    private func takeManual() {
        if Saves.snapshot(titleID: titleID, origin: .manuelle) != nil {
            feedback = (String(localized: "Copie de la sauvegarde faite."), true)
        } else {
            feedback = (String(localized: "Pas de copie : ce jeu n'a pas encore de sauvegarde."), false)
        }
        reload()
    }

    private func restore(_ snap: Saves.Snapshot) {
        // said, not swallowed: a build may have started after the alert was opened, and it reads that save folder
        guard !chain.running else {
            feedback = (String(localized: "Un build est en cours : la sauvegarde ne peut pas être remplacée maintenant."), false)
            return
        }
        let r = Saves.restore(snap)
        feedback = (r.message, r.ok)
        reload()
    }

    private func delete(_ snap: Saves.Snapshot) {
        feedback = Saves.delete(snap)
            ? (String(localized: "Copie supprimée."), true)
            : (String(localized: "Suppression impossible : \(snap.folder)"), false)
        reload()
    }

    private func pin(_ snap: Saves.Snapshot, _ on: Bool) {
        if !Saves.setPinned(snap, on) {
            feedback = (String(localized: "Impossible de modifier cette copie."), false)
        }
        reload()
    }

    private func rename(_ snap: Saves.Snapshot) {
        if !Saves.rename(snap, label: renameText) {
            feedback = (String(localized: "Impossible de modifier cette copie."), false)
        }
        renaming = nil
        reload()
    }

    private func pick(_ s: Saves.Snapshot) {
        if let i = picked.firstIndex(of: s.id) { picked.remove(at: i); return }
        picked.append(s.id)
        guard picked.count == 2 else { return }
        let chosen = snaps.filter { picked.contains($0.id) }.sorted { $0.date == $1.date ? $0.folder < $1.folder : $0.date < $1.date }
        picked = []
        comparing = false
        guard chosen.count == 2 else { return }
        present(from: chosen[0], to: chosen[1])
    }

    private func compareWithPrevious(_ s: Saves.Snapshot) {
        guard let i = snaps.firstIndex(where: { $0.id == s.id }), i + 1 < snaps.count else { return }
        present(from: snaps[i + 1], to: s)
    }

    private func present(from older: Saves.Snapshot, to newer: Saves.Snapshot) {
        guard let d = Saves.diff(from: older, to: newer) else {
            feedback = (String(localized: "Comparaison impossible : une des copies n'est pas encore migrée."), false)
            return
        }
        comparison = Comparison(from: Saves.humanStampPrecise.string(from: older.date), to: Saves.humanStampPrecise.string(from: newer.date), diff: d)
    }

    private func compareWithLive(_ s: Saves.Snapshot) {
        guard !comparingLive else { return }
        comparingLive = true
        let live = Saves.liveSave(titleID)
        let from = Saves.humanStampPrecise.string(from: s.date)
        Task {
            let d = await Task.detached(priority: .userInitiated) { Saves.diffWithLive(s, live: live) }.value
            comparingLive = false
            if let d {
                comparison = Comparison(from: from, to: String(localized: "sauvegarde actuelle"), diff: d)
            } else {
                feedback = (String(localized: "Comparaison impossible : la sauvegarde actuelle est illisible ou la copie n'est pas encore migrée."), false)
            }
        }
    }

    // MARK: Formatting

    private static func loadThumbnail(for snap: Saves.Snapshot) -> UIImage? {
        let url = snap.url.appendingPathComponent(LiveSaveCopy.thumbnailFileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    static func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()
}

/// « Comparer » : the files added, removed and changed from one copy to another.
struct SaveDiffSheet: View {
    let from: String
    let to: String
    let diff: SaveVault.Diff
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Du \(from)").font(Theme.body(13)).foregroundStyle(Theme.muted)
                        Text("au \(to)").font(Theme.body(13)).foregroundStyle(Theme.muted)
                        Text(verbatim: headline).font(Theme.body(14, .semibold)).foregroundStyle(Theme.text)
                    }
                }
                if diff.isEmpty {
                    Text("Aucune différence : les deux contiennent exactement les mêmes fichiers.")
                        .font(Theme.body(14)).foregroundStyle(Theme.muted)
                }
                if !diff.added.isEmpty {
                    Section {
                        ForEach(diff.added, id: \.path) { e in line(e.path, SaveTimelineView.size(e.size), tint: Theme.ok, symbol: "plus.circle.fill") }
                    } header: { Text("Ajoutés (\(diff.added.count))") }
                }
                if !diff.removed.isEmpty {
                    Section {
                        ForEach(diff.removed, id: \.path) { e in line(e.path, SaveTimelineView.size(e.size), tint: Theme.error, symbol: "minus.circle.fill") }
                    } header: { Text("Supprimés (\(diff.removed.count))") }
                }
                if !diff.changed.isEmpty {
                    Section {
                        ForEach(diff.changed, id: \.new.path) { c in
                            line(c.new.path, changeText(c), tint: Theme.warn, symbol: "pencil.circle.fill")
                        }
                    } header: { Text("Modifiés (\(diff.changed.count))") }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.sheet.ignoresSafeArea())
            .navigationTitle("Comparer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Fermer") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var headline: String {
        guard !diff.isEmpty else { return String(localized: "Identiques") }
        let files = diff.count == 1 ? String(localized: "1 fichier changé") : String(localized: "\(diff.count) fichiers changés")
        guard diff.byteDelta != 0 else { return files }
        return files + " · " + (diff.byteDelta > 0 ? "+" : "−") + SaveTimelineView.size(abs(diff.byteDelta))
    }

    private func changeText(_ c: SaveVault.ChangedFile) -> String {
        if c.old.hash == c.new.hash && c.old.size == c.new.size { return String(localized: "droits modifiés") }
        return "\(SaveTimelineView.size(c.old.size)) → \(SaveTimelineView.size(c.new.size))"
    }

    private func line(_ path: String, _ detail: String, tint: Color, symbol: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(verbatim: path).font(Theme.body(13)).foregroundStyle(Theme.text).lineLimit(2).truncationMode(.middle)
            Spacer(minLength: 6)
            Text(verbatim: detail).font(Theme.body(12)).foregroundStyle(Theme.muted).monospacedDigit()
        }
        .listRowBackground(Theme.surface)
    }
}

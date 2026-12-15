import SwiftUI
import UniformTypeIdentifiers

/// « Mods et cheats » of one game (the reference app's `GameAppModsViewController`): a switch per mod, per `.pchtxt`
/// patch block and per cheat; « Ajouter… » reads a `.zip` or a folder (Atmosphere, Ryujinx / yuzu or loose layouts) and
/// keeps only what belongs to this game; delete.  It changes files only: the build chain applies them, and the sheet says
/// which kind needs a rebuild (code patches) and which does not (RomFS files and cheats, read at each start).
struct ModsSheet: View {
    let name: String
    let titleId: String
    /// the game has a build on this iPhone: a change of its code patches then needs a rebuild
    let built: Bool
    let onRebuild: () -> Void

    private static var hookDone = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.gameAccent) private var gameAccent
    @State private var mods: [Mods.Mod] = []
    @State private var changed = false
    @State private var picking = false
    @State private var importing = false
    @State private var report: (title: String, text: String)?
    @State private var deleting: Mods.Mod?
    @State private var buildIDs: [String] = []
    @State private var cheatNotes: [String: ModsReportLogic.Cheats] = [:]
    @State private var conflictNotes: [String: [ModsReportLogic.Conflict]] = [:]
    /// A picked zip that held no mod: kept (a temp copy) so the alert can offer importing it as a save instead (0.3.42).
    @State private var pendingSave: URL?

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.sheet.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    summaryCard
                    if mods.isEmpty {
                        Text("Aucun mod installé pour \(name).")
                            .font(Theme.body(13))
                            .foregroundStyle(Theme.muted)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.surface))
                    } else {
                        ForEach(Array(mods.enumerated()), id: \.element.id) { index, mod in
                            card(mod, index: index)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 92)
            }
            .scrollIndicators(.hidden)

            bottomAddBar
        }
        .preferredColorScheme(.dark)
        .onAppear {
            buildIDs = Mods.buildIDs(titleId: titleId)
            reload()
            // `-modsImport <path under Documents>` (a launch argument, so only a developer can pass it): the same import as the
            // picker's, for the simulator, whose Files picker shows only the provider's root.
            let args = ProcessInfo.processInfo.arguments
            if !Self.hookDone, let i = args.firstIndex(of: "-modsImport"), i + 1 < args.count {
                Self.hookDone = true
                run(URL(fileURLWithPath: args[i + 1], relativeTo: Engine.documents).standardizedFileURL)
            }
        }
        .safeFileImporter(isPresented: $picking, allowedContentTypes: [.zip, .folder]) { result in
            if case .success(let url) = result { run(url) }
        }
        .alert(report?.title ?? "", isPresented: Binding(get: { report != nil }, set: { if !$0 { report = nil } })) {
            if let pendingSave {
                Button("作为存档导入") {
                    let r = JKSV.importBackup(from: pendingSave, titleID: titleId, gameName: name)
                    try? FileManager.default.removeItem(at: pendingSave.deletingLastPathComponent())
                    self.pendingSave = nil
                    report = (r.ok ? "存档已导入" : "存档导入失败", r.message)
                    reload()
                }
            }
            Button("好") {
                if let pendingSave { try? FileManager.default.removeItem(at: pendingSave.deletingLastPathComponent()) }
                pendingSave = nil
                report = nil
            }
        } message: { Text(report?.text ?? "") }
        .alert("Supprimer \(deleting?.name ?? "") ?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Supprimer", role: .destructive) {
                if let m = deleting {
                    if let why = Mods.delete(titleId: titleId, mod: m.name) { report = (String(localized: "Non supprimé"), why) }
                    else { RunJournal.app("mods : \(m.name) supprimé") }
                    reload()
                }
                deleting = nil
            }
            Button("Annuler", role: .cancel) { deleting = nil }
        } message: { Text("Ses fichiers sont retirés de cet \(DeviceCompat.deviceWord). L'archive ou le dossier d'où il vient n'est pas touché.") }
    }

    // MARK: Parts

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Mods et cheats").font(Theme.display(22, .bold)).foregroundStyle(Theme.text)
                    InfoHintButton(
                        title: "Formats & application des mods",
                        message: "Prend en charge les dossiers Atmosphere (atmosphere/contents/<ID>/romfs, exefs, cheats), Ryujinx, yuzu, ainsi que les patchs .pchtxt / .ips en .zip ou dossier.\n\nLes patchs de code nécessitent une reconstruction ; les fichiers RomFS et cheats s'appliquent dès le prochain lancement."
                    )
                }
                Text(name).font(Theme.body(13)).foregroundStyle(Theme.muted).lineLimit(2)
                if !buildIDs.isEmpty {
                    Text("Build ID : \(buildIDs.joined(separator: ", "))")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.dim)
                        .lineLimit(2).textSelection(.enabled)
                }
            }
            Spacer()
            RoundIconButton(symbol: "xmark", size: 36, label: "Fermer") { dismiss() }
        }
    }

    private var summaryCard: some View {
        let activeCount = mods.filter(\.enabled).count
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(activeCount == 1 ? String(localized: "1 mod actif") : String(localized: "\(activeCount) mods actifs"))
                    .font(Theme.body(14, .semibold))
                    .foregroundStyle(Theme.text)
                Spacer()
                Text(mods.count == 1 ? String(localized: "1 installé") : String(localized: "\(mods.count) installés"))
                    .font(Theme.body(12, .medium))
                    .foregroundStyle(Theme.muted)
            }
            if changed {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Theme.warn)
                    Text(built ? "Patchs de code modifiés : reconstruction requise" : "Appliqués au prochain build")
                        .font(Theme.body(12, .medium))
                        .foregroundStyle(Theme.warn)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if built {
                        Button("Reconstruire") { dismiss(); onRebuild() }
                            .font(Theme.display(12, .bold))
                            .foregroundStyle(Theme.onAccent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(Theme.warn))
                            .buttonStyle(.plain)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.warn.opacity(0.12)))
                .accessibilityIdentifier("mods-note")
            } else {
                Text("Rien à reconstruire : les patchs actifs sont à jour.")
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.dim)
                    .accessibilityIdentifier("mods-note")
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .fill(Theme.surface)
                .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.line))
        )
    }

    private var bottomAddBar: some View {
        CapsuleButton(title: importing ? "Lecture en cours…" : "Ajouter un mod…", symbol: "plus.square.on.square", height: 50,
                      enabled: !importing) { picking = true }
            .accessibilityIdentifier("mods-add")
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
    }

    private func card(_ mod: Mods.Mod, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Toggle(isOn: Binding(get: { mod.enabled }, set: { on in
                    apply("mod", mod, nil, on, label: "\(mod.name) \(on ? "activé" : "désactivé")")
                })) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(mod.name).font(Theme.body(15, .semibold)).foregroundStyle(Theme.text)
                            if !mod.patches.isEmpty { typePill("Code", tint: gameAccent) }
                            if !mod.cheats.isEmpty { typePill("Cheat", tint: Theme.warn) }
                            if mod.patches.isEmpty && mod.cheats.isEmpty { typePill("RomFS", tint: Theme.ok) }
                        }
                        if !mod.summary.isEmpty {
                            Text(mod.summary).font(Theme.body(12)).foregroundStyle(Theme.muted)
                        }
                        if mod.enabled { reportNotes(mod) }
                    }
                }
                .toggleStyle(SwitchToggleStyle(tint: gameAccent))
                .accessibilityIdentifier("mod-switch-\(index)")
            }
            ForEach(Array(mod.patches.enumerated()), id: \.element.id) { j, p in
                switchRow(String(localized: "Patch : \(p.name)"), subtitle: nil, on: p.on, id: "patch-switch-\(index)-\(j)") { on in
                    apply("patch", mod, p.name, on, label: "\(mod.name), patch « \(p.name) » \(on ? "activé" : "désactivé")")
                }.padding(.leading, 12)
            }
            ForEach(Array(mod.cheats.enumerated()), id: \.element.id) { j, c in
                switchRow(String(localized: "Cheat : \(c.name)"), subtitle: nil, on: c.on, id: "cheat-switch-\(index)-\(j)") { on in
                    apply("cheat", mod, c.name, on, label: "\(mod.name), cheat « \(c.name) » \(on ? "activé" : "désactivé")")
                }.padding(.leading, 12)
            }
            Divider().overlay(Theme.line)
            HStack {
                Spacer()
                Button { deleting = mod } label: {
                    Label("Supprimer", systemImage: "trash").font(Theme.body(12, .semibold)).foregroundStyle(Theme.error)
                }
                .buttonStyle(.plain).accessibilityIdentifier("mod-delete-\(index)")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .fill(Theme.surface)
                .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.line))
        )
    }

    /// What the last build (patch conflicts) and the last start (cheats moved onto this build) said about this mod.
    @ViewBuilder private func reportNotes(_ mod: Mods.Mod) -> some View {
        if let c = cheatNotes[mod.name] {
            if c.relocatedFiles > 0 {
                note("arrow.triangle.2.circlepath", tint: Theme.ok,
                     String(localized: "Cheats adaptés à ta version du jeu (\(c.relocatedFiles) fichier(s))"))
            }
            if c.setAside > 0 {
                note("exclamationmark.triangle", tint: Theme.warn,
                     String(localized: "\(c.setAside) cheat(s) mis de côté : leur code n'a pas été retrouvé dans ta version"))
            }
            if c.otherBuild > 0 {
                note("info.circle", tint: Theme.muted,
                     String(localized: "\(c.otherBuild) fichier(s) pour une autre version ignoré(s) : celui de ta version est utilisé"))
            }
            if c.noReference > 0 {
                note("exclamationmark.triangle", tint: Theme.warn,
                     String(localized: "\(c.noReference) fichier(s) de cheats pour une autre version, inutilisable(s) ici"))
            }
        }
        // the report is from the last build: a mod disabled or deleted since then collides with nothing
        let live = Set(mods.filter(\.enabled).map(\.name))
        ForEach((conflictNotes[mod.name] ?? []).filter { live.contains($0.other) }, id: \.other) { c in
            if c.wins {
                note("arrow.left.arrow.right", tint: Theme.warn,
                     String(localized: "Conflit avec « \(c.other) » : ce mod l'emporte sur les mêmes octets"))
            } else {
                note("arrow.left.arrow.right", tint: Theme.error,
                     String(localized: "Conflit avec « \(c.other) » : ses patchs écrasent une partie de ce mod"))
            }
        }
    }

    private func note(_ symbol: String, tint: Color, _ text: String) -> some View {
        Label {
            Text(text).font(Theme.body(11, .medium)).foregroundStyle(tint)
        } icon: {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(tint)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func typePill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(Theme.display(10, .bold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.15)))
    }

    private func switchRow(_ title: String, subtitle: String?, on: Bool, id: String, headline: Bool = false,
                           set: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { on }, set: set)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.body(headline ? 16 : 14, headline ? .semibold : .medium)).foregroundStyle(Theme.text)
                if let subtitle { Text(subtitle).font(Theme.body(12)).foregroundStyle(Theme.muted) }
            }
        }
        .toggleStyle(SwitchToggleStyle(tint: gameAccent))
        .accessibilityIdentifier(id)
    }

    // MARK: Actions

    private func reload() {
        mods = Mods.list(titleId: titleId)
        changed = Mods.rebuildNeeded(titleId: titleId)
        let dir = Engine.gameDir(titleId)
        let read = { (name: String) in (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? "" }
        cheatNotes = ModsReportLogic.cheats(tsv: read("cheats-report.tsv"))
        conflictNotes = ModsReportLogic.conflicts(tsv: read("mods-conflicts.tsv"))
    }

    private func apply(_ kind: String, _ mod: Mods.Mod, _ name: String?, _ on: Bool, label: String) {
        if let why = Mods.set(titleId: titleId, kind: kind, mod: mod.name, name: name, on: on) {
            report = (String(localized: "Réglage non enregistré"), why)
        } else {
            RunJournal.app("mods : \(label)")
        }
        reload()
    }

    /// The picked .zip is copied once (a coordinated read, which also brings an iCloud file down) and read from the copy;
    /// a folder is read where it is, under its security scope.
    private func run(_ url: URL) {
        importing = true
        let tid = titleId
        Task.detached {
            let fm = FileManager.default
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            var path = url.path
            var scratch: URL?
            var failure: String?
            if !isDir {
                let dir = fm.temporaryDirectory.appendingPathComponent("mod-import-\(UUID().uuidString)", isDirectory: true)
                let dest = dir.appendingPathComponent(url.lastPathComponent)
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                var err: NSError?
                NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &err) { readable in
                    do { try fm.copyItem(at: readable, to: dest) } catch { failure = error.localizedDescription }
                }
                if let err { failure = err.localizedDescription }
                scratch = dir
                path = dest.path
            }
            let outcome: Result<Mods.Report, Mods.ImportError> =
                failure.map { .failure(Mods.ImportError(message: "\(url.lastPathComponent) : \($0)")) } ?? Mods.importFrom(path: path, titleId: tid)
            // A zip with no mod in it is very often a save zip picked in the wrong
            // place: keep the copy so the alert can import it as a save (0.3.42).
            var saveCandidate: URL?
            if case .failure(let e) = outcome, !isDir, scratch != nil,
               e.message.contains("n'est un mod") {
                saveCandidate = URL(fileURLWithPath: path)
            } else if let scratch {
                try? fm.removeItem(at: scratch)
            }
            await MainActor.run {
                importing = false
                switch outcome {
                case .success(let r):
                    RunJournal.app("mods : \(url.lastPathComponent) : \(r.kept) fichier(s) gardé(s) dans \(r.mods.joined(separator: ", "))"
                                   + (r.notes.isEmpty ? "" : " (\(r.notes.joined(separator: " ; ")))"))
                    let mods = r.mods.joined(separator: ", ")
                    let kept = r.kept == 1 ? String(localized: "\(mods) : 1 fichier gardé.") : String(localized: "\(mods) : \(r.kept) fichiers gardés.")
                    report = (String(localized: "Ajouté"), kept + r.notes.map { "\n• " + $0 }.joined())
                case .failure(let e):
                    RunJournal.app("mods : \(url.lastPathComponent) non ajouté : \(e.message)")
                    if let saveCandidate {
                        pendingSave = saveCandidate
                        report = ("未添加", "这个文件里没有这个游戏的 Mod / 金手指。如果它其实是存档，点「作为存档导入」即可（导入前自动备份原存档）；存档也可以在游戏页「存档」区点「导入存档」，单个存档文件不用先压缩。")
                    } else {
                        report = ("未添加", e.message)
                    }
                }
                reload()
            }
        }
    }
}

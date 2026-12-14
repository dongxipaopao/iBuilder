import SwiftUI
import UniformTypeIdentifiers

/// DLC (add-on content) of a `.nsp` / `.xci` game, docs/DLC.md.
///
/// The player attaches containers to a game: a `.nsp` of one DLC (from Files, copied into `games/` like an update), a file already in the library, or the game's own
/// file when it is a SuperXCI that holds its DLC.  The list is `Documents/games/<id>/dlc.list` (one path per line, relative to Documents); the next build gives it to the chain as
/// `nsp_dlc=` (`ChainRunner.writeConfig`), whose stage 1 pairs each file with the game by title id, writes `games/<id>/aoc/<index>.img` and removes the images of DLC taken off.
/// A file is checked here too, before it is listed (`ibuilder_dlc_inspect`, with the keys of `Documents/prod.keys`): one for another game is refused by name.
enum DLCStore {
    /// One add-on content a file holds (a line of `ibuilder_dlc_inspect`).
    struct Found: Hashable {
        let titleId: String
        let application: String
        let version: String
        let romfs: Int64
        let status: String
        var ok: Bool { status == "ok" }
    }

    static func listURL(_ id: String) -> URL { Engine.gameDir(id).appendingPathComponent("dlc.list") }

    /// The paths of the list, as stored (relative to Documents when inside it).
    static func stored(_ id: String) -> [String] {
        guard let text = try? String(contentsOf: listURL(id), encoding: .utf8) else { return [] }
        return DLCListLogic.parse(text).active
    }

    static func url(forStored path: String) -> URL {
        // an absolute path stored by an earlier install names that install's container: it follows the current one (StoredPaths)
        path.hasPrefix("/") ? URL(fileURLWithPath: StoredPaths.rebase(path)) : Engine.documents.appendingPathComponent(path)
    }

    static func stored(path url: URL) -> String {
        let docs = Engine.documents.standardizedFileURL.path + "/"
        let p = url.standardizedFileURL.path
        return p.hasPrefix(docs) ? String(p.dropFirst(docs.count)) : p
    }

    static func listExists(_ id: String) -> Bool {
        FileManager.default.fileExists(atPath: listURL(id).path)
    }

    /// The files of `dir` (and `Engine.importsDir` when using default `Engine.gamesDir`) whose filename's `[ID]` says they are DLCs of `id` (`.nsp`/`.xci`/`.nsz`/`.xcz`), sorted by name.
    static func discoveredFiles(for id: String, in dir: URL = Engine.gamesDir) -> [URL] {
        let want = id.uppercased()
        guard !want.isEmpty else { return [] }
        let dirs = dir == Engine.gamesDir ? [Engine.gamesDir, Engine.importsDir] : [dir]
        var seen = Set<String>()
        var found: [URL] = []
        for d in dirs {
            guard let entries = try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for u in entries where ["nsp", "xci", "nsz", "xcz"].contains(u.pathExtension.lowercased()) {
                guard let tid = FolderScan.titleId(in: u.lastPathComponent),
                      case .dlc(let of) = ContentKind.of(titleId: tid),
                      of == want else { continue }
                if seen.insert(u.lastPathComponent.lowercased()).inserted {
                    found.append(u)
                }
            }
        }
        return found.sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }

    private static func discoveredEntries(for id: String, in dir: URL = Engine.gamesDir) -> [DLCListLogic.DiscoveredFile] {
        discoveredFiles(for: id, in: dir).map { url in
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return DLCListLogic.DiscoveredFile(storedPath: stored(path: url), modifiedAt: mod)
        }
    }

    private static func readListWithMtime(_ id: String) -> (text: String?, modifiedAt: Date?) {
        let u = listURL(id)
        let text = try? String(contentsOf: u, encoding: .utf8)
        let mod = (try? FileManager.default.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date
        return (text, mod)
    }

    /// Stored paths for `id`: merges `dlc.list` with newly arrived DLCs in `dir` that were not manually removed.
    static func effectiveStored(_ id: String, in dir: URL = Engine.gamesDir) -> [String] {
        let (text, mod) = readListWithMtime(id)
        return DLCListLogic.effectiveStored(listText: text, listModifiedAt: mod, discovered: discoveredEntries(for: id, in: dir))
    }

    /// The files of the list that are still there, as absolute paths.
    static func files(_ id: String, in dir: URL = Engine.gamesDir) -> [URL] {
        effectiveStored(id, in: dir).map(url(forStored:)).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// What the chain's config key `nsp_dlc` says: the files, `|`-separated (`ibuilder_pipeline::config::NSP_DLC_SEP`); empty for none.
    static func configValue(for id: String?, extra: [URL] = [], in dir: URL = Engine.gamesDir) -> String {
        var all: [URL] = []
        if let id, !id.isEmpty { all.append(contentsOf: files(id, in: dir)) }
        all.append(contentsOf: extra)
        var seen = Set<String>()
        var out: [String] = []
        for u in all {
            let key = u.standardizedFileURL.path
            if seen.insert(key).inserted { out.append(u.path) }
        }
        return out.joined(separator: "|")
    }

    private static func writeList(_ id: String, _ text: String) {
        try? FileManager.default.createDirectory(at: Engine.gameDir(id), withIntermediateDirectories: true)
        try? text.write(to: listURL(id), atomically: true, encoding: .utf8)
    }

    /// Explicit user addition (Files, `DLCSheet`, or explicit NAS choice): attaches `file` and clears any manual removal for it.
    static func add(_ id: String, file: URL, in dir: URL = Engine.gamesDir) {
        let (text, mod) = readListWithMtime(id)
        let next = DLCListLogic.adding(stored(path: file), to: text, listModifiedAt: mod, discovered: discoveredEntries(for: id, in: dir))
        writeList(id, next)
    }

    /// Automatic arrival from a source (NAS / LAN / folder): attaches `file` unless the player previously removed it by hand.
    static func addFromSource(_ id: String, file: URL, in dir: URL = Engine.gamesDir) {
        let (text, mod) = readListWithMtime(id)
        guard let next = DLCListLogic.addingFromSource(stored(path: file), to: text, listModifiedAt: mod, discovered: discoveredEntries(for: id, in: dir)) else {
            return
        }
        writeList(id, next)
    }

    /// Resolves the target base game(s) of a newly landed DLC (by `hintTitleId` / filename `[ID]`, falling back to CNMT
    /// inspection when keys are loaded) and registers it in `dlc.list`. When `explicitChoice` is `false`, a DLC previously
    /// removed by the player stays excluded.
    static func registerArrivedDLC(file: URL, hintTitleId: String? = nil, explicitChoice: Bool, in dir: URL = Engine.gamesDir) {
        guard !file.lastPathComponent.contains("|") else { return }
        var bases: [String] = []
        if let tid = hintTitleId ?? FolderScan.titleId(in: file.lastPathComponent),
           case .dlc(let base) = ContentKind.of(titleId: tid) {
            bases.append(base)
        } else if Engine.keysPresent {
            let found = inspect(file).found.filter { $0.ok && !$0.application.isEmpty }
            var seen = Set<String>()
            for f in found {
                let app = f.application.uppercased()
                if seen.insert(app).inserted { bases.append(app) }
            }
        }
        for base in bases {
            if explicitChoice {
                add(base, file: file, in: dir)
            } else {
                addFromSource(base, file: file, in: dir)
            }
        }
    }

    /// Manual removal in `DLCSheet`: removes `s` from the active list and records `# removed:` so auto-discovery
    /// and automatic source arrivals do not re-enable it.
    static func remove(_ id: String, stored s: String, in dir: URL = Engine.gamesDir) {
        let (text, mod) = readListWithMtime(id)
        let next = DLCListLogic.removing(s, from: text, listModifiedAt: mod, discovered: discoveredEntries(for: id, in: dir))
        writeList(id, next)
    }

    /// The add-on contents `file` holds, or the reason it cannot be read (no `prod.keys`, not a container...).
    static func inspect(_ file: URL) -> (found: [Found], error: String?) {
        guard Engine.loadDirectKeys(reason: "DLC") else {
            return ([], String(localized: "Il manque prod.keys : sans les clés, un fichier de DLC ne peut pas être lu (Réglages › Clés)."))
        }
        // the usual buf/cap protocol: the length the text needs, or a negative code with the reason in the buffer
        var rc: Int32 = 0
        let out = file.path.withCString { path in Engine.text { buf, cap in rc = ibuilder_dlc_inspect(path, buf, cap); return rc } }
        if rc < 0 { return ([], out.isEmpty ? Engine.lastError() : out) }
        let found: [Found] = out.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 5 else { return nil }
            return Found(titleId: f[0], application: f[1], version: f[2], romfs: Int64(f[3]) ?? 0, status: f[4])
        }
        return (found, nil)
    }

    /// Whether `file` may be attached to the game `id`: the add-ons of it that belong to the game, or the reason it is refused (by name).
    static func check(_ file: URL, for id: String) -> (found: [Found], refusal: String?) {
        let name = file.lastPathComponent
        let r = inspect(file)
        if let e = r.error { return ([], "\(name) : \(e)") }
        if r.found.isEmpty { return ([], String(localized: "\(name) : aucun contenu additionnel dedans (ce n'est pas un fichier de DLC).")) }
        let mine = r.found.filter { $0.application.caseInsensitiveCompare(id) == .orderedSame }
        if mine.isEmpty {
            let others = Set(r.found.map(\.application)).sorted().joined(separator: ", ")
            return ([], String(localized: "\(name) : DLC d'un autre jeu (\(others)), pas de ce jeu (\(id))."))
        }
        if let bad = mine.first(where: { !$0.ok }) { return ([], String(localized: "\(name) : \(bad.titleId) illisible (\(bad.status)).")) }
        return (mine, nil)
    }

    /// Late DLC import (no rebuild): the container's add-ons of `id` become full aoc/<index>.img images,
    /// read at the next boot; other indices are untouched. Needs prod.keys in Documents.
    static func importLate(file: URL, for id: String) -> (count: Int, error: String?) {
        guard Engine.loadDirectKeys(reason: "DLC") else {
            return (0, "缺少 prod.keys：先在导入页选 prod.keys 导入，再导入 DLC。")
        }
        var buf = [CChar](repeating: 0, count: 4096)
        let rc = file.path.withCString { c in
            Engine.documents.path.withCString { d in
                id.withCString { t in ibuilder_dlc_import(c, d, t, &buf, Int32(buf.count)) }
            }
        }
        if rc < 0 {
            let said = String(cString: buf)
            return (0, said.isEmpty ? Engine.lastError() : said)
        }
        // keep the list honest for a later rebuild/re-export from iBuilder
        add(id, file: file)
        return (Int(rc), nil)
    }

    /// The summary of the game's row: « aucun », « 1 fichier · 3 DLC ».
    static func summary(_ id: String) -> String {
        let files = files(id)
        if files.isEmpty { return String(localized: "aucun") }
        var n = 0
        for f in files { n += inspect(f).found.filter { $0.application.caseInsensitiveCompare(id) == .orderedSame }.count }
        return files.count == 1 ? String(localized: "1 fichier · \(n) DLC") : String(localized: "\(files.count) fichiers · \(n) DLC")
    }
}

/// The row of the game sheet: « DLC », with its own sheet.
struct DLCRow: View {
    let item: ShelfItem
    let id: String
    @State private var show = false
    @State private var line = String(localized: "aucun")

    var body: some View {
        Button { show = true } label: { ListRow(title: "DLC", value: line, symbol: "puzzlepiece.extension") }
            .buttonStyle(.plain)
            .accessibilityIdentifier("game-dlc")
            .onAppear { line = id.isEmpty ? "—" : DLCStore.summary(id) }
            .sheet(isPresented: $show, onDismiss: { line = id.isEmpty ? "—" : DLCStore.summary(id) }) { DLCSheet(item: item, id: id) }
    }
}

/// The DLC of one game: what is attached, how to attach (Files, the library, the game's own file) and remove.  Nothing is built here: the next build takes the list.
struct DLCSheet: View {
    let item: ShelfItem
    let id: String
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gameAccent) private var gameAccent
    @State private var attached: [Row] = []
    @State private var message = ""
    @State private var picking = false
    @State private var offers: [Offer] = []
    /// the updates / DLCs of this game a source holds and this device does not: « Depuis le NAS… » (`CompanionChoiceSheet`)
    @State private var nasOffer: SourceStore.CompanionChoice?
    @State private var nasChoice: SourceStore.CompanionChoice?

    struct Row: Identifiable {
        let stored: String
        let file: URL
        let found: [DLCStore.Found]
        var id: String { stored }
    }

    struct Offer: Identifiable {
        let file: URL
        let found: [DLCStore.Found]
        let own: Bool
        var id: String { file.path }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.sheet.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text("DLC").font(Theme.display(22, .bold)).foregroundStyle(Theme.text)
                                InfoHintButton(
                                    title: "Fonctionnement des DLC",
                                    message: "Les DLC attachés sont lus au prochain build : chacun devient une image que le jeu voit comme son contenu additionnel. Un fichier d'un autre jeu est automatiquement refusé."
                                )
                            }
                            Text(verbatim: "\(item.name) · \(id)").font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.dim)
                        }
                        Spacer()
                        RoundIconButton(symbol: "xmark", size: 36, label: "Fermer") { dismiss() }
                    }

                    HStack {
                        Text(attached.isEmpty ? String(localized: "Aucun DLC attaché") : (attached.count == 1 ? String(localized: "1 fichier DLC attaché") : String(localized: "\(attached.count) fichiers DLC attachés")))
                            .font(Theme.body(13, .semibold))
                            .foregroundStyle(attached.isEmpty ? Theme.muted : gameAccent)
                        Spacer()
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                            .fill(Theme.surface)
                            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.line))
                    )

                    if !attached.isEmpty {
                        SectionLabel(title: "Attachés")
                        GroupCard {
                            ForEach(Array(attached.enumerated()), id: \.element.id) { i, row in
                                if i > 0 { Hairline() }
                                attachedRow(row)
                            }
                        }
                    }

                    if !offers.isEmpty {
                        SectionLabel(title: "Détectés dans ta bibliothèque")
                        GroupCard {
                            ForEach(Array(offers.enumerated()), id: \.element.id) { i, o in
                                if i > 0 { Hairline() }
                                Button { attach(o.file) } label: {
                                    ListRow(title: o.own ? Text("Ce fichier contient ses DLC") : Text(verbatim: o.file.lastPathComponent),
                                            value: Text("\(o.found.count) DLC"), symbol: o.own ? "shippingbox" : "square.stack.3d.up",
                                            caption: o.own ? Text(verbatim: o.file.lastPathComponent) : nil)
                                }.buttonStyle(.plain)
                            }
                        }
                    }

                    if !message.isEmpty { Text(message).font(Theme.body(12)).foregroundStyle(Theme.muted) }
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, nasOffer == nil ? 92 : 146)
            }
            .scrollIndicators(.hidden)

            VStack(spacing: 8) {
                if nasOffer != nil {
                    CapsuleButton(title: "Depuis le NAS…", symbol: "externaldrive.connected.to.line.below", kind: .secondary, height: 44, font: 14) {
                        nasChoice = SourceStore.shared.companionChoice(forTitleId: id, title: item.name)
                    }
                    .accessibilityIdentifier("dlc-from-nas")
                }
                CapsuleButton(title: "Ajouter depuis Fichiers…", symbol: "folder.badge.plus", height: 50) {
                    picking = true
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
        }
        .preferredColorScheme(.dark)
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: SourceStore.landed)) { _ in reload() }
        .safeFileImporter(isPresented: $picking, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            importFromFiles(urls)
        }
        // « Mises à jour et DLC » for this game (no « Jeu seul »): what is checked is downloaded into games/, where the game picks it up like a file added from Files
        .sheet(item: $nasChoice, onDismiss: { reload() }) { choice in CompanionChoiceSheet(choice: choice) }
    }

    private func attachedRow(_ row: Row) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row.file.lastPathComponent).font(Theme.body(14)).foregroundStyle(Theme.text).lineLimit(2)
                Text(row.found.isEmpty ? String(localized: "illisible") : row.found.map { "\($0.titleId.suffix(4)) v\($0.version)" }.joined(separator: " · "))
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(row.found.isEmpty ? Theme.warn : Theme.dim).lineLimit(2)
            }
            Spacer()
            Button { DLCStore.remove(id, stored: row.stored); reload(); message = String(localized: "Retiré de la liste ; le prochain build l'enlève du jeu.") } label: {
                Image(systemName: "trash").foregroundStyle(Theme.error.opacity(0.85))
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }

    private func reload() {
        guard !id.isEmpty else { return }
        nasOffer = item.remote == nil ? SourceStore.shared.companionChoice(forTitleId: id, title: item.name) : nil
        attached = DLCStore.effectiveStored(id).compactMap { s in
            let f = DLCStore.url(forStored: s)
            guard FileManager.default.fileExists(atPath: f.path) else { return nil }
            let mine = DLCStore.inspect(f).found.filter { $0.application.caseInsensitiveCompare(id) == .orderedSame }
            return Row(stored: s, file: f, found: mine)
        }
        // the library's files that hold DLC of this game: the game's own file (a SuperXCI), and the others the library knows
        let have = Set(attached.map(\.file.path))
        var out: [Offer] = []
        for e in library.imports where !have.contains(e.id) && ["nsp", "xci", "nsz", "xcz"].contains(URL(fileURLWithPath: e.id).pathExtension.lowercased()) {
            let own = e.id == item.importEntry?.id
            // a file that is not the game's own is only looked into when its meta (else its name) says it may be a DLC of this game (a title id of this game's family), to keep the sheet quick
            if !own {
                guard case .dlc(let of) = Shelf.contentKind(of: e), of == id.uppercased() else { continue }
            }
            let r = DLCStore.check(URL(fileURLWithPath: e.id), for: id)
            if r.refusal == nil, !r.found.isEmpty { out.append(Offer(file: URL(fileURLWithPath: e.id), found: r.found, own: own)) }
        }
        offers = out
    }

    /// Files picked in Files: copied (cloned when it can be) into a hidden folder of `games/` (`.dlc-import-<UUID>/`), checked there, and moved to
    /// `games/<name>` only when accepted: a refused file never replaces a file of the same name that was already there (`DLCImportStaging`).
    private func importFromFiles(_ urls: [URL]) {
        var ok: [String] = [], refused: [String] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let name = url.lastPathComponent
            guard ["nsp", "xci", "nsz", "xcz"].contains(url.pathExtension.lowercased()) else { refused.append(String(localized: "\(name) (pas un .nsp, .xci, .nsz ou .xcz)")); continue }
            if name.contains("|") { refused.append(String(localized: "\(name) (le nom contient « | »)")); continue }
            let dest = Engine.gamesDir.appendingPathComponent(name)
            let r = DLCImportStaging.importFile(url, to: dest, place: { src, to in
                _ = try GameImport.place(src: src, dest: to, expected: 0, cancel: CancelFlag()) { _, _ in }
            }, check: { DLCStore.check($0, for: id) })
            if let why = r.refusal { refused.append(why); continue }
            let found = r.found
            DLCStore.add(id, file: dest)
            ok.append("\(name) (\(found.count) DLC)")
        }
        library.refresh()
        reload()
        var out = ""
        if !ok.isEmpty { out += String(localized: "Ajouté : \(ok.joined(separator: ", ")). Reconstruis le jeu pour l'inclure. ") }
        if !refused.isEmpty { out += String(localized: "Refusé : \(refused.joined(separator: " ; ")).") }
        message = out.isEmpty ? String(localized: "Rien n'a été choisi.") : out
    }

    private func attach(_ file: URL) {
        let r = DLCStore.check(file, for: id)
        if let why = r.refusal { message = String(localized: "Refusé : \(why)"); return }
        DLCStore.add(id, file: file)
        reload()
        message = String(localized: "Ajouté : \(file.lastPathComponent) (\(r.found.count) DLC). Reconstruis le jeu pour l'inclure.")
    }
}

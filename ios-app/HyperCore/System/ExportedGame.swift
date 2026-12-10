import Foundation

/// The player an IPA export makes of this app (docs/EXPORT-LIVECONTAINER.md).
///
/// An exported IPA is this app's own bundle with one game inside: `Frameworks/DmGameProbe.framework` (the game, loaded from
/// the bundle: every installer signs `Frameworks/`) and `ExportedGame/` (a manifest and the files the boot reads from
/// Documents).  This file is the player's half of that contract:
///
///   * `isPlayer`: the bundle carries `ExportedGame/manifest.tsv` (written by `ibuilder-export`, read as `KEY<TAB>value`);
///   * `frameworkURL`: where the boot finds the game (the bundle, not `Documents/DmGameProbe.framework`);
///   * an export « sans les shaders » (`shadersAbsent`, manifest `shaders absent`) carries no shader library: the player cannot translate the game's shaders
///     (the IPA has neither the game's `ExeFS/main` nor the translator), so it is given the `<id>.shaders.tar` the main app made (`installShaderPack`, or the file
///     dropped in Documents, which the boot unpacks by itself) and refuses to boot until a library is there (`shaderLibrary`);
///   * `installIfNeeded()`: at the launch, the game's small files go into Documents (the stamp, the profile, the game's
///     folder: never over a file the player already has, so settings stay), and the big ones (the rewritten modules, the shader
///     library, the game's files) are cloned there once per export (APFS clone: the same blocks, no second copy).
///
/// Nothing here runs in the app itself: with no manifest `isPlayer` is false and every call returns at once.
enum ExportedGame {
    static var root: URL { Bundle.main.bundleURL.appendingPathComponent("ExportedGame", isDirectory: true) }

    /// `KEY<TAB>value` rows of `ExportedGame/manifest.tsv`, or nil in the app itself.
    static let manifest: [String: String]? = {
        guard let text = try? String(contentsOf: root.appendingPathComponent("manifest.tsv"), encoding: .utf8) else { return nil }
        var out: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 { out[String(parts[0])] = String(parts[1]) }
        }
        return out["title_id"] == nil ? nil : out
    }()

    static var isPlayer: Bool { manifest != nil }
    static var titleId: String? { manifest?["title_id"] }

    /// The export was made for Apple TV (manifest `platform tvos`, written by `ibuilder-export`): this player
    /// runs on the TV, where there is no Files picker, so a missing RomFS.img is imported over the network
    /// instead (`TVRomfsImport`). iOS exports say `platform ios` and never take that path.
    static var isTVPlayer: Bool { manifest?["platform"] == "tvos" }

    // MARK: « Sans les shaders »

    /// An export « sans RomFS.img » (`IBUILDER_EXPORT_NO_ROMFS`): no RomFS image or descriptor is shipped in the IPA.
    static var romfsAbsent: Bool { manifest?["romfs"] == "absent" }
    static var omittedRomfsBytes: Int64 { manifest?["romfs_omitted_bytes"].flatMap { Int64($0) } ?? 0 }

    /// Checks that `url` is a regular file starting with the 8-byte `DMROMFS1` full-image header.
    static func isValidFullRomfs(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue,
              let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 8) else { return false }
        return head == Data("DMROMFS1".utf8)
    }

    /// Ensures `Documents/extract/RomFS.img` is a valid full `DMROMFS1` image; if dropped at `Documents/RomFS.img`, moves it into `Documents/extract/RomFS.img`.
    static func ensureRomfsInPlace() -> Bool {
        let target = Engine.documents.appendingPathComponent("extract/RomFS.img")
        if isValidFullRomfs(target) { return true }
        let rootCandidates = ["RomFS.img", "romfs.img"]
        for name in rootCandidates {
            let candidate = Engine.documents.appendingPathComponent(name)
            if isValidFullRomfs(candidate) {
                try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.removeItem(at: target)
                try? fm.removeItem(at: Engine.documents.appendingPathComponent("extract/RomFS.img.src"))
                if (try? fm.moveItem(at: candidate, to: target)) != nil {
                    RunJournal.app("export : RomFS.img déplacé vers extract/RomFS.img")
                    return true
                }
            }
        }
        return false
    }

    /// The folder of the main app's `Exports/` where an export leaves the files its IPA does not carry (`IPAExport.companionDir`): the game's
    /// name, made safe for a folder name, else its title id. The exported app names it in its instructions (it reads the same name in its manifest).
    nonisolated static func companionFolderName(name: String, titleId: String) -> String {
        ExportCompanionLogic.folderName(name: name, titleId: titleId)
    }

    /// Where the main app left the files this export asks for: Fichiers › iBuilderNX › Exports › this folder (nil in the app itself).
    static var companionFolder: String? {
        guard let m = manifest, let tid = m["title_id"] else { return nil }
        return companionFolderName(name: m["name"] ?? "", titleId: tid)
    }

    /// The IPA was exported without its shader library (`ExportedGame/manifest.tsv`: `shaders` `absent`). Absent from an older manifest: the library is there.
    static var shadersAbsent: Bool { manifest?["shaders"] == "absent" }
    /// What the library weighs (the bytes the export left out), for the card that asks for the pack.
    static var omittedShaderBytes: Int64 { manifest?["shaders_omitted_bytes"].flatMap { Int64($0) } ?? 0 }
    /// How many shaders the library holds, when the export knew.
    static var shaderCount: Int { manifest?["shader_map_rows"].flatMap { Int($0) } ?? 0 }

    enum ShaderLibrary: Equatable {
        /// a library of this app's chain and its shader map are in `Documents/shaders/<cache profile>/<id>`
        case ready
        /// `<id>.shaders.tar` is in Documents, not unpacked yet
        case tarWaiting
        case missing
    }

    /// The player's own writable cache profile folder name (`classic_v1` / `bindless_v1`): where the library is, whatever the export carried.
    static var cacheProfile: String { Engine.cacheDir(word: titleId.map { Engine.flags(titleId: $0) } ?? 0) }

    /// The translation chain this app's host was built with (`HyperBuild.plist`): a library of another chain is refused by the host.
    private static var shaderChain: String {
        guard let url = Bundle.main.url(forResource: "HyperBuild", withExtension: "plist"),
              let d = NSDictionary(contentsOf: url) as? [String: String] else { return "" }
        return d["shader_chain"] ?? ""
    }

    /// `ibuilder_shader_pack_state`: looks only. Anything the core cannot answer reads as `missing`.
    static func shaderLibrary() -> ShaderLibrary {
        guard let tid = titleId else { return .missing }
        var buf = [CChar](repeating: 0, count: 64)
        let rc = ibuilder_shader_pack_state(Engine.documents.path, tid, cacheProfile, shaderChain, &buf, 64)
        guard rc == 0 else { return .missing }
        switch String(cString: buf) {
        case "ready": return .ready
        case "tar": return .tarWaiting
        default: return .missing
        }
    }

    /// `ibuilder_shader_pack_install`: unpacks the waiting `<id>.shaders.tar` into the player's own `Documents/shaders/<cache profile>/<id>`. Slow for a big library (off the
    /// main thread). `nil`: the library is there; else why not (already localized by the core in French, shown as is).
    nonisolated static func installShaderPack() -> String? {
        guard let tid = titleId else { return String(localized: "Cet export est incomplet : il n'annonce aucun jeu.") }
        var buf = [CChar](repeating: 0, count: 512)
        let rc = ibuilder_shader_pack_install(Engine.documents.path, tid, cacheProfile, shaderChain, &buf, 512)
        if rc == 0 { return nil }
        let why = String(cString: buf)
        RunJournal.app("export : installation du pack de shaders refusée (\(rc)) \(why)")
        return why.isEmpty ? String(localized: "Le pack de shaders n'a pas pu être installé (\(rc)).") : why
    }

    /// Where the waiting pack goes in Documents (the name the boot and `shaderLibrary` look for).
    static var packTarURL: URL? { titleId.map { Engine.documents.appendingPathComponent("\($0.uppercased()).shaders.tar") } }

    /// The game's executable inside the bundle.
    static var frameworkURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Frameworks/DmGameProbe.framework/DmGameProbe")
    }

    private static let fm = FileManager.default

    /// What the first launch of an export did, one line per step (also written to the run journal).
    @discardableResult
    static func installIfNeeded() -> [String] {
        guard let m = manifest, let tid = m["title_id"] else { return [] }
        let docs = Engine.documents
        var said: [String] = []
        func say(_ s: String) { said.append(s); RunJournal.app("export : \(s)") }

        // One marker per export (its timestamp): a newer export of the same game replaces the heavy files, the same one touches nothing.
        let exported = m["exported"] ?? "?"
        let marker = docs.appendingPathComponent(".exported-game-\(tid)")
        let done = (try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fresh = done != exported

        // 1. the small files: build-owned files overwrite when `fresh == true`, while user settings/saves stay
        let small = root.appendingPathComponent("documents", isDirectory: true)
        let smallRoot = small.resolvingSymlinksInPath().path + "/"
        if let walker = fm.enumerator(at: small, includingPropertiesForKeys: [.isDirectoryKey]) {
            var copied = 0
            for case let url as URL in walker {
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
                let resolvedPath = url.resolvingSymlinksInPath().path
                guard resolvedPath.hasPrefix(smallRoot) else { continue }
                let rel = String(resolvedPath.dropFirst(smallRoot.count))
                let dest = docs.appendingPathComponent(rel)
                // hyperflags.tsv (the cache profile the shaders were built for) follows the IPA: the player has no screen to change it
                let isUserOwned = rel.hasSuffix("/settings.tsv") || rel.contains("/save/") || rel.contains("/saves/") || rel.contains("/save_device/") || rel.contains("/snapshots/") || rel.hasSuffix("/save.size") || rel.hasSuffix("/save_device.size")
                let shouldOverwrite = rel == "gameapp.framework" || (fresh && !isUserOwned)
                if fm.fileExists(atPath: dest.path) && !shouldOverwrite { continue }
                try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.removeItem(at: dest)
                if (try? fm.copyItem(at: url, to: dest)) != nil { copied += 1 }
            }
            if copied > 0 { say("\(copied) petit(s) fichier(s) dans Documents (profil, tampon, dossier du jeu)") }
        }
        guard fresh else { return said }

        var ok = true
        // Reconstruct any sparse DirectArchive AOC images from `.sparse` pieces stored under `aoc-sparse/`
        if let aocSpec = m["aoc_sparse"], !aocSpec.isEmpty {
            for entry in aocSpec.split(separator: ";") {
                let parts = entry.split(separator: ":").map(String.init)
                guard parts.count == 3,
                      !parts[0].isEmpty,
                      !parts[0].contains(".."),
                      let total = UInt64(parts[1]),
                      let indexOff = UInt64(parts[2]) else {
                    ok = false
                    continue
                }
                let targetImg = docs.appendingPathComponent(parts[0])
                let piece = root.appendingPathComponent("aoc-sparse/\(parts[0]).sparse")
                if !rebuildSparse(piece: piece, total: total, indexOff: indexOff, into: targetImg, say: say) {
                    ok = false
                }
            }
        }

        // 2. the rewritten modules and the game's control.nacp (when bundled: save sizes, error codes, LDN LocalCommunicationId)
        if !replace(root.appendingPathComponent("extract/flat"), with: docs.appendingPathComponent("extract/flat"), what: "modules réécrits", say: say) {
            ok = false
        }
        let bundledNacp = root.appendingPathComponent("extract/control.nacp")
        let dstNacp = docs.appendingPathComponent("extract/control.nacp")
        if fm.fileExists(atPath: bundledNacp.path) {
            if !replace(bundledNacp, with: dstNacp, what: "données de contrôle (control.nacp)", say: say) {
                ok = false
            }
        } else {
            try? fm.removeItem(at: dstNacp)
        }

        // 3. the shader library, where the boot looks for it
        if m["shaders"] == "absent" {
            // « sans les shaders »: no library to clone, and the one a former export left in Documents is NOT removed (the same game, the same chain: it still serves).
            // The game's small tables go where the pipeline looks for them when it tops a pack up (`Documents/profile-derived/<id>`), overwrite on fresh export.
            let tables = root.appendingPathComponent("shader-tables", isDirectory: true)
            let derived = docs.appendingPathComponent("profile-derived/\(tid)", isDirectory: true)
            var copied = 0
            for name in ["bf_want.tsv", "dual_want.tsv", "geo_mesh.tsv", "shader_facts_manual.tsv", "pso_manifest.tsv", "pso_manifest.tsv.gz", "shader_seen.tsv", "bench.tsv"] {
                let src = tables.appendingPathComponent(name), dest = derived.appendingPathComponent(name)
                guard fm.fileExists(atPath: src.path) else { continue }
                try? fm.createDirectory(at: derived, withIntermediateDirectories: true)
                try? fm.removeItem(at: dest)
                if (try? fm.copyItem(at: src, to: dest)) != nil { copied += 1 }
            }
            say("export sans les shaders : la bibliothèque n'est pas dans l'IPA (\(copied) petite(s) table(s) du jeu en place), le pack \(tid).shaders.tar est à fournir")
        } else if let rel = m["shader_pack"], !rel.contains("..") {
            if !replace(root.appendingPathComponent("pack"), with: docs.appendingPathComponent(rel), what: "bibliothèque de shaders", say: say) {
                ok = false
            }
        }

        // 4. the game's files
        let image = docs.appendingPathComponent("extract/RomFS.img")
        try? fm.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
        switch m["romfs"] {
        case "full":
            if !replace(root.appendingPathComponent("extract/RomFS.img"), with: image, what: "fichiers du jeu (image complète)", say: say) {
                ok = false
            }
            try? fm.removeItem(at: docs.appendingPathComponent("extract/RomFS.img.src"))
        case "reference":
            if !rebuildSparse(m, into: image, say: say) { ok = false }
            let src = root.appendingPathComponent("extract/RomFS.img.src")
            let dstSrc = docs.appendingPathComponent("extract/RomFS.img.src")
            try? fm.removeItem(at: dstSrc)
            do {
                try fm.copyItem(at: src, to: dstSrc)
                say("le jeu n'est pas dans l'export : \(m["containers"] ?? "son conteneur") (+ prod.keys pour un .nsp/.xci) doit être dans les Documents de cette app")
            } catch {
                ok = false
                say("RomFS.img.src : copie impossible (\(error.localizedDescription))")
            }
        case "absent":
            try? fm.removeItem(at: docs.appendingPathComponent("extract/RomFS.img.src"))
            if fm.fileExists(atPath: image.path) && !isValidFullRomfs(image) {
                try? fm.removeItem(at: image)
            }
            _ = ensureRomfsInPlace()
            say("export sans RomFS.img : place RomFS.img dans Documents/extract/RomFS.img avant de jouer")
        default:
            say("aucun fichier de jeu dans cet export")
        }
        if ok {
            try? exported.write(to: marker, atomically: true, encoding: .utf8)
        }
        return said
    }

    /// `to` becomes a clone of `from`: the old folder (an earlier export) is removed first.
    @discardableResult
    private static func replace(_ from: URL, with to: URL, what: String, say: (String) -> Void) -> Bool {
        guard fm.fileExists(atPath: from.path) else { say("\(what) : absent de l'export"); return false }
        try? fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: to)
        do {
            try fm.copyItem(at: from, to: to)
            say("\(what) installés (clone APFS)")
            return true
        } catch {
            say("\(what) : copie impossible (\(error.localizedDescription))")
            return false
        }
    }

    /// A DirectArchive image is a header, a hole and an index at the end: the export carries the header and the index
    /// (`RomFS.img.sparse`), this lays them back in a sparse file of the original length.
    @discardableResult
    private static func rebuildSparse(_ m: [String: String], into image: URL, say: (String) -> Void) -> Bool {
        let piece = root.appendingPathComponent("extract/RomFS.img.sparse")
        guard let total = m["romfs_len"].flatMap({ UInt64($0) }),
              let indexOff = m["romfs_index_off"].flatMap({ UInt64($0) }) else {
            say("index du jeu illisible : image non recréée")
            return false
        }
        return rebuildSparse(piece: piece, total: total, indexOff: indexOff, into: image, say: say)
    }

    @discardableResult
    private static func rebuildSparse(piece: URL, total: UInt64, indexOff: UInt64, into image: URL, say: (String) -> Void) -> Bool {
        guard let data = try? Data(contentsOf: piece), data.count > 32, total > indexOff else {
            say("index du jeu illisible : image non recréée")
            return false
        }
        try? fm.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: image)
        let fd = open(image.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { say("RomFS.img : création impossible (errno \(errno))"); return false }
        var ok = ftruncate(fd, off_t(total)) == 0
        ok = ok && data.withUnsafeBytes { raw -> Bool in
            let base = raw.baseAddress!
            return pwrite(fd, base, 32, 0) == 32
                && pwrite(fd, base + 32, data.count - 32, off_t(indexOff)) == data.count - 32
        }
        close(fd)
        if !ok { try? fm.removeItem(at: image) }
        say(ok ? "index du jeu recréé (\(data.count - 32) octets d'index, image de \(total) octets, trou compris)" : "RomFS.img : écriture impossible (errno \(errno))")
        return ok
    }
}

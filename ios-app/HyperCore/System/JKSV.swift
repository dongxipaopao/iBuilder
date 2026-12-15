import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// JKSV, the Switch's save manager: import and export of a game's save in its folder layout (`GameAppSaves.cs` of the reference app).
///
/// JKSV keeps a backup as a zip whose entries are the save's own files at the root of the archive (or as a plain folder of those files), under
/// `JKSV/<game name>/` on the SD card.  So:
///  * « Exporter vers JKSV » writes `Documents/Exports/JKSV/<game>/<game> - <date>.zip` from the live save or from a snapshot: copy the `JKSV` folder
///    (Files › iBuilderNX › Exports) to the SD card's `JKSV` folder and JKSV lists it, or restore it from JKSV's own menu;
///  * « Importer une sauvegarde JKSV » takes a JKSV `.zip` or folder, reads it with the Rust core (`ibuilder_jksv_import`: an entry that leaves the folder
///    refuses the whole import, `__MACOSX` and `.DS_Store` are skipped) into a folder beside the save, keeps the current save as a snapshot
///    « avant-import », then swaps the import in with the same atomic replacement a restore uses.  An import can be undone by restoring that snapshot.
/// The save's own folder (`games/<id>/save`) is the zip's root, exactly as `GameSaves.SaveDir` of the reference app: a game's files stay where the engine
/// wrote them.  The device save is not part of the account save JKSV keeps and is not touched.  Never while the game runs: its files are open.
@MainActor
enum JKSV {
    static var root: URL { Saves.exportsDir.appendingPathComponent("JKSV", isDirectory: true) }

    struct Outcome {
        let ok: Bool
        let message: String
        var url: URL?
    }

    /// A save arrives as a JKSV .zip, a folder, or one raw save file (e.g. `MUD64.8`): all three are pickable (0.3.42).
    static var zipTypes: [UTType] { [.zip, .folder, .data] }

    private static let nameStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f
    }()

    /// A name JKSV and the Files app are both happy with.
    static func safeName(_ n: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = n.unicodeScalars.map { bad.contains($0) ? " " : String($0) }.joined()
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        return cleaned.isEmpty ? "Jeu" : String(cleaned.prefix(80))
    }

    /// Writes the JKSV zip of the files in `folder` (the live save, or a snapshot's payload).
    static func export(game: String, folder: URL, now: Date = Date()) -> Outcome {
        let dir = root.appendingPathComponent(safeName(game), isDirectory: true)
        // two exports of the same game in the same second (the live save, then a snapshot) must not replace each other
        let zip = SaveArchiveNaming.uniqueURL(in: dir, base: "\(safeName(game)) - \(nameStamp.string(from: now))", ext: "zip")
        var buf = [CChar](repeating: 0, count: 512)
        let rc = ibuilder_jksv_export(folder.path, zip.path, &buf, Int32(buf.count))
        let said = String(cString: buf)
        guard rc == 0 else { return Outcome(ok: false, message: said.isEmpty ? Engine.lastError() : said) }
        RunJournal.app("JKSV : export de \(game) → \(zip.lastPathComponent) (\(said))")
        return Outcome(ok: true, message: String(localized: "Exporté pour JKSV : JKSV/\(dir.lastPathComponent)/\(zip.lastPathComponent) (\(summary(said))). Copie le dossier JKSV d'Exports sur la carte SD."), url: zip)
    }

    /// "12 fichiers · 4,2 Mo" from `files=N bytes=M`.
    static func summary(_ said: String) -> String {
        var files = 0, bytes: Int64 = 0
        for part in said.split(separator: " ") {
            let kv = part.split(separator: "=")
            guard kv.count == 2 else { continue }
            if kv[0] == "files" { files = Int(kv[1]) ?? 0 } else if kv[0] == "bytes" { bytes = Int64(kv[1]) ?? 0 }
        }
        return files == 1 ? "1 个文件 · \(byteText(bytes))" : "\(files) 个文件 · \(byteText(bytes))"
    }

    /// Puts a JKSV backup (a zip or a folder, read where it is: the caller holds its security scope) in place of the game's save.
    /// The current save is kept first as a snapshot « avant-import ».
    static func importBackup(from source: URL, titleID: String, gameName: String) -> Outcome {
        let fm = FileManager.default
        let gameDir = Engine.gamesDir.appendingPathComponent(titleID, isDirectory: true)
        guard fm.fileExists(atPath: gameDir.path) else { return Outcome(ok: false, message: "游戏不存在：\(titleID)") }
        // One raw save file (not a zip, not a folder), e.g. the `MUD64.8` a save
        // download ships loose: it lands in the live save under its own name,
        // the other save files stay, and the current save is snapshotted first.
        // A zip is recognised by its magic, not its name (a renamed download
        // still imports as a zip).
        let isDir = (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        if !isDir, !isZip(source) {
            return importRawFile(source, titleID: titleID, gameName: gameName)
        }
        let staging = gameDir.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        var buf = [CChar](repeating: 0, count: 512)
        let rc = ibuilder_jksv_import(source.path, staging.path, &buf, Int32(buf.count))
        let said = String(cString: buf)
        guard rc == 0 else { return Outcome(ok: false, message: "存档导入失败：\(said.isEmpty ? Engine.lastError() : said)。原存档未动。") }

        // Unwrap a zip that wraps the save in one folder (`save/…`, or the
        // game-name folder a save download ships, possibly nested): the save's
        // files belong at the root. A zip whose root holds files is untouched.
        for _ in 0..<4 {
            guard let top = try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey], options: []),
                  top.count == 1,
                  (try? top[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { break }
            // all or nothing: a child that could not be moved up would be lost with the parked folder, and an incomplete save would replace the live one
            let parked = staging.appendingPathComponent(".unwrap-\(UUID().uuidString)", isDirectory: true)
            var unwrapped = false
            if (try? fm.moveItem(at: top[0], to: parked)) != nil {
                unwrapped = true
                let children = (try? fm.contentsOfDirectory(at: parked, includingPropertiesForKeys: nil, options: [])) ?? []
                for child in children {
                    let dst = staging.appendingPathComponent(child.lastPathComponent)
                    if (try? fm.moveItem(at: child, to: dst)) == nil { unwrapped = false; break }
                }
                if unwrapped, ((try? fm.contentsOfDirectory(atPath: parked.path)) ?? []).isEmpty {
                    try? fm.removeItem(at: parked)
                } else {
                    unwrapped = false
                }
            }
            if !unwrapped {
                try? fm.removeItem(at: staging)
                return Outcome(ok: false, message: "存档 zip 里的文件夹展开失败，原存档未动。")
            }
        }

        let live = Saves.liveSave(titleID)
        var kept: Saves.Snapshot?
        if fm.fileExists(atPath: live.path),
           ((try? fm.contentsOfDirectory(atPath: live.path)) ?? []).isEmpty == false {
            guard let s = Saves.snapshot(titleID: titleID, origin: .avantImport, label: "avant-import") else {
                try? fm.removeItem(at: staging)
                return Outcome(ok: false, message: "原存档备份失败，导入已取消，原存档未动。")
            }
            kept = s
        }
        // the swap a snapshot restore uses too (`SaveVault.swapIn`): the live save is set aside, never deleted first; if the new one cannot
        // take its place the old one goes back, so « l'ancienne est intacte » stays true; the staging is removed on every failure
        switch SaveVault.swapIn(staging: staging, live: live) {
        case .swapped:
            break
        case .liveIntact:
            return Outcome(ok: false, message: "存档替换失败，原存档完好。")
        case .liveAside(let aside):
            RunJournal.app("JKSV : l'ancienne sauvegarde de \(gameName) est restée dans \(aside.lastPathComponent)")
            // `kept` exists here (a live save is always snapshotted first): that snapshot is where the old save is
            let stamp = kept.map { Saves.humanStamp.string(from: $0.date) } ?? "?"
            return Outcome(ok: false, message: "存档替换失败：请还原导入前的自动备份（\(stamp)）。")
        }
        RunJournal.app("JKSV : import dans \(gameName) (\(said))" + (kept.map { " · ancienne sauvegarde gardée : \($0.folder)" } ?? ""))
        let what = summary(said)
        let message = kept.map { "存档已导入到 \(gameName)（\(what)），原存档已自动备份（\(Saves.humanStamp.string(from: $0.date))），重启游戏生效。" }
            ?? "存档已导入到 \(gameName)（\(what)），重启游戏生效。"
        return Outcome(ok: true, message: message)
    }

    /// Zip magic (`PK\x03\x04`, empty `PK\x05\x06`, spanned `PK\x07\x08`), whatever the file is named.
    private static func isZip(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4), head.count == 4 else { return false }
        return head[0] == 0x50 && head[1] == 0x4B && [UInt8(0x03), 0x05, 0x07].contains(head[2])
    }

    /// One loose save file into the live save, same name replaced, the rest kept.
    private static func importRawFile(_ source: URL, titleID: String, gameName: String) -> Outcome {
        let fm = FileManager.default
        let name = source.lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else {
            return Outcome(ok: false, message: "这个存档文件没有文件名，导入取消。")
        }
        let size = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0 else { return Outcome(ok: false, message: "存档文件 \(name) 是空的，导入取消，原存档未动。") }
        guard size <= 2 << 30 else { return Outcome(ok: false, message: "存档文件 \(name) 太大了，不像存档，导入取消。") }
        let live = Saves.liveSave(titleID)
        var kept: Saves.Snapshot?
        if fm.fileExists(atPath: live.path),
           ((try? fm.contentsOfDirectory(atPath: live.path)) ?? []).isEmpty == false {
            guard let s = Saves.snapshot(titleID: titleID, origin: .avantImport, label: "avant-import") else {
                return Outcome(ok: false, message: "原存档备份失败，导入已取消，原存档未动。")
            }
            kept = s
        }
        do {
            try fm.createDirectory(at: live, withIntermediateDirectories: true)
            let tmp = live.appendingPathComponent(".import-\(UUID().uuidString)")
            try fm.copyItem(at: source, to: tmp)
            let dest = live.appendingPathComponent(name)
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: dest)
            }
        } catch {
            return Outcome(ok: false, message: "存档文件 \(name) 导入失败：\(error.localizedDescription)。" + (kept != nil ? "原存档已自动备份，可在存档区还原。" : ""))
        }
        RunJournal.app("JKSV : import fichier \(name) dans \(gameName) (\(size) octets)")
        let backup = kept.map { "原存档已自动备份（\(Saves.humanStamp.string(from: $0.date))），" } ?? ""
        return Outcome(ok: true, message: "存档文件 \(name) 已导入到 \(gameName)，\(backup)重启游戏生效。")
    }
}

import Foundation
import SwiftUI
import UIKit

/// Late import on an exported tvOS player: save / cheats / DLC / prod.keys / cover, after the game is already
/// installed on the TV. The phone scans the QR code, picks the kind and the file, and the upload lands
/// through the same dropzone server as RomFS.img. Everything applies at the next game launch (the game
/// is not running while this page is up); nothing already installed is touched beyond the imported kind:
/// a save import snapshots the current save first, a cheat import turns the imported sections on, a DLC
/// import only adds/replaces its own aoc/<index>.img.
@MainActor
final class TVLateImportModel: ObservableObject {
    enum Phase: Equatable {
        case waiting
        case receiving
        case installing
        case done(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .waiting
    @Published private(set) var received: Int64 = 0
    @Published private(set) var total: Int64 = 0
    @Published private(set) var urlString: String?

    private let game: GameEntry
    private var server: TVRomfsDropzoneServer?
    private var viewActive = false
    private var localIP: String?

    private static var stagingURL: URL { Engine.documents.appendingPathComponent("late-import.tmp") }

    init(game: GameEntry) { self.game = game }

    var busy: Bool { phase == .receiving || phase == .installing }
    var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }

    var statusText: String {
        switch phase {
        case .waiting: return "等待手机发送文件…"
        case .receiving: return "正在接收…"
        case .installing: return "正在导入…"
        case .done(let text): return text
        case .failed(let text): return text
        }
    }

    private var statusPhaseWord: String {
        switch phase {
        case .waiting: return "waiting"
        case .receiving: return "receiving"
        case .installing: return "verifying"
        case .done: return "done"
        case .failed: return "failed"
        }
    }

    func start() {
        viewActive = true
        guard server == nil else { return }
        guard let ip = TVRomfsImportModel.localIPAddress() else {
            phase = .failed("没有网络地址：确认电视已连接 Wi-Fi 或网线。")
            return
        }
        localIP = ip
        var config = TVRomfsDropzoneServer.Config()
        config.extensions = ["zip", "txt", "nsp", "xci", "nsz", "xcz", "keys", "jpg", "jpeg", "png", "webp", "heic", "heif"]
        config.title = "导入存档 / 金手指 / DLC / 封面"
        config.blurb = "先选类型，再选文件。导入完成后重启游戏即生效（封面返回主页即显示）。存档选 .zip、或单个存档文件（如 MUD64.8，不用先压缩）；金手指选 .zip 或 <build id>.txt；DLC 选 .nsp/.xci；prod.keys 选 prod.keys；封面选 .jpg/.png 图片，建议高清宽图。"
        config.button = "选择文件"
        config.kindOptions = [
            ("save", "存档（.zip 或单个存档文件）"),
            ("cheat", "金手指（.zip 或 .txt）"),
            ("dlc", "DLC（.nsp / .xci）"),
            ("keys", "prod.keys"),
            ("cover", "封面（.jpg / .png 图片）"),
        ]
        config.refusedText = "存档可选任意存档文件或 .zip；其它类型只接受 .txt / .nsp / .xci / .nsz / .xcz / prod.keys / .jpg / .png 封面图片。"
        let server = TVRomfsDropzoneServer(stagingFile: Self.stagingURL, config: config)
        server.acceptCheck = { [weak self] size in
            guard let self else { return nil }
            if self.busy { return "另一个导入正在进行。" }
            let free = Engine.freeBytes
            if free >= 0, free < size + GameImport.margin { return "空间不足" }
            return nil
        }
        server.onListening = { [weak self] port in
            guard let self, self.viewActive, let ip = self.localIP else { return }
            self.urlString = "http://\(ip):\(port)/"
        }
        server.onWaiting = { [weak self] text in
            guard let self, self.viewActive, self.phase == .waiting else { return }
            self.phase = .failed(text)
        }
        server.onStartFailure = { [weak self] text in
            guard let self, self.viewActive else { return }
            self.phase = .failed("发送服务启动失败：\(text)")
        }
        server.onUploadBegan = { [weak self] total in
            guard let self, self.viewActive else { return }
            self.total = total
            self.received = 0
            self.phase = .receiving
        }
        server.onUploadProgress = { [weak self] received, total in
            guard let self, self.viewActive, self.phase == .receiving else { return }
            self.received = received
            self.total = total
        }
        server.onUploadFinished = { [weak self] file, filename, kind in
            guard let self, self.viewActive else { return }
            self.install(file: file, filename: filename, kind: kind)
        }
        server.onUploadFailed = { [weak self] text in
            guard let self, self.viewActive else { return }
            self.phase = .failed(text)
        }
        server.onUploadRejected = { [weak self] text in
            guard let self, self.viewActive else { return }
            self.phase = .failed(text)
        }
        server.statusProvider = { [weak self] in
            guard let self else { return (phase: "waiting", detail: "") }
            return (phase: self.statusPhaseWord, detail: self.statusText)
        }
        self.server = server
        server.start()
    }

    func stop() {
        viewActive = false
        server?.stop()
        server = nil
        urlString = nil
        if phase != .installing {
            try? FileManager.default.removeItem(at: Self.stagingURL)
            if phase == .receiving { phase = .waiting }
        }
    }

    private func install(file: URL, filename: String, kind: String) {
        phase = .installing
        let game = self.game
        Task.detached(priority: .userInitiated) {
            let result = await Self.land(file: file, filename: filename, kind: kind, game: game)
            try? FileManager.default.removeItem(at: file)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.phase = result.ok ? .done(result.message) : .failed(result.message)
            }
        }
    }

    /// Blocking landing, off the main thread except the JKSV swap (MainActor by design).
    private nonisolated static func land(file: URL, filename: String, kind: String, game: GameEntry) async -> (ok: Bool, message: String) {
        let fm = FileManager.default
        let ext = (filename as NSString).pathExtension.lowercased()
        switch kind {
        case "save":
            // a .zip, or one raw save file (0.3.42): keep the real name, a raw
            // file lands in the save under it, not under the staging name
            let named = file.deletingLastPathComponent().appendingPathComponent(filename)
            try? fm.removeItem(at: named)
            guard (try? fm.copyItem(at: file, to: named)) != nil else {
                return (false, "存档文件暂存失败。")
            }
            defer { try? fm.removeItem(at: named) }
            // the game's folder must exist for the swap; creating it touches nothing else
            try? fm.createDirectory(at: Engine.gameDir(game.id), withIntermediateDirectories: true)
            let outcome = await MainActor.run {
                JKSV.importBackup(from: named, titleID: game.id, gameName: game.name)
            }
            return outcome.ok
                ? (true, "存档已导入，重启游戏生效。原存档已自动备份。")
                : (false, outcome.message)
        case "cheat":
            if ext == "txt" {
                // a lone <build id>.txt: stage it as <mod>/cheats/<file> so the importer recognises it
                let stage = Engine.documents.appendingPathComponent(".late-cheat-\(UUID().uuidString)", isDirectory: true)
                let cheats = stage.appendingPathComponent("cheats", isDirectory: true)
                defer { try? fm.removeItem(at: stage) }
                do {
                    try fm.createDirectory(at: cheats, withIntermediateDirectories: true)
                    try fm.copyItem(at: file, to: cheats.appendingPathComponent(filename))
                } catch {
                    return (false, error.localizedDescription)
                }
                return cheatResult(Mods.importFrom(path: stage.path, titleId: game.id))
            }
            guard ext == "zip" else { return (false, "金手指请选 .zip 或 <build id>.txt。") }
            // the importer names a loose mod after the zip: keep the real name, not "late-import"
            let named = file.deletingLastPathComponent().appendingPathComponent(filename)
            try? fm.removeItem(at: named)
            guard (try? fm.copyItem(at: file, to: named)) != nil else {
                return cheatResult(Mods.importFrom(path: file.path, titleId: game.id))
            }
            defer { try? fm.removeItem(at: named) }
            return cheatResult(Mods.importFrom(path: named.path, titleId: game.id))
        case "dlc":
            guard ["nsp", "xci", "nsz", "xcz"].contains(ext) else { return (false, "DLC 请选 .nsp / .xci 文件。") }
            let named = file.deletingLastPathComponent().appendingPathComponent(filename)
            try? fm.removeItem(at: named)
            guard (try? fm.copyItem(at: file, to: named)) != nil else {
                return (false, "DLC 文件暂存失败。")
            }
            defer { try? fm.removeItem(at: named) }
            let r = DLCStore.importLate(file: named, for: game.id)
            if let error = r.error { return (false, error) }
            return (true, "DLC 已导入（\(r.count) 个），重启游戏生效。")
        case "keys":
            guard filename.lowercased() == "prod.keys" else { return (false, "请选择 prod.keys 文件。") }
            let dest = Engine.documents.appendingPathComponent("prod.keys")
            do {
                try? fm.removeItem(at: dest)
                try fm.copyItem(at: file, to: dest)
                return (true, "prod.keys 已导入，现在可以导入 DLC。")
            } catch {
                return (false, error.localizedDescription)
            }
        case "cover":
            guard ["jpg", "jpeg", "png", "webp", "heic", "heif"].contains(ext) else {
                return (false, "封面请选 .jpg / .png 图片。")
            }
            guard let data = try? Data(contentsOf: file), !data.isEmpty else {
                return (false, "封面文件读不到。")
            }
            guard data.count <= 64 * 1024 * 1024 else { return (false, "封面图片太大了（上限 64 MB）。") }
            return CoverUpload.write(data, titleID: game.id)
                ? (true, "封面已更新，返回游戏主页即显示。电视桌面图标 / TopShelf 是安装包里的图片，运行时改不了；要换它需在手机换封面后重新导出、覆盖安装（存档和 RomFS 保留）。")
                : (false, "这张图片读不出来，换一张 .jpg / .png 试试。")
        default:
            return (false, "未知导入类型：\(kind)")
        }
    }

    private nonisolated static func cheatResult(_ r: Result<Mods.Report, Mods.ImportError>) -> (ok: Bool, message: String) {
        switch r {
        case .success(let report):
            let notes = report.notes.isEmpty ? "" : "（\(report.notes.joined(separator: "；"))）"
            return (true, "金手指已导入并开启（\(report.mods.joined(separator: ", "))），重启游戏生效。\(notes)")
        case .failure(let error):
            return (false, error.message)
        }
    }
}

struct TVLateImportView: View {
    let game: GameEntry
    let onClose: () -> Void

    @StateObject private var model: TVLateImportModel
    @State private var qrImage: UIImage?
    @FocusState private var closeFocused: Bool

    init(game: GameEntry, onClose: @escaping () -> Void) {
        self.game = game
        self.onClose = onClose
        _model = StateObject(wrappedValue: TVLateImportModel(game: game))
    }

    var body: some View {
        ZStack {
            Theme.ambient
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: game.name)
                            .font(Theme.display(40))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        Text(verbatim: "导入存档 / 金手指 / DLC / 封面")
                            .font(Theme.body(22, .semibold))
                            .foregroundStyle(Theme.text)
                        Text(verbatim: "手机扫码，先选类型再选文件。导入一次，重启游戏即生效；不影响已安装的游戏和其它内容。")
                            .font(Theme.body(18))
                            .foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Theme.card(
                        VStack(alignment: .leading, spacing: 16) {
                            if let url = model.urlString, let qr = qrImage {
                                Image(uiImage: qr)
                                    .interpolation(.none)
                                    .resizable()
                                    .frame(width: 260, height: 260)
                                    .padding(12)
                                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white))
                                Text(verbatim: url)
                                    .font(Theme.body(20, .medium))
                                    .foregroundStyle(Theme.accent)
                            }
                            HStack(spacing: 12) {
                                if model.busy { ProgressView() }
                                Text(verbatim: model.statusText)
                                    .font(Theme.body(20, .medium))
                                    .foregroundStyle(Theme.text)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if model.phase == .receiving, model.total > 0 {
                                ProgressBar(value: model.fraction, height: 8)
                                Text(verbatim: "\(byteText(model.received)) / \(byteText(model.total))")
                                    .font(Theme.body(16))
                                    .foregroundStyle(Theme.muted)
                            }
                            Button { onClose() } label: {
                                Text(verbatim: "返回")
                                    .font(Theme.body(20, .semibold))
                                    .padding(.horizontal, 26)
                                    .padding(.vertical, 12)
                            }
                            .tvPlayerButtonStyle(cornerRadius: 999)
                            .focused($closeFocused)
                        }
                    )
                }
                .padding(48)
                .frame(maxWidth: 1200, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .onAppear {
            model.start()
            closeFocused = true
        }
        .onDisappear { model.stop() }
        .onChange(of: model.urlString) { _, newURL in
            qrImage = newURL.flatMap { TVRomfsQRCode.image(for: $0, size: 260) }
        }
    }
}

/// Writing a user-chosen cover, shared by the phone cover chooser, the installed
/// player's saves panel and the TV QR import: aspect preserved, longest side
/// capped at 2560, JPEG 0.92, `games/<id>/cover.jpg`. The library and the
/// exported player's home both prefer `cover.jpg`, so it shows at once there;
/// the tvOS home-screen icon / Top Shelf live in the signed bundle
/// (Assets.car) and only change on a re-export + overwrite install.
enum CoverUpload {
    @discardableResult
    static func write(_ data: Data, titleID: String) -> Bool {
        guard !titleID.isEmpty, let img = UIImage(data: data),
              img.size.width > 0, img.size.height > 0 else { return false }
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
        let longest = max(img.size.width, img.size.height)
        let scale = longest > 2560 ? 2560 / longest : 1
        let size = CGSize(width: max(1, (img.size.width * scale).rounded()),
                          height: max(1, (img.size.height * scale).rounded()))
        let out = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            img.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let jpeg = out.jpegData(compressionQuality: 0.92) else { return false }
        return CoverLibrary.add(jpeg, titleID: titleID)
    }
}

/// The cover library (`games/<id>/covers/*.jpg`): every uploaded cover is kept,
/// `cover.jpg` is the one in use and `.current` names it. Switching copies the
/// chosen file over `cover.jpg` (the library and the player home read that, so
/// it shows at once); deleting the one in use falls back to the newest left,
/// or to the package icon when the library empties. A pre-library `cover.jpg`
/// is adopted into the library on first listing, never lost.
enum CoverLibrary {
    static func dir(_ titleID: String) -> URL {
        Engine.gameDir(titleID).appendingPathComponent("covers", isDirectory: true)
    }
    private static func currentFile(_ titleID: String) -> URL { dir(titleID).appendingPathComponent(".current") }

    static func list(_ titleID: String) -> [URL] {
        let fm = FileManager.default
        let d = dir(titleID)
        var files = ((try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension.lowercased() == "jpg" }
        if files.isEmpty {
            let legacy = Engine.gameDir(titleID).appendingPathComponent("cover.jpg")
            if let data = fm.contents(atPath: legacy.path), !data.isEmpty, UIImage(data: data) != nil {
                let adopted = d.appendingPathComponent("cover-adopted.jpg")
                try? fm.createDirectory(at: d, withIntermediateDirectories: true)
                if (try? data.write(to: adopted, options: .atomic)) != nil {
                    try? adopted.lastPathComponent.write(to: currentFile(titleID), atomically: true, encoding: .utf8)
                    files = [adopted]
                }
            }
        }
        return files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
    }

    static func currentName(_ titleID: String) -> String? {
        if let name = try? String(contentsOf: currentFile(titleID), encoding: .utf8),
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // no marker yet: infer from cover.jpg's bytes
        guard let cover = FileManager.default.contents(atPath: Engine.gameDir(titleID).appendingPathComponent("cover.jpg").path)
        else { return nil }
        return list(titleID).first { FileManager.default.contents(atPath: $0.path) == cover }?.lastPathComponent
    }

    @discardableResult
    static func add(_ jpeg: Data, titleID: String) -> Bool {
        let fm = FileManager.default
        let d = dir(titleID)
        do {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
            _ = list(titleID)   // adopt a pre-library cover before adding, so it stays switchable
            let name = "cover-\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(8)).jpg"
            try jpeg.write(to: d.appendingPathComponent(name), options: .atomic)
            return select(d.appendingPathComponent(name), titleID: titleID)
        } catch { return false }
    }

    @discardableResult
    static func select(_ file: URL, titleID: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: file.path), !data.isEmpty else { return false }
        do {
            try FileManager.default.createDirectory(at: Engine.gameDir(titleID), withIntermediateDirectories: true)
            try data.write(to: Engine.gameDir(titleID).appendingPathComponent("cover.jpg"), options: .atomic)
            try? file.lastPathComponent.write(to: currentFile(titleID), atomically: true, encoding: .utf8)
            return true
        } catch { return false }
    }

    static func delete(_ file: URL, titleID: String) {
        let wasCurrent = currentName(titleID) == file.lastPathComponent
        try? FileManager.default.removeItem(at: file)
        guard wasCurrent else { return }
        if let next = list(titleID).first {
            select(next, titleID: titleID)
        } else {
            try? FileManager.default.removeItem(at: Engine.gameDir(titleID).appendingPathComponent("cover.jpg"))
            try? FileManager.default.removeItem(at: currentFile(titleID))
        }
    }
}

/// Thumbnails of the cover library: tap switches the cover in use at once,
/// long-press deletes. Used in the phone saves card and the player's saves
/// panel alike; `onChange` lets the host refresh its cover/feedback.
struct CoverLibraryStrip: View {
    let titleID: String
    var onChange: () -> Void = {}
    @State private var tick = 0

    var body: some View {
        let files = CoverLibrary.list(titleID)
        let current = CoverLibrary.currentName(titleID)
        return Group {
            if !files.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: "封面库（\(files.count) 张，点按更换，长按删除）")
                        .font(Theme.body(TVLayout.size(13, tv: 23), .semibold))
                        .foregroundStyle(Theme.muted)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: TVLayout.size(12, tv: 24)) {
                            ForEach(files, id: \.path) { file in
                                let isCurrent = file.lastPathComponent == current
                                Button {
                                    if CoverLibrary.select(file, titleID: titleID) {
                                        tick += 1
                                        onChange()
                                    }
                                } label: {
                                    ZStack(alignment: .topTrailing) {
                                        if let data = FileManager.default.contents(atPath: file.path),
                                           let img = UIImage(data: data) {
                                            Image(uiImage: img)
                                                .resizable()
                                                .scaledToFill()
                                                .frame(width: TVLayout.size(128, tv: 220), height: TVLayout.size(72, tv: 124))
                                                .clipped()
                                        } else {
                                            Color.gray.frame(width: TVLayout.size(128, tv: 220), height: TVLayout.size(72, tv: 124))
                                        }
                                        if isCurrent {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(.white, Theme.accent)
                                                .padding(6)
                                        }
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: TVLayout.size(10, tv: 16), style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: TVLayout.size(10, tv: 16), style: .continuous)
                                        .strokeBorder(isCurrent ? Theme.accent : Theme.line, lineWidth: isCurrent ? 3 : 1))
                                }
                                .tvPlayerButtonStyle(cornerRadius: TVLayout.size(10, tv: 16))
                                .contextMenu {
                                    Button(role: .destructive) {
                                        CoverLibrary.delete(file, titleID: titleID)
                                        tick += 1
                                        onChange()
                                    } label: {
                                        Label("删除这张封面", systemImage: "trash")
                                    }
                                }
                                .accessibilityLabel(isCurrent ? "当前封面，长按删除" : "封面，点按更换，长按删除")
                            }
                        }
                        .padding(.vertical, TVLayout.size(6, tv: 16))
                        .padding(.horizontal, TVLayout.size(2, tv: 8))
                    }
                }
                .id(tick)
            }
        }
    }
}

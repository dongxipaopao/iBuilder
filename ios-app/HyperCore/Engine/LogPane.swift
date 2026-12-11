import SwiftUI
import UIKit

/// A log panel: monospaced, selectable, copyable in one tap, shareable as a file.
///
/// Two sources: the lines a run streams live (in memory) and the files the chain appends to on
/// disk. Both go through the same view so "Copier" always does the same thing.
struct LogPane: View {
    enum Source: Equatable {
        case text(String)
        case file(String)   // a name in Documents/

        var url: URL? {
            switch self {
            case .text: nil
            case .file(let name): Engine.documents.appendingPathComponent(name)
            }
        }
    }

    let title: Text
    let source: Source
    var maxLines = 400
    @State private var copied = false

    init(title: Text, source: Source, maxLines: Int = 400) { self.title = title; self.source = source; self.maxLines = maxLines }
    /// A literal title is a localization key: « Dernière partie ».  A file name is NOT: `LogPane(title: Text(verbatim: "gameapp.chain.log"), ...)`.
    init(title: LocalizedStringKey, source: Source, maxLines: Int = 400) { self.init(title: Text(title), source: source, maxLines: maxLines) }

    private var text: String {
        switch source {
        case .text(let t):
            return t
        case .file(let name):
            let url = Engine.documents.appendingPathComponent(name)
            guard let h = try? FileHandle(forReadingFrom: url) else { return "" }
            defer { try? h.close() }
            // The chain's logs are append-only and can be megabytes: read only the tail via seek.
            let cap: UInt64 = 96 * 1024
            let size = (try? h.seekToEnd()) ?? 0
            let from = size > cap ? size - cap : 0
            try? h.seek(toOffset: from)
            let slice = (try? h.readToEnd()) ?? Data()
            let s = String(decoding: slice, as: UTF8.self)
            return from == 0 ? s : "…\n" + s
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                title.font(.hyper(13, .semibold)).foregroundStyle(Theme.text)
                Spacer()
                if !DeviceCompat.isTV {
                Button {
                    UIPasteboard.general.string = LogRedactor.redact(tail(text))   // what is pasted elsewhere is scrubbed, as a shared zip is
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                } label: {
                    Label(copied ? "Copié" : "Copier", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.hyper(11, .semibold))
                        .foregroundStyle(copied ? Theme.ok : Theme.muted)
                }
                .buttonStyle(.plain)
                if case .file(let name) = source, let url = source.url, FileManager.default.fileExists(atPath: url.path) {
                    // the log's tail, scrubbed (LogRedactor), not the raw file
                    Button {
                        if let copy = DiagnosticLogs.scrubbedCopy(of: name) { TopPresenter.share([copy]) }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Partager"))
                }
                }
            }

            ScrollView {
                (text.isEmpty ? Text("vide") : Text(verbatim: tail(text)))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(text.isEmpty ? Theme.dim : Theme.muted)
                    .tvSafeTextSelectionEnabled()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(maxHeight: 220)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.28)))
        }
    }

    private func tail(_ s: String) -> String {
        let all = s.split(separator: "\n", omittingEmptySubsequences: false)
        guard all.count > maxLines else { return s }
        return all.suffix(maxLines).joined(separator: "\n")
    }
}

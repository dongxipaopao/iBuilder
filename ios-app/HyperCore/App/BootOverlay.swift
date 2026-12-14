import SwiftUI

/// « Préparation du jeu »: what the player sees while the host prepares the game before its first picture
/// (iBuilderRust `GameAppBootOverlay.cs`, patch 0055).
///
/// The host compiles the game's shader libraries and pipelines from its seed lists BEFORE the first frame (a cold
/// Metal cache: 50 s for 1 359 lines on a phone that never ran the game, several minutes for the 5 000 lines of
/// Mario Kart 8 Deluxe in a freshly installed app, device logs of 2026-11-19), and a black screen with « 0 fps »
/// looks like a hang.  So a panel says what is going on: the time since the game view came up, the number of shader
/// libraries compiled so far (the host's line `shader libraries from source: N compiled on this device`, logged
/// every 500) and how far the pipelines are (`pipeline prepare: X of N lines done after …`, and the closing
/// `pipeline prepare: N lines (…) in … s`): « X / N pipelines préparés » with a bar. Without such a line (the log has
/// none yet, or the game has no seed list) there is no bar and no number: the panel never invents a progress.
/// The line `pipeline prepare: head X of Y lines done` is the first part of the list on its own (its Y is not the
/// whole list's N): it is not shown as progress.
///
/// It goes away at the first picture (the host's `[bootprof] ... present #1:` line in `gameapp.guest.log`), or
/// after 30 minutes.  It takes no touch (a tap still reaches the game view and its controls), except when the run ended WITHOUT booting (`fail`): the spinner is gone, the
/// card says why in plain words and has a button to leave (device log of 2026-11-30: a stale config made every launch fail while the panel kept saying « démarrage »).
/// Nor does it imply that shaders are compiling before the log has said so: with no `pipeline prepare` / `shader libraries` line it says « démarrage », and after
/// `quietAfter` seconds without such a line it says that nothing points to a preparation.
@MainActor
final class BootProgress: ObservableObject {
    @Published private(set) var seconds = 0
    @Published private(set) var compiled = 0
    @Published private(set) var lines = 0
    /// pipelines prepared so far, of `lines`; both 0 until a `pipeline prepare: X of N lines` line was read
    @Published private(set) var prepared = 0
    @Published private(set) var visible = true
    /// the guest log has said something about the shader libraries or the pipelines (`shader libraries from source`, `pipeline prepare`): only then is the host known to be preparing them
    @Published private(set) var sawPreparation = false
    /// why the run ended without a game, in plain French; nil while the boot is under way
    @Published private(set) var failure: String?

    /// Seconds without a preparation line after which the panel stops saying « démarrage » only.
    static let quietAfter = 20

    private var timer: Timer?
    private var presented = false
    private let started = Date()
    private var offset: UInt64 = 0
    private let logURL: URL

    /// A scripted run: `-bootOverlayDemo` keeps the panel (and fakes a few counters) so a screenshot can show it without a game.
    private let demo = ProcessInfo.processInfo.arguments.contains("-bootOverlayDemo")

    init(logURL: URL = RunJournal.guestLog) {
        self.logURL = logURL
        offset = (try? FileManager.default.attributesOfItem(atPath: logURL.path)[.size] as? UInt64) ?? 0
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        tick()
    }

    func stop() { timer?.invalidate(); timer = nil }

    /// The chain's run ended without a game on screen: no spinner, no timer, the reason shown.
    func fail(_ reason: String) {
        guard !presented else { return }   // a picture was shown: this is not a boot that failed
        stop()
        failure = reason
        withAnimation(.easeOut(duration: 0.2)) { visible = true }
    }

    private func tick() {
        seconds = Int(Date().timeIntervalSince(started))
        if demo {
            compiled = min(2400, seconds * 37)
            lines = 5012
            prepared = min(lines, seconds * 41)
            return
        }
        let first = scan()
        if first { presented = true; LaunchBreadcrumb.markPlay("home") }
        if first || seconds > 1800 { hide() }
    }

    private func hide() {
        stop()
        withAnimation(.easeOut(duration: 0.3)) { visible = false }
    }

    /// The new guest-log lines since the last tick; true once the first picture was presented.
    private func scan() -> Bool {
        guard let h = try? FileHandle(forReadingFrom: logURL) else { return false }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        if size < offset { offset = 0 }                                    // the log was started again
        if size - offset > 2 << 20 { offset = size - (2 << 20) }          // never read more than 2 MB at once
        try? h.seek(toOffset: offset)
        let data = (try? h.readToEnd()) ?? Data()
        guard !data.isEmpty else { return false }
        // Only advance `offset` through the last complete line (`\n`) so a line split across ticks
        // (including `present #1:` or `pipeline prepare:`) is never missed.
        let chunk: Data
        if let lastNewline = data.lastIndex(of: 0x0A) {
            let end = data.index(after: lastNewline)
            offset += UInt64(data.distance(from: data.startIndex, to: end))
            chunk = data[..<end]
        } else if data.count >= (2 << 20) {
            offset += UInt64(data.count)
            chunk = data
        } else {
            return false
        }
        let text = String(decoding: chunk, as: UTF8.self)
        if text.contains("pipeline prepare") || text.contains("shader libraries") { sawPreparation = true }
        if let r = Self.compiledRegex {
            for m in r.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let g = Range(m.range(at: 1), in: text), let n = Int(text[g]) { compiled = max(compiled, n) }
            }
        }
        if let p = Self.pipelineProgress(in: text) {
            // the list does not shrink: a line from an earlier pass (the log was started again) cannot take the bar back
            if p.total != lines { prepared = 0 }
            lines = p.total
            prepared = max(prepared, min(p.done, p.total))
        }
        return text.contains("present #1:") || text.contains("present #1 ")
    }

    private static let compiledRegex = try? NSRegularExpression(pattern: #"shader libraries from source: (\d+) compiled"#)
    private static let progressRegex = try? NSRegularExpression(pattern: #"pipeline prepare: (\d+) of (\d+) lines"#)
    private static let finishedRegex = try? NSRegularExpression(pattern: #"pipeline prepare: (\d+) lines \("#)

    /// The last pipeline progress in `text`: `pipeline prepare: X of N lines done after …` gives (X, N), the closing `pipeline prepare: N lines (…) in … s` gives (N, N). `head X of Y lines done` has
    /// no `pipeline prepare: <digit>` and is not matched. nil when the text has neither.
    static func pipelineProgress(in text: String) -> (done: Int, total: Int)? {
        var best: (at: Int, done: Int, total: Int)?
        let whole = NSRange(text.startIndex..., in: text)
        func int(_ m: NSTextCheckingResult, _ i: Int) -> Int? { Range(m.range(at: i), in: text).flatMap { Int(text[$0]) } }
        for m in progressRegex?.matches(in: text, range: whole) ?? [] {
            if let x = int(m, 1), let n = int(m, 2), n > 0, m.range.location >= (best?.at ?? 0) { best = (m.range.location, x, n) }
        }
        for m in finishedRegex?.matches(in: text, range: whole) ?? [] {
            if let n = int(m, 1), n > 0, m.range.location >= (best?.at ?? 0) { best = (m.range.location, n, n) }
        }
        return best.map { ($0.done, $0.total) }
    }

    var title: String {
        if failure != nil { return String(localized: "Le jeu n'a pas démarré") }
        return String(localized: "Préparation du jeu  \(seconds / 60):\(String(format: "%02d", seconds % 60))")
    }

    var detail: String {
        if let failure { return failure }
        // whole sentences, full stop included: the punctuation is the translator's (a Chinese full stop is not a Latin one)
        if compiled > 0 { return String(localized: "\(compiled) bibliothèques compilées pour l'instant.") }
        if sawPreparation || seconds < Self.quietAfter { return String(localized: "démarrage.") }
        return String(localized: "Le jeu démarre, mais rien n'indique encore une préparation de shaders.")
    }

    /// The pipelines' progress, only once the log has said it.
    var pipelineFraction: Double? { lines > 0 ? min(1, Double(prepared) / Double(lines)) : nil }
    var pipelineLine: String? { lines > 0 ? String(localized: "\(grouped(prepared)) / \(grouped(lines)) pipelines préparés") : nil }

    /// The first-launch explanation, only once the log has shown the host preparing shaders: before that it would be a guess.
    var showsNote: Bool { failure == nil && (sawPreparation || compiled > 0 || lines > 0) }

    var note: String {
        String(localized: "Premier lancement de ce jeu sur cet \(DeviceCompat.deviceWord) : il compile ses shaders une seule fois. Les lancements suivants prennent quelques secondes.")
    }
}

struct BootOverlay: View {
    /// The picture is on an external display: this screen is the controller, its « sur la TV » cover is in the middle, the panel goes below it.
    var onDisplay = false
    /// Resuming a game that never stopped: it already presented thousands of
    /// frames, so the « first picture » line this panel waits for will never
    /// come again -- no panel at all (Everwarder 0.3.26 resume stuck on it).
    var resuming = false
    /// The chain's run ended without booting (nil while it is under way): the reason, in plain French.
    var failure: String?
    /// The card's button leaves the player: only the full-screen cover closes, the app is not quit.
    @Environment(\.dismiss) private var dismiss
    @StateObject private var progress = BootProgress()

    var body: some View {
        Group {
            if progress.visible, !resuming {
                VStack(spacing: TVLayout.size(8, tv: 20)) {
                    if progress.failure == nil {
                        ProgressView().progressViewStyle(.circular).tint(.white).scaleEffect(TVLayout.size(1, tv: 2.2))
                    } else {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: TVLayout.size(26, tv: 56))).foregroundStyle(.yellow)
                    }
                    Text(progress.title).font(Theme.display(TVLayout.size(17, tv: 44), .bold)).foregroundStyle(.white)
                        .monospacedDigit()
                    if let stage = LaunchBreadcrumb.currentStage {
                        Text(verbatim: "stage: \(stage)").font(.system(size: TVLayout.size(12, tv: 26), design: .monospaced)).foregroundStyle(Color.white.opacity(0.7))
                    }
                    Text(progress.detail).font(Theme.body(TVLayout.size(13, tv: 30))).foregroundStyle(Color.white.opacity(0.85))
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    if let f = progress.pipelineFraction, let line = progress.pipelineLine {
                        ProgressView(value: f).progressViewStyle(.linear).tint(.white).padding(.horizontal, 8)
                        Text(verbatim: line).font(Theme.body(TVLayout.size(13, tv: 30), .semibold)).monospacedDigit().foregroundStyle(Color.white.opacity(0.85))
                    }
                    if progress.showsNote {
                        Text(progress.note).font(Theme.body(TVLayout.size(13, tv: 28))).foregroundStyle(Color.white.opacity(0.85))
                            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    }
                    if progress.failure != nil {
                        Button { dismiss() } label: {
                            Text("Fermer").font(Theme.body(TVLayout.size(15, tv: 30), .semibold)).padding(.horizontal, TVLayout.size(22, tv: 44)).padding(.vertical, TVLayout.size(8, tv: 16))
                        }
                        .buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
                        .accessibilityIdentifier("boot-overlay-leave")
                    }
                }
                .padding(TVLayout.size(16, tv: 44))
                .frame(maxWidth: TVLayout.size(380, tv: 980))
                .background(RoundedRectangle(cornerRadius: TVLayout.size(16, tv: 32), style: .continuous).fill(Color.black.opacity(0.72)))
                .padding(24)
                .transition(.opacity)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("boot-overlay")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: onDisplay ? .bottom : .center)
        .allowsHitTesting(progress.failure != nil)
        .onAppear { progress.start(); if let failure { progress.fail(failure) } }
        .onChange(of: failure) { _, reason in if let reason { progress.fail(reason) } }
        .onDisappear { progress.stop() }
    }
}

import SwiftUI
import UIKit
import Metal

/// Can this device run the games the app builds?
///
/// The engine host is linked for iOS 26 (`minos 26.0`) and draws with Metal 4 (`MTLGPUFamilyMetal4`: A14 and
/// newer), while the app itself installs from iOS 17 (the deployment target is not changed on purpose: an older
/// iPhone can still list games, import keys and look at the settings).  So the check is made at launch, once:
///
///   * `cannotRun`  : iOS older than 26, or a GPU without the Metal 4 family.  « Build » and « Jouer » are refused
///                    with the reason (`Shelf`, the buttons), the Library shows a red banner.
///   * notes        : the device runs games, with a caveat.  No BC textures (A14 to A16: the host decodes them on
///                    the CPU, a slower texture path) and less than 6 GB of memory (heavy games are at the limit).
///
/// `-simulateCompat old|nometal4|nobc|lowram` (a launch argument) forces a verdict, for the simulator screenshots.
enum DeviceCompat {
    struct Report {
        var osVersion: String
        var osMajor: Int
        /// nil: unknown (iOS older than 26 does not have the family at all)
        var metal4: Bool?
        /// nil: unknown (no Metal device)
        var bcTextures: Bool?
        var memoryBytes: UInt64
        var gpuName: String
        var model: String
    }

    static let requiredOS = 26
    /// below this many bytes of RAM a heavy game is at the limit (a « 6 Go » iPhone reports about 5.7 GB, a « 4 Go » one 3.9 GB)
    static let lowMemoryBytes: UInt64 = 5_000_000_000

    /// « iPhone » or « iPad »: the product name in on-screen text (`String(localized: "Libre sur cet \(deviceWord)")`). Not translated:
    /// French « cet / l' / Sur mon », English « this / On My », Spanish « este / En mi » and Chinese « 我的 » fit both names.
    static var deviceWord: String {
        switch UIDevice.current.userInterfaceIdiom {
        case .pad: return "iPad"
        case .tv: return "Apple TV"
        default: return "iPhone"
        }
    }
    /// The SF Symbol of this device (`iphone` / `ipad`), beside `deviceWord`.
    static var deviceSymbol: String {
        switch UIDevice.current.userInterfaceIdiom {
        case .pad: return "ipad"
        case .tv: return "tv"
        default: return "iphone"
        }
    }
    /// Running on an Apple TV (an exported tvOS player): iOS-only APIs (the Files picker, the
    /// pasteboard, share sheets, Photos, haptics, `volumeAvailableCapacityForImportantUsage`)
    /// do not exist there. The tvOS export weak-imports them so the image loads, but a weak
    /// import binds to zero: actually CALLING one jumps to address 0 and the app vanishes to
    /// the home screen with no error. Every call site reachable in a tvOS player must check
    /// this first and take a tv-safe path instead.
    static var isTV: Bool { UIDevice.current.userInterfaceIdiom == .tv }

    static let report: Report = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        var r = Report(osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                       osMajor: v.majorVersion, metal4: nil, bcTextures: nil,
                       memoryBytes: ProcessInfo.processInfo.physicalMemory, gpuName: "inconnu", model: hardwareModel())
        if let device = MTLCreateSystemDefaultDevice() {
            r.gpuName = device.name
            r.bcTextures = device.supportsBCTextureCompression
            // MTLGPUFamilyMetal4 = 5002 (the Swift overlay of this SDK does not name it)
            if #available(iOS 26.0, *), let metal4 = MTLGPUFamily(rawValue: 5002) { r.metal4 = device.supportsFamily(metal4) }
        }
        if let s = simulated {
            // a made-up device that is fine, then the one defect asked for
            r.osMajor = 26; r.metal4 = true; r.bcTextures = true; r.memoryBytes = 8_000_000_000
            switch s {
            case "old": r.osMajor = 18; r.osVersion = "18.5 (simulé)"; r.metal4 = nil
            case "nometal4": r.metal4 = false
            case "nobc": r.bcTextures = false
            case "lowram": r.memoryBytes = 4_000_000_000
            default: break   // "ok"
            }
        }
        return r
    }()

    static let isSimulator: Bool = {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }()

    private static var simulated: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-simulateCompat"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    /// `hw.machine` (« iPhone16,2 »): what a report names the device by.
    static func hardwareModel() -> String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.machine", &buf, &size, nil, 0)
        return String(cString: buf)
    }

    // MARK: Verdict

    /// Why games cannot run here, or nil.  The first line of the Library's red banner, and what `Shelf` says when a button is pressed anyway.
    static var blockReason: String? {
        // The iOS Simulator's GPU reports no Metal 4 and no BC textures whatever the Mac is, and the project's simulator checks
        // (builds, selftests) need Build and Jouer: the simulator is never blocked; the log still says what the GPU answered.
        // `-simulateCompat ...` forces a verdict there for the screenshots.
        if isSimulator && simulated == nil { return nil }
        let r = report
        if r.osMajor < requiredOS {
            return String(localized: "Cet \(deviceWord) ne peut pas lancer les jeux : il faut iOS \(requiredOS) ou plus récent (iOS \(r.osMajor) installé).")
        }
        if r.metal4 == false {
            return String(localized: "Cet \(deviceWord) ne peut pas lancer les jeux : il faut une puce A14 ou plus récente (le GPU n'a pas Metal 4).")
        }
        return nil
    }

    static var canRun: Bool { blockReason == nil }

    /// The softer notes for a device that can run games.
    static var notes: [String] {
        if isSimulator && simulated == nil { return [] }
        let r = report
        var out: [String] = []
        if r.bcTextures == false {
            out.append(String(localized: "Cet \(deviceWord) n'a pas les textures BC (puces A14 à A16) : le moteur les décode avec le processeur, le chargement des textures est plus lent et prend plus de mémoire."))
        }
        if r.memoryBytes < lowMemoryBytes {
            let gb = Int((Double(r.memoryBytes) / 1e9).rounded())
            out.append(String(localized: "\(gb) Go de mémoire : les jeux lourds sont à la limite et iOS peut les fermer."))
        }
        return out
    }

    // MARK: Diagnostics

    static var reportText: String {
        let r = report
        func yn(_ b: Bool?) -> String { b.map { $0 ? "oui" : "non" } ?? "inconnu" }
        var lines = [
            "appareil : \(r.model) · iOS \(r.osVersion)",
            "GPU : \(r.gpuName) · Metal 4 : \(yn(r.metal4)) · textures BC : \(yn(r.bcTextures))",
            String(format: "mémoire : %.1f Go", Double(r.memoryBytes) / 1e9),
        ]
        if let why = blockReason { lines.append("VERDICT : les jeux ne peuvent PAS tourner — \(why)") }
        else { lines.append("verdict : les jeux peuvent tourner" + (notes.isEmpty ? "" : " (avec réserves)")) }
        lines.append(contentsOf: notes.map { "note : \($0)" })
        if let s = simulated { lines.append("(verdict simulé : -simulateCompat \(s))") }
        else if isSimulator { lines.append("(simulateur : le GPU du simulateur ne compte pas, ni Build ni Jouer ne sont bloqués)") }
        return lines.joined(separator: "\n")
    }

    /// Once at launch: the NSLog line, the run journal (Réglages › Journaux) and `Documents/.diag/device.txt` (Diagnostics).
    static func logOnce() {
        let text = reportText
        for line in text.split(separator: "\n") {
            NSLog("[compat] %@", String(line))
            RunJournal.app("compatibilité — \(line)")
        }
        let dir = Engine.documents.appendingPathComponent(".diag", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? (text + "\n").write(to: dir.appendingPathComponent("device.txt"), atomically: true, encoding: .utf8)
    }
}

/// The Library's banner: red when games cannot run on this device, amber (softer) for the notes.  Not a button: nothing to open.
struct CompatBanner: View {
    var body: some View {
        if let why = DeviceCompat.blockReason {
            line(why, tone: Theme.error, symbol: "xmark.octagon.fill", id: "compat-blocked",
                 detail: "Tu peux ajouter des jeux, importer tes clés et régler l'app ; « Build » et « Jouer » sont désactivés.")
        } else {
            ForEach(DeviceCompat.notes, id: \.self) { line($0, tone: Theme.warn, symbol: "exclamationmark.triangle.fill", id: "compat-note", detail: nil) }
        }
    }

    /// `text` is final text (built with `String(localized:)` in `DeviceCompat`); `detail` is a literal, so a key.
    private func line(_ text: String, tone: Color, symbol: String, id: String, detail: LocalizedStringKey?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 13, weight: .bold)).foregroundStyle(tone).padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(text).font(Theme.body(13, .medium)).foregroundStyle(tone)
                if let detail { Text(detail).font(Theme.body(12)).foregroundStyle(Theme.muted) }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tone.opacity(0.15)))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }
}

/// TV-safe forms of SwiftUI modifiers that do not exist on tvOS. The exported player is an
/// iOS-built binary: the tvOS retarget weak-imports every system symbol, so a missing modifier
/// binds to zero and evaluating it jumps to address 0 (flash to the TV home screen, no error).
/// On a TV these return the content untouched; on iOS they apply exactly as before.
extension View {
    @ViewBuilder func tvSafeStatusBarHidden() -> some View {
        if DeviceCompat.isTV { self } else { self.statusBarHidden() }
    }
    @ViewBuilder func tvSafeNavigationBarTitleDisplayModeInline() -> some View {
        if DeviceCompat.isTV { self } else { self.navigationBarTitleDisplayMode(.inline) }
    }
    /// `.persistentSystemOverlays` (the Home-indicator overlay) has no tvOS form: the symbol
    /// weak-imports to zero in a tvOS export and evaluating it in a body jumps to address 0 —
    /// the player cover died on tap before any boot code ran. On a TV the view is returned as-is.
    @ViewBuilder func tvSafePersistentSystemOverlaysHidden() -> some View {
        if DeviceCompat.isTV { self } else { self.persistentSystemOverlays(.hidden) }
    }
    @ViewBuilder func tvSafeTextSelectionEnabled() -> some View {
        if DeviceCompat.isTV { self } else { self.textSelection(.enabled) }
    }
}

/// TV layout for the exported player. The player screens were laid out for a phone: a 520 pt
/// column and `.sheet` panels, which tvOS presents as a narrow card floating in the middle of
/// the television. On a TV the same screens run full-bleed landscape: panels are full-screen
/// covers, content is capped at a television width with generous margins, type and targets are
/// sized for viewing distance, and focus is drawn by our own button style (the tvOS `.plain`
/// style pads the focused label with a light plate, which reads as a white frame on the dark
/// player ground). Every value branches on `DeviceCompat.isTV`, so iOS layout is unchanged.
enum TVLayout {
    static var isTV: Bool { DeviceCompat.isTV }
    /// Content cap: phone column on iOS, television width on tvOS.
    static var contentWidth: CGFloat { isTV ? 1500 : 520 }
    static var panelWidth: CGFloat { isTV ? 1500 : .infinity }
    static var horizontalInset: CGFloat { isTV ? 72 : Theme.inset }
    static var verticalInset: CGFloat { isTV ? 48 : Theme.inset }
    /// Type/target scale for viewing distance.
    static func size(_ phone: CGFloat, tv: CGFloat) -> CGFloat { isTV ? tv : phone }
}

/// Focus-visible button style for the TV player: no system plate, a white ring and a slight
/// enlargement on the focused control, so the remote's position is always obvious.
struct TVPlayerButtonStyle: ButtonStyle {
    /// The label's own corner radius, so the focus ring hugs its shape
    /// exactly (capsule buttons pass a large radius, tiles their card radius).
    var cornerRadius: CGFloat = 18
    func makeBody(configuration: Configuration) -> some View {
        TVPlayerButtonBody(configuration: configuration, cornerRadius: cornerRadius)
    }
    private struct TVPlayerButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let cornerRadius: CGFloat
        @Environment(\.isFocused) private var isFocused
        var body: some View {
            // One focus language everywhere on TV: a single 5pt white ring
            // matching the control's shape, a soft lift and a light wash.
            // No accent fill flip, no second frame -- the ring alone, always
            // the same, is what the eye tracks across screens.
            configuration.label
                .opacity(configuration.isPressed ? 0.85 : 1)
                .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.white.opacity(isFocused ? 0.10 : 0)))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.white, lineWidth: isFocused ? 5 : 0))
                .scaleEffect(isFocused ? 1.04 : 1)
                .zIndex(isFocused ? 1 : 0)
                .shadow(color: isFocused ? .black.opacity(0.55) : .clear, radius: 18, y: 8)
                .animation(.easeInOut(duration: 0.15), value: isFocused)
        }
    }
}

extension View {
    /// `.plain` on iOS exactly as before; the focus-ring style on tvOS.
    @ViewBuilder func tvPlayerButtonStyle(cornerRadius: CGFloat = 18) -> some View {
        if DeviceCompat.isTV {
            self.buttonStyle(TVPlayerButtonStyle(cornerRadius: cornerRadius)).focusEffectDisabled(true)
        } else {
            self.buttonStyle(.plain)
        }
    }

    /// A player panel: a sheet on iOS, a full-screen cover on tvOS (a tvOS sheet is the narrow
    /// phone card this layout exists to remove).
    @ViewBuilder func tvPlayerPanel<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        if DeviceCompat.isTV {
            self.fullScreenCover(item: item, onDismiss: onDismiss, content: content)
        } else {
            self.sheet(item: item, onDismiss: onDismiss, content: content)
        }
    }

    /// Panel content frame: phone padding on iOS, television margins and width cap on tvOS.
    func tvPanelContent() -> some View {
        self
            .padding(.horizontal, TVLayout.horizontalInset)
            .padding(.vertical, TVLayout.verticalInset)
            .frame(maxWidth: TVLayout.panelWidth)
            .frame(maxWidth: .infinity)
    }
}

extension View {
    /// Boolean form of `tvPlayerPanel(item:)`.
    @ViewBuilder func tvPlayerPanel<Content: View>(
        isPresented: Binding<Bool>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        if DeviceCompat.isTV {
            self.fullScreenCover(isPresented: isPresented, onDismiss: onDismiss, content: content)
        } else {
            self.sheet(isPresented: isPresented, onDismiss: onDismiss, content: content)
        }
    }

    /// Sheet detents/drag indicator on iOS; untouched on tvOS, where the panel is a full-screen
    /// cover and those modifiers have no meaning.
    @ViewBuilder func tvSafeSheetChrome() -> some View {
        if DeviceCompat.isTV {
            self
        } else {
            self.presentationDetents([.fraction(0.36), .medium]).presentationDragIndicator(.visible)
        }
    }
}

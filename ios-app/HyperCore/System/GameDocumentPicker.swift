import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// One type for every dump: `nsp`, `xci`, `nsz`, `xcz`, `ibz`, `nup`.  The picker is given this and
    /// `public.data`; `.item` is deliberately absent, it also offers folders and confuses "Open" on
    /// iOS 27.
    static let ibuilderSwitchArchive = UTType(importedAs: "dev.ibuildernx.switch-archive", conformingTo: .data)
}

/// A living record of what the picker did, shown in Réglages › Diagnostic: a picker that closes
/// without calling its delegate is exactly the failure this app has to make visible.
@MainActor
final class PickerLog: ObservableObject {
    static let shared = PickerLog()
    @Published private(set) var lines: [String] = []

    func add(_ text: String) {
        let stamp = Self.formatter.string(from: Date())
        lines.append("\(stamp) \(text)")
        if lines.count > 40 { lines.removeFirst(lines.count - 40) }
    }

    var text: String { lines.isEmpty ? "rien encore" : lines.joined(separator: "\n") }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

/// The picker, with its lifecycle logged: when the delegate is never called, the only remaining
/// question is whether the picker was ever really presented, and whether it went away.  A subclass
/// answers both (`viewDidAppear` / `viewDidDisappear`) without touching private API.
final class LoggingDocumentPicker: UIDocumentPickerViewController {
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        PickerLog.shared.add("sélecteur affiché")
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        PickerLog.shared.add("sélecteur fermé (délégué appelé ? voir les lignes ci-dessus)")
    }
}

/// `UIDocumentPickerViewController` in **open-in-place** mode (`asCopy: false`), with a delegate that
/// is retained (the picker's own is weak) and both callbacks logged.
struct GameDocumentPicker: UIViewControllerRepresentable {
    let allowsMultiple: Bool
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = LoggingDocumentPicker(
            forOpeningContentTypes: [.ibuilderSwitchArchive, .data],
            asCopy: false)          // zero copy: a 30 GB dump is never duplicated
        picker.allowsMultipleSelection = allowsMultiple
        picker.delegate = context.coordinator
        let signing = SigningInspector.current
        PickerLog.shared.add("picker ouvert · signé=\(signing.infoPlistBundleID) · entitlement=\(signing.entitledBundleID ?? "illisible")")
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            PickerLog.shared.add("didPickDocumentsAt: \(urls.map(\.lastPathComponent).joined(separator: ", "))")
            for url in urls { onPick(url) }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            PickerLog.shared.add("annulé par l'utilisateur")
            onCancel()
        }
    }
}

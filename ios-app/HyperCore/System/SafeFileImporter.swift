import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// `.fileImporter` opens the document picker IN PLACE: it asks `fileproviderd` for a sandbox extension,
/// and `fileproviderd` refuses it when the process's `application-identifier` differs from its bundle id
/// (an explicit profile such as FlareStore's). The picker then closes without calling back: importing
/// prod.keys, a .p12, a pack, a mod… silently did nothing under FlareStore.
///
/// `.safeFileImporter` is `.fileImporter` on an aligned signature, and on a misaligned one (the same test
/// `PickerPresenter` makes for the games: `SigningInspector.current`) the UIKit picker in COPY mode,
/// which needs no extension. The caller gets the copy (in the app's temporary inbox): it reads or moves
/// it at once, as it would a picked file. `startAccessingSecurityScopedResource` on a copy returns false,
/// which every caller already tolerates. A folder cannot be handed as a copy usefully (a source folder
/// needs its bookmark): folder-only pickers keep `.fileImporter`, see `copyModeOffersFolders`.
extension View {
    /// Single file, as `.fileImporter(isPresented:allowedContentTypes:onCompletion:)`.
    func safeFileImporter(isPresented: Binding<Bool>, allowedContentTypes: [UTType],
                          onCompletion: @escaping (Result<URL, Error>) -> Void) -> some View {
        modifier(SafeFileImporter(isPresented: isPresented, types: allowedContentTypes, multiple: false) { r in
            onCompletion(r.flatMap { urls in urls.first.map { .success($0) } ?? .failure(CocoaError(.userCancelled)) })
        })
    }

    /// Several files, as `.fileImporter(isPresented:allowedContentTypes:allowsMultipleSelection:onCompletion:)`.
    func safeFileImporter(isPresented: Binding<Bool>, allowedContentTypes: [UTType], allowsMultipleSelection: Bool,
                          onCompletion: @escaping (Result<[URL], Error>) -> Void) -> some View {
        modifier(SafeFileImporter(isPresented: isPresented, types: allowedContentTypes, multiple: allowsMultipleSelection,
                                  onCompletion: onCompletion))
    }
}

enum ImportMode {
    /// Copy mode is needed when the signature is misaligned (FlareStore) or a wildcard profile.
    static var copyOnly: Bool {
        let s = SigningInspector.current
        return s.hasMismatch || s.isWildcard
    }
    /// Whether a folder can be picked at all (a folder source needs an in-place bookmark).
    static var copyModeOffersFolders: Bool { !copyOnly }
}

private struct SafeFileImporter: ViewModifier {
    @Binding var isPresented: Bool
    let types: [UTType]
    let multiple: Bool
    let onCompletion: (Result<[URL], Error>) -> Void

    func body(content: Content) -> some View {
        if DeviceCompat.isTV {
            // No Files picker on tvOS, and `.fileImporter` itself does not exist there: the
            // tvOS export weak-imports it (binds to zero), so merely evaluating this modifier
            // in a player home screen crashed the app to the home screen at first frame.
            // A tvOS player imports over the network instead (`TVRomfsImport`).
            content
        } else if ImportMode.copyOnly {
            content.onChange(of: isPresented) { _, on in
                guard on else { return }
                CopyPicker.shared.present(types: types, multiple: multiple) { urls in
                    isPresented = false
                    if let urls { onCompletion(.success(urls)) } else { onCompletion(.failure(CocoaError(.userCancelled))) }
                }
            }
        } else if multiple {
            content.fileImporter(isPresented: $isPresented, allowedContentTypes: types, allowsMultipleSelection: true,
                                 onCompletion: onCompletion)
        } else {
            content.fileImporter(isPresented: $isPresented, allowedContentTypes: types) { r in
                onCompletion(r.map { [$0] })
            }
        }
    }
}

/// The UIKit picker in copy mode, presented from the top view controller (a picker inside a SwiftUI
/// sheet never reports back on a device: see `PickerPresenter`).
@MainActor
final class CopyPicker: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    static let shared = CopyPicker()
    private var done: (([URL]?) -> Void)?
    private weak var presented: UIDocumentPickerViewController?

    /// The top view controller may still be closing (a game sheet dismissed in the same tap, an alert's button): the picker then waits for it,
    /// up to `hostWaitTries` × 0.1 s, instead of failing silently (« Ajouter mise à jour ou DLC… › Depuis Fichiers » did nothing in copy mode).
    static let hostWaitTries = 15

    func present(types: [UTType], multiple: Bool, attempt: Int = 0, done: @escaping ([URL]?) -> Void) {
        if let p = presented, p.presentingViewController == nil {
            finish(nil)
        }
        guard presented == nil else {
            done(nil)
            return
        }
        if attempt < Self.hostWaitTries, let host = Self.top(), host.isBeingDismissed || host.presentingViewController?.isBeingDismissed == true {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.present(types: types, multiple: multiple, attempt: attempt + 1, done: done)
            }
            return
        }
        let fileTypes = types.filter { !$0.conforms(to: .folder) }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: fileTypes.isEmpty ? [.item] : fileTypes, asCopy: true)
        picker.delegate = self
        picker.presentationController?.delegate = self
        picker.allowsMultipleSelection = multiple
        self.done = done
        presented = picker
        PickerLog.shared.add("sélecteur en mode copie (profil décalé) · types=\(fileTypes.map(\.identifier).joined(separator: ","))")
        guard let host = Self.top(), !host.isBeingDismissed, host.presentedViewController == nil else {
            PickerLog.shared.add("aucun contrôleur pour présenter le sélecteur")
            finish(nil)
            return
        }
        host.present(picker, animated: true)
    }

    private func finish(_ urls: [URL]?) {
        let d = done
        done = nil
        presented = nil
        d?(urls)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        PickerLog.shared.add("copie reçue : \(urls.map(\.lastPathComponent).joined(separator: ", "))")
        finish(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(nil) }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { finish(nil) }

    private static func top() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var vc = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let p = vc?.presentedViewController { vc = p }
        return vc
    }
}

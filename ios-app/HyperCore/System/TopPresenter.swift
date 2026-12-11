import UIKit

/// Alerts and the share sheet presented the UIKit way, on the top-most view controller.
///
/// Several of the questions the app asks (« Reprendre le build ? », « Ce jeu ne dessinera rien », « Écarter le build partiel ? ») come from
/// code that has no SwiftUI view of its own to hang an `.alert` on (the play guard, the launch, a menu): going through the window's top
/// controller works from anywhere, over a sheet or a full-screen cover as well.
@MainActor
enum TopPresenter {
    struct Action {
        enum Kind { case normal, destructive, cancel }
        let title: String
        var kind: Kind = .normal
        var run: (() -> Void)?
    }

    private static func activeRootController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var vc = scene?.windows.first { $0.isKeyWindow }?.rootViewController ?? scene?.windows.first?.rootViewController
        while let presented = vc?.presentedViewController, !presented.isBeingDismissed { vc = presented }
        return vc
    }

    static func topViewController() -> UIViewController? {
        activeRootController()
    }

    @discardableResult
    private static func presentWhenReady(_ makeVC: @escaping (UIViewController) -> UIViewController, attempt: Int = 0) -> Bool {
        guard let host = activeRootController() else { return false }
        if let dismissing = host.presentedViewController, dismissing.isBeingDismissed {
            if let tc = dismissing.transitionCoordinator {
                tc.animate(alongsideTransition: nil) { _ in
                    DispatchQueue.main.async { _ = presentWhenReady(makeVC, attempt: attempt + 1) }
                }
                return true
            }
            if attempt < 15 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                    _ = presentWhenReady(makeVC, attempt: attempt + 1)
                }
                return true
            }
            return false
        }
        host.present(makeVC(host), animated: true)
        return true
    }

    /// Presents an alert; returns false when there is nothing to present it on (the caller then falls back to its default).
    @discardableResult
    static func alert(title: String, message: String, actions: [Action], id: String? = nil) -> Bool {
        presentWhenReady { _ in
            let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
            for action in actions {
                let style: UIAlertAction.Style = switch action.kind {
                case .normal: .default
                case .destructive: .destructive
                case .cancel: .cancel
                }
                let ua = UIAlertAction(title: action.title, style: style) { _ in action.run?() }
                a.addAction(ua)
            }
            if let id { a.view.accessibilityIdentifier = id }
            return a
        }
    }

    /// The system share sheet for files (the journal, an exported save).
    static func share(_ urls: [URL]) {
        // UIActivityViewController does not exist on tvOS (weak import binds to zero: calling it
        // vanishes the app). TV callers show the file path instead.
        guard !urls.isEmpty, !DeviceCompat.isTV else { return }
        _ = presentWhenReady { host in
            let vc = UIActivityViewController(activityItems: urls, applicationActivities: nil)
            vc.popoverPresentationController?.sourceView = host.view
            vc.popoverPresentationController?.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.midY, width: 1, height: 1)
            return vc
        }
    }
}

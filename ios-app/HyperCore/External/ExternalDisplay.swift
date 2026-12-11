import SwiftUI
import UIKit

/// A TV or monitor (USB-C DisplayPort, AirPlay) shows the game; the phone is the controller.  A port of iBuilderRust's
/// `GameAppExternal.cs` (docs/DECISIONS.md entry 91 of that repository), under the SwiftUI app.
///
/// How the picture gets there.  The engine presents into ONE CAMetalLayer (handed over by `GameLayerRegistry.attach`)
/// and reads that layer afresh for every frame (`nextDrawable` and `drawableSize` at each present; the MetalFX spatial
/// scaler of the present is rebuilt by itself when the output size it is asked for changes).  Nothing is cached, so the
/// layer need not be replaced: its view (`GameMetalView`) is moved from the player screen to a window on the external
/// display's `UIWindowScene`, and the view sizes the drawable to the pixels it has there.  No host change for the move.
///
/// What iOS decides, and what this file does about it:
///   * An external display is a `UIWindowScene` of role `windowExternalDisplayNonInteractive`.  iOS mirrors the phone on it
///     until the app has a window there (the engine's own front end says so: `front_ios.m DmTVSceneDelegate`).  The
///     « Miroir » setting therefore just makes no window; the scene stays connected and the phone is mirrored as before.
///   * The scene is offered by the Info.plist entry (iOS 26) and, on iOS 27, only to an app that registers a scene accessory
///     (`UIViewController.registerSceneAccessory` with `UISceneAccessory.externalNonInteractive`).  Neither exists in the
///     bindings the app is built with, so the accessory goes through the Objective-C runtime.  It is registered while a
///     game is on screen and only when the player wants the game on the TV: with it unregistered iOS mirrors, so a menu or
///     a game set to « Miroir » never has a scene offered at all.
///   * A display connected while the game runs, one connected before it starts and one removed again are the same code:
///     `sceneConnected` / `sceneDisconnected` move the picture, the game goes on (nothing is stopped or rebuilt).
///
/// The drawable.  The display's own pixels, up to 3840 across with MetalFX (the scaler's output is the drawable: that is its
/// job) and 1920 across without it: the engine measured a 4K drawable on AirPlay as black and the GPU going from 15 to 60 ms a
/// frame (`front_ios.m tv_attach`), and a plain stretch from 1080p costs the compositor nothing.  The cap counts the
/// PICTURE's width, so a display of another shape still gets all its pixels across the picture.
///
/// The phone.  The host's touch gamepad over the whole screen (`gameapp_pad_layout_tv`, the engine's own `DmLayout.onTV`
/// layout), the console mode goes to docked while the TV shows the picture (`gameapp_tv_attached`).  With a hardware
/// controller the engine's pad hides its controls AND its gear in that layout, so the cover « Le jeu s'affiche sur la TV »
/// with the host's in-game menu on its own button takes the screen (`GameScreenController`).
///
/// The setting: `DM_EXTERNAL_DISPLAY` = `tv` (default) or `mirror`, from Documents/env.txt, else the game's settings.tsv.
@MainActor
final class ExternalDisplay {
    static let shared = ExternalDisplay()

    /// The switch's name, the same one iBuilderRust and the host's launcher catalogue use.
    static let settingKey = "DM_EXTERNAL_DISPLAY"

    private var scene: UIWindowScene?                 // the connected external display's scene (nil: none, or the debug stand-in)
    private var window: UIWindow?                     // the picture's window, only while it is there
    private weak var owner: GameScreenController?     // the game on screen
    private var registration: AnyObject?              // iOS 27: the scene accessory's registration
    private var wantTV = false
    private var debugScene: UIWindowScene?            // -debugTV: the phone's own scene plays a display

    var onDisplay: Bool { window != nil }

    /// Re-notifies the loaded host when an external display was already attached before `dlopen`.
    func syncHostAttachment() {
        guard onDisplay else { return }
        _ = gameapp_tv_attached(1)
    }

    /// What the log says, in the run journal (Réglages › Journaux) and NSLog.
    private func log(_ text: String) {
        NSLog("[external] %@", text)
        RunJournal.app("écran externe — \(text)")
    }

    // MARK: The player's choice

    /// The switch the pipeline put in the environment (Documents/env.txt), else the game's settings.tsv, else the default (the game on the TV).
    static func playerWantsTV(gameID: String?) -> Bool {
        var value = getenv(settingKey).map { String(cString: $0) }
        if (value ?? "").isEmpty, let gameID { value = GameSettingsFile.value(gameID, settingKey) }
        return (value ?? "").lowercased() != "mirror"
    }

    private static var maxPixels: CGFloat {
        let metalFX = GameLayerRegistry.metalFXActive || (getenv("DM_PRESENT_UPSCALE").map { String(cString: $0).lowercased() == "metalfx" } ?? false)
        return metalFX ? 3840 : 1920
    }

    // MARK: The game window comes and goes

    /// The player screen is up: registers the scene offer (iOS 27) and, when a display is already connected, moves the picture to it.
    func begin(_ game: GameScreenController, wantsTV tv: Bool) {
        if DeviceCompat.isTV { owner = game; wantTV = false; return }
        owner = game
        wantTV = tv
        if !tv { log("réglé sur Miroir : l'écran du téléphone reste l'image (iOS le duplique sur un écran)"); return }
        register(game)
        if let debugScene { sceneConnected(debugScene, debug: true); return }
        if scene != nil { attach() }
    }

    /// The player screen is gone: the picture is back on the phone (nothing to move: the view goes with its controller).
    func end(_ game: GameScreenController) {
        guard owner === game else { return }
        detach(gameEnding: true)
        unregister(game)
        owner = nil
    }

    func sceneConnected(_ s: UIWindowScene, debug: Bool = false) {
        if !debug { scene = s }
        let b = s.screen.nativeBounds
        log("écran connecté (\(Int(b.width))×\(Int(b.height)) px, échelle \(String(format: "%.2g", s.screen.nativeScale)))")
        if owner != nil, wantTV { attach(s) }
    }

    func sceneDisconnected(_ s: UIWindowScene) {
        guard scene === s else { return }
        log("écran déconnecté : l'image revient sur le téléphone")
        detach(gameEnding: false)
        scene = nil
    }

    private func attach(_ target: UIWindowScene? = nil) {
        guard let target = target ?? scene, let owner, window == nil else { return }
        let tvVC = TVViewController(owner: owner)
        let w: UIWindow
        if target === debugScene {
            // stand-in for a display: a 16:9 window over the phone's top right, so one screen shows both ends of the move
            let b = target.coordinateSpace.bounds
            w = UIWindow(windowScene: target)
            w.frame = CGRect(x: b.width - 330, y: 24, width: 320, height: 180)
            w.windowLevel = .alert + 10
        } else {
            w = UIWindow(windowScene: target)
        }
        w.rootViewController = tvVC
        w.isHidden = false   // without a window iOS goes on mirroring; not key, so the phone's window keeps the keyboard
        window = w
        owner.movePictureTo(tvVC.view, maxPixels: Self.maxPixels)
        _ = gameapp_tv_attached(1)
        log("l'image du jeu est sur l'écran, le téléphone est la manette")
    }

    private func detach(gameEnding: Bool) {
        guard let w = window else { return }
        window = nil
        if !gameEnding { owner?.movePictureBack() }
        _ = gameapp_tv_attached(0)
        w.isHidden = true
        w.rootViewController = nil
    }

    // MARK: The scene offer (iOS 27's accessory)

    private func register(_ vc: UIViewController) {
        // On a TV this screen IS the display: there is no external-display scene to offer, and the
        // role constant below does not exist on tvOS (weak-imported, it binds to zero).
        if DeviceCompat.isTV { return }
        let register = NSSelectorFromString("registerSceneAccessory:")
        guard registration == nil, vc.responds(to: register), let accessoryClass = NSClassFromString("UISceneAccessory") else { return }
        let config = UISceneConfiguration(name: "ExternalDisplay", sessionRole: .windowExternalDisplayNonInteractive)
        config.delegateClass = ExternalSceneDelegate.self
        let factory = NSSelectorFromString("externalNonInteractiveSceneAccessoryWithConfiguration:")
        guard (accessoryClass as AnyObject).responds(to: factory),
              let accessory = (accessoryClass as AnyObject).perform(factory, with: config)?.takeUnretainedValue() else {
            log("la scène externe n'a pas pu être proposée (accessoire introuvable)")
            return
        }
        if let reg = vc.perform(register, with: accessory)?.takeUnretainedValue() {
            registration = reg
            log("accessoire de scène enregistré (iOS 27)")
        } else {
            log("iOS a refusé l'accessoire de scène")
        }
    }

    private func unregister(_ vc: UIViewController) {
        guard let registration else { return }
        let sel = NSSelectorFromString("unregisterSceneAccessory:")
        if vc.responds(to: sel) { _ = vc.perform(sel, with: registration) }
        self.registration = nil
    }

    // MARK: The debug stand-in (the simulator's External Displays menu needs a human)

    /// `-debugTV`: the phone's own scene plays the external display, so the whole flow (the move, the drawable's size, the
    /// controller layout, the way back) runs where no display can be attached from the command line.
    func useDebugDisplay(_ phone: UIWindowScene) { debugScene = phone }

    func debugToggle() {
        guard debugScene != nil else { return }
        if window != nil {
            log("écran déconnecté (simulation) : l'image revient sur le téléphone")
            detach(gameEnding: false)
        } else if owner != nil, let debugScene {
            sceneConnected(debugScene, debug: true)
        }
    }
}

/// The external display's root view controller: black, with the game view in it at the picture's shape.
private final class TVViewController: UIViewController {
    private weak var owner: GameScreenController?
    init(owner: GameScreenController) { self.owner = owner; super.init(nibName: nil, bundle: nil) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let v = UIView()
        v.backgroundColor = .black
        v.clipsToBounds = true
        view = v
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        owner?.layoutPictureOnDisplay(view.bounds)
    }

    override var prefersStatusBarHidden: Bool { true }
}

/// The scene delegate of the external display: it only remembers the scene.  The window is made by `ExternalDisplay.attach`
/// when a game wants the picture there; with no window iOS mirrors the phone, which is what the menus and « Miroir » want.
@objc(ExternalSceneDelegate)
final class ExternalSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let s = scene as? UIWindowScene else { return }
        Task { @MainActor in ExternalDisplay.shared.sceneConnected(s) }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        guard let s = scene as? UIWindowScene else { return }
        Task { @MainActor in ExternalDisplay.shared.sceneDisconnected(s) }
    }
}

/// The app delegate SwiftUI's `@UIApplicationDelegateAdaptor` installs: it hands the external display's scene to
/// `ExternalSceneDelegate`, and leaves the app's own scene to SwiftUI.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: connectingSceneSession.configuration.name, sessionRole: connectingSceneSession.role)
        // Never evaluate the external-display role on a TV: the constant is absent on tvOS and the
        // weak import binds to zero. This runs before the first frame, ahead of any launch gate.
        if !DeviceCompat.isTV, connectingSceneSession.role == .windowExternalDisplayNonInteractive {
            config.delegateClass = ExternalSceneDelegate.self
        }
        return config
    }
}

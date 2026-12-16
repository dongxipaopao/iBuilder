import SwiftUI
import UIKit
import MetalKit
import GameController

/// What the SwiftUI player needs to know about its UIKit screen.
@MainActor
final class GameScreenModel: ObservableObject {
    /// The host's touch gamepad is up over the game: its gear has « Quit game », the player's own tap-for-controls is off.
    @Published var padUp = false
    /// The picture is on an external display and this screen is the controller.
    @Published var onDisplay = false
}

/// The game on screen: the CAMetalLayer the engine draws into, the engine's touch gamepad over it, and the way to an
/// external display.  A port of iBuilderRust's `GameAppGameViewController` (`GameAppMain.cs`), under the SwiftUI player.
///
/// * The picture is the full screen's `GameMetalView`, as the player always had it (the engine's present, or MetalFX's A1
///   pillarbox, centres the 16:9 image inside the drawable); the pad covers the whole screen over it
///   (`DmGamepad.m`, linked into the host; `load/front_pad.m`): 2D / 3D / Tap layouts, physical controllers too, a gear
///   with the controller layout and « Quit game ».
/// * The pad lives in the host, so it can only be made once the boot has dlopen'd the framework: the screen asks every
///   half second until it has one (`gameapp_pad_create`: why 1 = not loaded yet, 2 = a host with no gamepad).
/// * An external display (TV, AirPlay, USB-C): `ExternalDisplay` moves the picture to a window there; this screen becomes the
///   controller (the pad over the whole phone, `gameapp_pad_layout_tv`) with a « sur la TV » cover when a hardware
///   controller plays or the pad is not up yet.
struct GameScreen: UIViewControllerRepresentable {
    @ObservedObject var model: GameScreenModel
    var gameID: String?
    let onQuit: () -> Void

    func makeUIViewController(context: Context) -> GameScreenController {
        // Before anything else touches audio: the layer is registered once this view is in a window, and the boot waits for
        // it, so the session is always set before the host opens its audio output (GameAudioSession.swift).
        GameAudioSession.configure()
        let vc = GameScreenController()
        vc.model = model
        vc.gameID = gameID
        vc.onQuit = onQuit
        return vc
    }

    func updateUIViewController(_ vc: GameScreenController, context: Context) {
        vc.gameID = gameID
        vc.onQuit = onQuit
    }

    static func dismantleUIViewController(_ vc: GameScreenController, coordinator: ()) { vc.teardown() }
}

// GCEventViewController, not UIViewController: on tvOS a pad's B/Menu generates a
// UIPress .menu (back) that SwiftUI uses to dismiss the player cover, and neither
// pressesBegan nor preferredSystemGestureState=.disabled stops it (0.3.28: B in
// Everwarder's tutorial still exited home). With controllerUserInteractionEnabled
// off, controller presses go to GameController only, never the responder chain /
// focus engine -- the TVPort DmRootVC pattern. Every pad button is a game button.
final class GameScreenController: GCEventViewController {
    let game: GameMetalView = GameView.makeMetalView()
    weak var model: GameScreenModel?
    var gameID: String?
    var onQuit: () -> Void = {}

    private var pad: UIView?
    private var padTimer: Timer?
    private var padRefused = false
    private var syncedTVToHost = false
    private var observers: [NSObjectProtocol] = []
    private(set) var onDisplay = false
    private var tvCover: UIView?
    private var tvMenu: UIButton?
    private var tvSub: UILabel?
    private var tvToast: UILabel?
    /// refreshes the figures under the TV cover once a second while a game runs (they are read from `PerfMeter`, which changes without any event)
    private var telemetryTimer: Timer?
    private var snapshotBusy = false
    private var painter: DebugPainter?
    private var toggleButton: UIButton?
    private var tornDown = false
    /// tells the running game that the app left or came back (GPU, sound, clock, focus): the engine's own front end does it, the host the app loads does not carry it
    private var lifecycle: GameLifecycle?

    /// The game screen on display (one game per process): the player's capture reads the game's picture from it.
    private(set) static weak var current: GameScreenController?

    /// The game's picture alone: the game view, wherever it is (on the phone, or moved to a TV's window), without the touch pad, the HUD
    /// or anything SwiftUI draws over it. Capturing the key window took the phone's screen during TV play (the pad or the cover), and the
    /// HUD and the pad with it on the phone.
    func capturePicture() -> UIImage? {
        let v = game
        guard v.window != nil, v.bounds.width > 0, v.bounds.height > 0 else { return nil }
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        var drawn = false
        let img = UIGraphicsImageRenderer(bounds: v.bounds, format: fmt).image { _ in
            drawn = v.drawHierarchy(in: v.bounds, afterScreenUpdates: false)
        }
        return drawn ? img : nil
    }

    /// The guide overlay is up over the game: the touch pad is hidden (a hidden view drops its tracked touches, none stays pressed under
    /// the overlay) and comes back as it was. Nothing else is paused.
    func setGuideUp(_ up: Bool) {
        pad?.isHidden = up
        guideUp = up
    }
    private var guideUp = false

    /// `-debugPlayer`: no game, a test picture and (with `-debugTV`) a button that plays the external display.
    static let debugPlayer = ProcessInfo.processInfo.arguments.contains("-debugPlayer")

    // MARK: Lifecycle

    override func loadView() {
        let root = UIView()
        root.backgroundColor = .black
        root.clipsToBounds = true
        game.frame = root.bounds
        root.addSubview(game)
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if DeviceCompat.isTV { controllerUserInteractionEnabled = false }
        Self.current = self
        // the game runs in this process: the library's decoded covers give their memory back to it
        CoverImageCache.removeAll()
        let nc = NotificationCenter.default
        // the gear's « Quit game » (load/front_pad.m dm_game_menu posts it)
        observers.append(nc.addObserver(forName: Notification.Name("GameAppQuitRequested"), object: nil, queue: .main) { [weak self] _ in self?.askToQuit() })
        // a new picture shape (front_picture_shape)
        observers.append(nc.addObserver(forName: Notification.Name("DmFrontPictureShape"), object: nil, queue: .main) { [weak self] _ in
            self?.view.setNeedsLayout(); self?.tvView?.setNeedsLayout()
        })
        // a hardware controller coming or going changes what the phone shows while the picture is on a TV
        observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in self?.updateTvCover() })
        observers.append(nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in self?.updateTvCover() })
        // the system may reset the audio session after an interruption: set again when the app becomes active
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in GameAudioSession.configure() })
        observers.append(nc.addObserver(forName: .hyperCoreCounterModeChanged, object: nil, queue: .main) { [weak self] _ in self?.hideNativeFpsLabel() })
        observers.append(nc.addObserver(forName: .coolBoostStateChanged, object: nil, queue: .main) { [weak self] note in
            guard let self, let info = note.userInfo else { return }
            if let fpsCap = info["fpsCap"] as? Int {
                self.game.preferredFramesPerSecond = fpsCap
            }
            if let padAlpha = info["padAlpha"] as? CGFloat {
                UIView.animate(withDuration: 0.35) {
                    self.pad?.alpha = padAlpha
                }
            }
        })
        if Self.debugPlayer { startDebug() } else { lifecycle = GameLifecycle() }
    }

    override var canBecomeFirstResponder: Bool { true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if DeviceCompat.isTV { controllerUserInteractionEnabled = false }
        becomeFirstResponder()   // Siri Remote presses land here, not on SwiftUI focus
        if Self.debugPlayer, ProcessInfo.processInfo.arguments.contains("-debugTV"), let phone = view.window?.windowScene {
            ExternalDisplay.shared.useDebugDisplay(phone)   // the phone's own scene plays the external display
        }
        ExternalDisplay.shared.begin(self, wantsTV: ExternalDisplay.playerWantsTV(gameID: gameID))
        lifecycle?.gameShown()
        tryMakePad()
        if pad == nil, !padRefused, padTimer == nil {
            padTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tryMakePad() }
        }
    }

    func teardown() {
        if DeviceCompat.isTV { controllerUserInteractionEnabled = true }
        guard !tornDown else { return }
        tornDown = true
        if Self.current === self { Self.current = nil }
        lifecycle?.stop(); lifecycle = nil
        ExternalDisplay.shared.end(self)
        padTimer?.invalidate(); padTimer = nil
        stopTVControllers()
        telemetryTimer?.invalidate(); telemetryTimer = nil
        painter?.stop(); painter = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        model?.padUp = false
        model?.onDisplay = false
    }

    deinit { padTimer?.invalidate(); telemetryTimer?.invalidate() }

    // MARK: The touch gamepad

    private func tryMakePad() {
        // On a TV the host pad view must NOT be created: the framework is an iOS build
        // (platform-patched for tvOS), so DmGamepad's init runs its iOS path -- touch
        // haptics (UIImpactFeedbackGenerator) and friends -- and dies on tvOS with
        // NSInvalidArgumentException (insert nil into an array) inside
        // -[DmGamepad initWithFrame:] (Everwarder 0.3.25: Play crashed instantly;
        // 0.3.23 never created it on TV and entered the game). Physical controllers
        // are wired here instead (startTVControllers -> dm_pad_set_player, the same
        // host entry DmGamepad would have used); the Siri Remote is mapped in
        // pressesBegan. The timer keeps asking until the boot has dlopen'd the
        // framework and the input symbols resolve.
        if DeviceCompat.isTV {
            if startTVControllers() { padTimer?.invalidate(); padTimer = nil }
            return
        }
        if onDisplay, !syncedTVToHost,
           "dm_front_set_layer".withCString({ ibuilder_host_symbol($0) }) != nil {
            ExternalDisplay.shared.syncHostAttachment()
            syncedTVToHost = true
        }
        if pad != nil || padRefused { padTimer?.invalidate(); padTimer = nil; return }
        if onDisplay { updateTvCover() }   // the menu button needs the host, which the boot loads a moment after the window
        let b = view.bounds
        var why: Int32 = 0
        guard let raw = gameapp_pad_create(Double(b.width), Double(b.height), &why) else {
            if why == 2 {
                if onDisplay, !syncedTVToHost {
                    ExternalDisplay.shared.syncHostAttachment()
                    syncedTVToHost = true
                }
                padRefused = true; padTimer?.invalidate(); padTimer = nil; RunJournal.app("manette tactile : cet hôte n'en a pas")
            }
            return   // 1: the boot has not dlopen'd the framework yet; the timer asks again
        }
        if onDisplay, !syncedTVToHost {
            ExternalDisplay.shared.syncHostAttachment()
            syncedTVToHost = true
        }
        padTimer?.invalidate(); padTimer = nil
        let pad = Unmanaged<UIView>.fromOpaque(raw).takeRetainedValue()
        self.pad = pad
        pad.isHidden = guideUp
        if game.superview == view {
            view.insertSubview(pad, aboveSubview: game)
        } else {
            view.insertSubview(pad, at: 0)
        }   // the picture may be on a TV
        if let toggleButton { view.bringSubviewToFront(toggleButton) }
        model?.padUp = true
        hideNativeFpsLabel()
        updateTvCover()
        view.setNeedsLayout()
    }

    /// SwiftUI's Overlay C renders the unified `Off | FPS | HUD` counter, so hide the host's legacy UILabel("fps") subview.
    private func hideNativeFpsLabel() {
        pad?.subviews.first { $0.accessibilityIdentifier == "fps" }?.isHidden = true
    }

    // MARK: Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let b = view.bounds
        if onDisplay {
            // the picture is on the display: the pad takes the whole phone screen (load/front_tv.m, the engine's onTV layout)
            if let pad { _ = gameapp_pad_layout_tv(Unmanaged.passUnretained(pad).toOpaque(), Double(b.width), Double(b.height)) }
            tvCover?.frame = b
            return
        }
        // fill done by the app when the engine lacks dm_front_set_picture_fit: a 16:9 layer covering the screen, its edges cropped
        // (the engine centres its 16:9 picture in whatever drawable it gets); otherwise the full screen, as before
        view.clipsToBounds = true
        game.frame = PictureFitFallback.frame(in: b, fill: InGameLiveBridge.appDoesPictureFill(gameID: gameID))
        if let pad {
            let i = view.safeAreaInsets
            var rect = [Double](repeating: 0, count: 4)
            // the host lays its controls out for this window and the safe area; the picture's rectangle it answers is not used
            // here: the engine's present (or MetalFX's A1 pillarbox) already centres the 16:9 image inside the full-screen drawable
            if gameapp_pad_layout(Unmanaged.passUnretained(pad).toOpaque(), Double(b.width), Double(b.height),
                                  Double(i.top), Double(i.left), Double(i.bottom), Double(i.right), &rect) != 0, pad.frame.isEmpty {
                pad.frame = b
            }
            hideNativeFpsLabel()
        }
        if let toggleButton { toggleButton.frame = CGRect(x: 16 + view.safeAreaInsets.left, y: b.height - 60 - view.safeAreaInsets.bottom, width: 170, height: 36) }
    }

    // MARK: The picture on an external display (External/ExternalDisplay.swift)

    private var tvView: UIView? { onDisplay ? game.superview : nil }

    /// The picture's view goes to the display's window; this screen becomes the controller.
    func movePictureTo(_ host: UIView, maxPixels: CGFloat) {
        onDisplay = true
        model?.onDisplay = true
        game.maxPixelWidth = maxPixels
        game.removeFromSuperview()
        host.addSubview(game)
        host.setNeedsLayout()
        updateTvCover()
        view.setNeedsLayout()
    }

    /// The display is gone: the picture returns under the pad.
    func movePictureBack() {
        guard onDisplay else { return }
        onDisplay = false
        syncedTVToHost = false
        model?.onDisplay = false
        game.maxPixelWidth = 0
        game.removeFromSuperview()
        view.insertSubview(game, at: 0)
        tvCover?.removeFromSuperview()
        if let scale = view.window?.screen.scale { game.layer.contentsScale = scale }
        view.setNeedsLayout()
    }

    /// The picture's rectangle in the display's window: the engine's own layout for its size (the picture's shape, « Remplie »
    /// included), or 16:9 fitted before the host is loaded.
    func layoutPictureOnDisplay(_ b: CGRect) {
        var rect = [Double](repeating: 0, count: 4)
        if gameapp_pad_layout(nil, Double(b.width), Double(b.height), 0, 0, 0, 0, &rect) != 0, rect[2] > 0, rect[3] > 0 {
            game.frame = CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3])
            return
        }
        let w = min(b.width, b.height * 16 / 9), h = w * 9 / 16
        game.frame = CGRect(x: (b.width - w) / 2, y: (b.height - h) / 2, width: w, height: h)
    }

    private static func hardwareController() -> Bool {
        GCController.controllers().contains { $0.extendedGamepad != nil }
    }

    /// « Le jeu s'affiche sur la TV » over the pad while a hardware controller plays (the engine's pad hides its controls AND its
    /// gear then, in this layout) or before the pad exists; the button on it is the host's own in-game menu.
    private func updateTvCover() {
        let show = onDisplay && (Self.hardwareController() || pad == nil)
        guard show else {
            tvCover?.removeFromSuperview()
            telemetryTimer?.invalidate(); telemetryTimer = nil
            return
        }
        if tvCover == nil { makeTvCover() }
        refreshTvTelemetry()
        if telemetryTimer == nil {
            telemetryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refreshTvTelemetry() }
        }
        if tvMenu?.menu == nil, let raw = gameapp_game_menu() {   // nil until the host is loaded: asked again at the next update
            tvMenu?.menu = Unmanaged<UIMenu>.fromOpaque(raw).takeRetainedValue()
        }
        tvMenu?.isHidden = tvMenu?.menu == nil
        tvCover?.frame = view.bounds
        if let cover = tvCover, cover.superview !== view { view.addSubview(cover) }
        if let toggleButton { view.bringSubviewToFront(toggleButton) }
    }

    /// The line under « Le jeu s'affiche sur la TV »: what the pad is doing and, once the meter has frames, its figures.
    private func refreshTvTelemetry() {
        let base = pad == nil ? String(localized: "Le jeu démarre.") : String(localized: "Ta manette est branchée. L'engrenage ouvre le menu du jeu.")
        let perf = PerfMeter.shared
        tvSub?.text = perf.count > 0 ? "\(base)\n\(perf.hudLine)" : base
    }

    /// A short message at the bottom of the cover (the snapshot's answer), gone after a few seconds.
    private func showTvToast(_ text: String, ok: Bool) {
        guard let cover = tvCover else { return }
        tvToast?.removeFromSuperview()
        let label = UILabel()
        label.text = "  \(text)  "
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textColor = ok ? UIColor(red: 0.435, green: 0.78, blue: 0.51, alpha: 1) : UIColor(red: 0.925, green: 0.42, blue: 0.4, alpha: 1)
        label.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        label.layer.cornerRadius = 14
        label.layer.masksToBounds = true
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        cover.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: cover.centerXAnchor),
            label.bottomAnchor.constraint(equalTo: cover.safeAreaLayoutGuide.bottomAnchor, constant: -24),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: cover.leadingAnchor, constant: 24),
        ])
        tvToast = label
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak label] in
            guard let label, self?.tvToast === label else { return }
            label.removeFromSuperview()
            self?.tvToast = nil
        }
    }

    /// « Snapshot » during a game: a clone of the live save made off the main thread (`LiveSaveCopy`), with thumbnail, and its answer on the cover.
    private func takeSnapshot() {
        guard let gid = gameID, !gid.isEmpty, !snapshotBusy else { return }
        snapshotBusy = true
        let thumbData = capturePicture().flatMap { LiveSaveCopy.encodeThumbnail($0) }
        Task.detached(priority: .utility) { [weak self] in
            let r = LiveSaveCopy.snapshot(titleID: gid, thumbnailJPEG: thumbData)
            await self?.snapshotDone(r.message, ok: r.ok)
        }
    }

    @MainActor private func snapshotDone(_ message: String, ok: Bool) {
        snapshotBusy = false
        showTvToast(message, ok: ok)
    }

    private func makeTvCover() {
        let cover = UIView()
        cover.backgroundColor = UIColor(red: 0.055, green: 0.055, blue: 0.07, alpha: 1)   // Theme.ground
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.accessibilityIdentifier = "tv-cover"
        let icon = UIImageView(image: UIImage(systemName: "tv"))
        icon.tintColor = UIColor.white.withAlphaComponent(0.55)
        icon.contentMode = .scaleAspectFit
        let title = UILabel()
        title.text = String(localized: "Le jeu s'affiche sur la TV")
        title.textColor = UIColor(red: 0.945, green: 0.925, blue: 0.89, alpha: 1)   // Theme.text
        title.font = .boldSystemFont(ofSize: 24)
        title.textAlignment = .center
        title.numberOfLines = 0
        let sub = UILabel()
        sub.textColor = UIColor.white.withAlphaComponent(0.62)
        sub.font = .systemFont(ofSize: 15)
        sub.textAlignment = .center
        sub.numberOfLines = 0
        let stack = UIStackView(arrangedSubviews: [icon, title, sub])
        stack.axis = .vertical
        stack.spacing = 10
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        cover.addSubview(stack)
        let menu = UIButton(type: .system)
        menu.setImage(UIImage(systemName: "gearshape.fill"), for: .normal)
        menu.tintColor = .white
        menu.backgroundColor = UIColor.white.withAlphaComponent(0.14)
        menu.layer.cornerRadius = 22
        menu.showsMenuAsPrimaryAction = true
        menu.accessibilityIdentifier = "tv-menu"
        menu.accessibilityLabel = String(localized: "Menu du jeu")
        menu.translatesAutoresizingMaskIntoConstraints = false
        cover.addSubview(menu)
        var snapConfig = UIButton.Configuration.plain()
        snapConfig.title = String(localized: "Copier la sauvegarde")
        snapConfig.baseForegroundColor = .white
        snapConfig.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
        snapConfig.background.backgroundColor = UIColor.white.withAlphaComponent(0.14)
        snapConfig.background.cornerRadius = 16
        snapConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var a = attrs
            a.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
            return a
        }
        let snapBtn = UIButton(configuration: snapConfig)
        snapBtn.accessibilityIdentifier = "tv-snapshot"
        snapBtn.translatesAutoresizingMaskIntoConstraints = false
        snapBtn.addAction(UIAction { [weak self] _ in self?.takeSnapshot() }, for: .touchUpInside)
        cover.addSubview(snapBtn)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: cover.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: cover.centerYAnchor, constant: -70),   // above the boot panel, which sits low while the picture is on the TV
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: cover.leadingAnchor, constant: 24),
            icon.heightAnchor.constraint(equalToConstant: 56),
            menu.topAnchor.constraint(equalTo: cover.safeAreaLayoutGuide.topAnchor, constant: 12),
            menu.centerXAnchor.constraint(equalTo: cover.centerXAnchor),
            menu.widthAnchor.constraint(equalToConstant: 44),
            menu.heightAnchor.constraint(equalToConstant: 44),
            snapBtn.topAnchor.constraint(equalTo: cover.safeAreaLayoutGuide.topAnchor, constant: 16),
            snapBtn.trailingAnchor.constraint(equalTo: cover.safeAreaLayoutGuide.trailingAnchor, constant: -16),
        ])
        tvCover = cover; tvMenu = menu; tvSub = sub
    }

    // MARK: Physical controllers (tvOS)

    /// Controllers wired by `startTVControllers`, by player slot (0 = player 1).
    /// Each is a player of its own, as DmGamepad does on iOS (dm_pad_set_player +
    /// dm_pad_players); face buttons map by position, a Nintendo pad by its labels
    /// (the host's pad_apple.h rule). L3+R3 together asks to quit.
    private var tvControllers: [Int: GCController] = [:]
    private var tvQuitCombo = false
    private var tvPadTimer: Timer?
    private var tvStickLogged = false
    private var tvControllersSeen = -1

    /// Wire every connected controller; false while the framework is not loaded yet
    /// (the pad timer retries). Safe to call again: already-wired pads keep slots.
    @discardableResult
    private func startTVControllers() -> Bool {
        guard "dm_pad_set_player".withCString({ ibuilder_host_symbol($0) }) != nil else { return false }
        let nc = NotificationCenter.default
        if !tvControllerObservers {
            tvControllerObservers = true
            observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in self?.syncTVControllers() })
            observers.append(nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in self?.syncTVControllers() })
        }
        syncTVControllers()
        // Poll as well as listen: valueChangedHandler alone left the sticks
        // dead on the TV (buttons arrived, analog axes never did -- Everwarder
        // 0.3.26, dpad worked, stick right did nothing). Reading the pad state
        // every frame guarantees the analog axes reach dm_pad_set_player.
        if tvPadTimer == nil {
            var tick = 0
            tvPadTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                guard let self else { return }
                tick += 1
                // Re-sync once a second: a controller whose connect notification
                // was missed (or whose extendedGamepad appeared late) must still
                // get wired -- unwired, its B button reads as the remote's Menu
                // and its sticks do nothing (Everwarder 0.3.26).
                if tick % 60 == 0 {
                    self.syncTVControllers()
                    if !self.isFirstResponder { self.becomeFirstResponder() }
                }
                for (slot, c) in self.tvControllers {
                    if let g = c.extendedGamepad { self.readTVPad(slot, g) }
                }
            }
        }
        return true
    }
    private var tvControllerObservers = false

    private func syncTVControllers() {
        let all = GCController.controllers()
        if all.count != tvControllersSeen {
            tvControllersSeen = all.count
            RunJournal.app("manettes TV vues : \(all.count) [\(all.map { "\($0.productCategory) ext=\($0.extendedGamepad != nil)" }.joined(separator: ", "))]")
        }
        let now = all.filter { $0.extendedGamepad != nil }
        // free slots of pads that went away, nothing stays pressed
        for (slot, c) in tvControllers where !now.contains(where: { $0 === c }) {
            c.extendedGamepad?.valueChangedHandler = nil
            detachTVMotion(slot, c)
            tvControllers[slot] = nil
            sendTVPad(slot, 0, 0, 0, 0, 0)
        }
        for c in now where !tvControllers.values.contains(where: { $0 === c }) {
            guard let slot = (0..<8).first(where: { tvControllers[$0] == nil }) else { break }
            tvControllers[slot] = c
            // Every pad button is a game button, none is a tvOS button: the
            // system must not intercept any of them. tvOS treats B/Menu as
            // the back gesture (the press reaches SwiftUI as Menu and
            // dismisses the player cover before pressesBegan can claim it --
            // Everwarder tutorial: B to skip exited home instead) and
            // Home/Share as system gestures, so claim the whole pad.
            for button in c.physicalInputProfile.buttons.values {
                button.preferredSystemGestureState = .disabled
            }
            RunJournal.app("manette TV : \(c.vendorName ?? c.productCategory) joueur \(slot + 1)")
            attachTVMotion(slot, c)
            c.extendedGamepad?.valueChangedHandler = { [weak self] g, _ in self?.readTVPad(slot, g) }
            if let g = c.extendedGamepad { readTVPad(slot, g) }
        }
        // DualSense/DualShock sensors switch off while backgrounded and stay
        // off: re-arm attached pads on every resync (once a second).
        for c in tvControllers.values {
            if let mo = c.motion, mo.valueChangedHandler != nil, mo.sensorsRequireManualActivation {
                mo.sensorsActive = true
            }
        }
        sendTVPlayers()
    }

    // MARK: Controller motion (tvOS)

    /// The host pad view is never created on a TV (see tryMakePad), so the
    /// host's own dm_motion_attach never runs there and a gyro pad (PS,
    /// Switch Pro) drove nothing. Mirror motion_apple.h here: switch the
    /// sensors on and feed dm_motion_set per player slot; a pad without a
    /// gyro (Xbox) does nothing. iOS keeps the host's own attach.
    private func attachTVMotion(_ slot: Int, _ c: GCController) {
        sendTVMotionClear(slot)   // a new pad on the slot: its stream starts again
        guard let mo = c.motion, mo.hasRotationRate else { return }
        if mo.sensorsRequireManualActivation { mo.sensorsActive = true }
        RunJournal.app("manette TV : mouvement (gyro) joueur \(slot + 1)")
        var live = false
        var first: GCRotationRate?
        mo.valueChangedHandler = { [weak self] m in
            guard let self else { return }
            // Same liveness heuristic as the host: publish only once a raw
            // rotation component differs from the first report.
            if !live {
                guard let f = first else { first = m.rotationRate; return }
                if m.rotationRate.x == f.x, m.rotationRate.y == f.y, m.rotationRate.z == f.z { return }
                live = true
            }
            var acc: [Float]
            if m.hasGravityAndUserAcceleration {
                acc = [Float(m.gravity.x + m.userAcceleration.x),
                       Float(m.gravity.y + m.userAcceleration.y),
                       Float(m.gravity.z + m.userAcceleration.z)]
            } else {
                acc = [Float(m.acceleration.x), Float(m.acceleration.y), Float(m.acceleration.z)]
            }
            let rot: [Float] = [Float(m.rotationRate.x), Float(m.rotationRate.y), Float(m.rotationRate.z)]
            self.sendTVMotion(slot, acc, rot)
        }
    }

    private func detachTVMotion(_ slot: Int, _ c: GCController) {
        if let mo = c.motion {
            mo.valueChangedHandler = nil
            if mo.sensorsRequireManualActivation { mo.sensorsActive = false }
        }
        sendTVMotionClear(slot)
    }

    private func sendTVMotion(_ slot: Int, _ acc: [Float], _ rot: [Float]) {
        typealias Fn = @convention(c) (Int32, UnsafePointer<Float>, UnsafePointer<Float>) -> Void
        guard let raw = "dm_motion_set".withCString({ ibuilder_host_symbol($0) }) else { return }
        acc.withUnsafeBufferPointer { a in
            rot.withUnsafeBufferPointer { r in
                guard let ab = a.baseAddress, let rb = r.baseAddress else { return }
                unsafeBitCast(raw, to: Fn.self)(Int32(slot), ab, rb)
            }
        }
    }

    private func sendTVMotionClear(_ slot: Int) {
        typealias Fn = @convention(c) (Int32) -> Void
        guard let raw = "dm_motion_clear".withCString({ ibuilder_host_symbol($0) }) else { return }
        unsafeBitCast(raw, to: Fn.self)(Int32(slot))
    }

    private func stopTVControllers() {
        tvPadTimer?.invalidate(); tvPadTimer = nil
        for (slot, c) in tvControllers {
            c.extendedGamepad?.valueChangedHandler = nil
            detachTVMotion(slot, c)
            sendTVPad(slot, 0, 0, 0, 0, 0)
        }
        tvControllers.removeAll()
        sendTVPlayers()
    }

    private func readTVPad(_ slot: Int, _ g: GCExtendedGamepad) {
        // DM_BTN bits: A0 B1 X2 Y3 L3=4 R3=5 L6 R7 ZL8 ZR9 Plus10 Minus11 Left12 Up13 Right14 Down15
        var m: UInt64 = 0
        let labelled = g.controller?.productCategory == "Switch Pro Controller"
            || (g.controller?.productCategory.contains("Joy-Con") ?? false)
        // GameController names most pads by position (A bottom, B right, X left, Y top);
        // a Nintendo pad by label (A right, B bottom, X top, Y left = Switch layout).
        if labelled {
            if g.buttonA.isPressed { m |= 1 << 0 }
            if g.buttonB.isPressed { m |= 1 << 1 }
            if g.buttonX.isPressed { m |= 1 << 2 }
            if g.buttonY.isPressed { m |= 1 << 3 }
        } else {
            if g.buttonB.isPressed { m |= 1 << 0 }   // right = A
            if g.buttonA.isPressed { m |= 1 << 1 }   // bottom = B
            if g.buttonY.isPressed { m |= 1 << 2 }   // top = X
            if g.buttonX.isPressed { m |= 1 << 3 }   // left = Y
        }
        if g.leftThumbstickButton?.isPressed == true { m |= 1 << 4 }
        if g.rightThumbstickButton?.isPressed == true { m |= 1 << 5 }
        if g.leftShoulder.isPressed { m |= 1 << 6 }
        if g.rightShoulder.isPressed { m |= 1 << 7 }
        if g.leftTrigger.isPressed { m |= 1 << 8 }
        if g.rightTrigger.isPressed { m |= 1 << 9 }
        if g.buttonMenu.isPressed { m |= 1 << 10 }
        if g.buttonOptions?.isPressed == true { m |= 1 << 11 }
        if g.dpad.left.isPressed { m |= 1 << 12 }
        if g.dpad.up.isPressed { m |= 1 << 13 }
        if g.dpad.right.isPressed { m |= 1 << 14 }
        if g.dpad.down.isPressed { m |= 1 << 15 }
        // Radial deadzone, rescaled so full tilt still reaches full scale.
        func stick(_ x: Float, _ y: Float) -> (Int32, Int32) {
            let mag = hypotf(x, y)
            guard mag > 0.08 else { return (0, 0) }
            let s = min(1, (mag - 0.08) / 0.92) / mag
            return (Int32(max(-1, min(1, x * s)) * 32767), Int32(max(-1, min(1, y * s)) * 32767))
        }
        let l = stick(g.leftThumbstick.xAxis.value, g.leftThumbstick.yAxis.value)
        let r = stick(g.rightThumbstick.xAxis.value, g.rightThumbstick.yAxis.value)
        if !tvStickLogged, l.0 != 0 || l.1 != 0 || r.0 != 0 || r.1 != 0 {
            tvStickLogged = true
            RunJournal.app("manette TV : axes analogiques reçus (lx=\(l.0) ly=\(l.1) rx=\(r.0) ry=\(r.1))")
        }
        sendTVPad(slot, m, l.0, l.1, r.0, r.1)
        let combo = m & (1 << 4) != 0 && m & (1 << 5) != 0
        if combo, !tvQuitCombo { askToQuit() }
        tvQuitCombo = combo
    }

    private func sendTVPad(_ slot: Int, _ buttons: UInt64, _ lx: Int32, _ ly: Int32, _ rx: Int32, _ ry: Int32) {
        typealias Fn = @convention(c) (Int32, UInt64, Int32, Int32, Int32, Int32) -> Void
        guard let raw = "dm_pad_set_player".withCString({ ibuilder_host_symbol($0) }) else { return }
        unsafeBitCast(raw, to: Fn.self)(Int32(slot), buttons, lx, ly, rx, ry)
    }

    private func sendTVPlayers() {
        typealias Fn = @convention(c) (UInt32) -> Void
        guard let raw = "dm_pad_players".withCString({ ibuilder_host_symbol($0) }) else { return }
        var mask: UInt32 = 0
        for slot in tvControllers.keys { mask |= 1 << UInt32(slot) }
        unsafeBitCast(raw, to: Fn.self)(mask)
    }

    // MARK: Siri Remote (tvOS)

    /// Remote buttons held right now, as DM_BTN bits (dm_input.h: A0 B1 X2 Y3 ... Plus10
    /// Minus11 Left12 Up13 Right14 Down15), fed through the host's dm_input_set -- the
    /// keyboard/touch path, ORed with any physical controller by the host.
    private var remoteBits: UInt64 = 0

    private func sendRemote() {
        typealias Fn = @convention(c) (UInt64, Int32, Int32, Int32, Int32) -> Void
        guard let raw = "dm_input_set".withCString({ ibuilder_host_symbol($0) }) else { return }
        let lx: Int32 = remoteBits & (1 << 12) != 0 ? -32767 : remoteBits & (1 << 14) != 0 ? 32767 : 0
        let ly: Int32 = remoteBits & (1 << 13) != 0 ? 32767 : remoteBits & (1 << 15) != 0 ? -32767 : 0
        unsafeBitCast(raw, to: Fn.self)(remoteBits, lx, ly, 0, 0)
    }

    private static func remoteBit(_ type: UIPress.PressType) -> UInt64? {
        switch type {
        case .select: return 1 << 0        // A
        case .playPause: return 1 << 10    // Plus
        case .leftArrow: return 1 << 12
        case .upArrow: return 1 << 13
        case .rightArrow: return 1 << 14
        case .downArrow: return 1 << 15
        default: return nil
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if press.type == .menu {
                handled = true
                // A pad's B/Menu also arrives as a Menu press on tvOS: those are
                // game buttons, never back/exit (quitting is L3+R3), and the
                // cover's bounce-back guard covers a stray dismiss. The Siri
                // Remote's back button is the intentional way home: tell the
                // player root so it stays on « 继续游戏 » with the engine alive
                // instead of bouncing straight back into the game, and do not
                // ask to quit. Told apart by the pad itself: if an extended
                // gamepad's B or Menu is physically down, this press is the
                // pad's; the remote has no extended gamepad.
                let padButtonDown = GCController.controllers()
                    .compactMap { $0.extendedGamepad }
                    .contains { $0.buttonB.isPressed || $0.buttonMenu.isPressed }
                if DeviceCompat.isTV, !padButtonDown {
                    NotificationCenter.default.post(name: Notification.Name("GameAppRemoteBackToHome"), object: nil)
                }
            } else if let bit = Self.remoteBit(press.type) {
                remoteBits |= bit; handled = true
            }
        }
        if handled { sendRemote() } else { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if press.type == .menu { handled = true }
            else if let bit = Self.remoteBit(press.type) { remoteBits &= ~bit; handled = true }
        }
        if handled { sendRemote() } else { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        remoteBits = 0; sendRemote()
        super.pressesCancelled(presses, with: event)
    }

    // MARK: Quit

    private func askToQuit() {
        guard presentedViewController == nil else { return }
        if DeviceCompat.isTV { controllerUserInteractionEnabled = true }   // let the pad/remote walk the alert
        let alert = UIAlertController(title: Engine.quitAlertTitle, message: Engine.quitAlertMessage, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Quitter"), style: .destructive) { [weak self] _ in self?.onQuit() })
        alert.addAction(UIAlertAction(title: String(localized: "Continuer à jouer"), style: .cancel) { [weak self] _ in
            guard let self else { return }
            if DeviceCompat.isTV { self.controllerUserInteractionEnabled = false }
            self.becomeFirstResponder()
        })
        present(alert, animated: true)
    }

    // MARK: Debug stand-in (no game)

    private func startDebug() {
        painter = DebugPainter(layer: game.layer as! CAMetalLayer)
        painter?.start()
        if ProcessInfo.processInfo.arguments.contains("-debugTV") {
            let b = UIButton(type: .system)
            b.setTitle("debug : basculer la TV", for: .normal)
            b.backgroundColor = UIColor.white.withAlphaComponent(0.85)
            b.layer.cornerRadius = 10
            b.accessibilityIdentifier = "debug-toggle-tv"
            b.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                ExternalDisplay.shared.debugToggle()
                if let b = self.toggleButton { self.view.bringSubviewToFront(b) }
            }, for: .touchUpInside)
            view.addSubview(b)
            toggleButton = b
        }
    }

    var drawableInfoForDebug: String {
        let l = game.layer as? CAMetalLayer
        let s = l?.drawableSize ?? .zero
        let screen = game.window?.screen.bounds.size ?? .zero
        return "drawable \(Int(s.width))x\(Int(s.height)) contentsScale \(l?.contentsScale ?? 0) sur \(Int(screen.width))x\(Int(screen.height)) pt · image sur l'écran externe : \(onDisplay)"
    }
}

/// The game window's test picture when there is no game: the layer cleared to a colour that moves with time, so a frozen
/// present shows, and the drawable's size written to `Documents/debug-external.log` once a second.
@MainActor
private final class DebugPainter {
    private let layer: CAMetalLayer
    private let queue: MTLCommandQueue?
    private var link: CADisplayLink?
    private var frame = 0
    private let logURL = Engine.documents.appendingPathComponent("debug-external.log")

    init(layer: CAMetalLayer) {
        self.layer = layer
        layer.device = MTLCreateSystemDefaultDevice()
        queue = layer.device?.makeCommandQueue()
        try? "".write(to: logURL, atomically: true, encoding: .utf8)
    }

    func start() {
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.preferredFramesPerSecond = 30
        l.add(to: .main, forMode: .common)
        link = l
    }

    func stop() { link?.invalidate(); link = nil }

    @objc private func tick() {
        frame += 1
        let size = layer.drawableSize
        guard size.width >= 1, size.height >= 1, let queue, let drawable = layer.nextDrawable() else { return }
        let t = Double(frame) / 60
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.15 + 0.1 * sin(t), green: 0.35, blue: 0.55 + 0.2 * cos(t), alpha: 1)
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
        if frame % 30 == 0 {
            let line = "drawable \(Int(size.width))x\(Int(size.height)) contentsScale \(layer.contentsScale) · image sur l'écran externe : \(ExternalDisplay.shared.onDisplay)\n"
            if let h = try? FileHandle(forWritingTo: logURL) { _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(line.utf8)); try? h.close() }
        }
    }
}

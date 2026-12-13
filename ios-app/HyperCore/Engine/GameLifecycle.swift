import UIKit

/// Tells the running game that the app left or came back (`GameLifecycleLogic`: the engine's own `front_ios_focus_event`, which the
/// host the app loads does not carry). Installed by the game screen for its lifetime; it acts only once the boot has loaded the host.
///
/// Every symbol is resolved through `ibuilder_host_symbol` (the host is `RTLD_LOCAL`), each one optional: a host that does not export a
/// function (`dm_gamepad_inactive` is only in the next host) skips that call, and the others still run.
@MainActor
final class GameLifecycle {
    private var observers: [NSObjectProtocol] = []
    private(set) var backgrounded = false
    /// The player's Quit has started (`Engine.quitGame`): no event reaches the host any more. Its saves are being flushed (up to 5 s) and its teardown
    /// follows; a `save_sync_flush(20000)` started by leaving the app in that window would run into it. Never reset: a process quits one game (another
    /// one needs the app opened again, `Engine.engineSpentInProcess`), and a Quit that cannot tear down in the app closes it.
    static var quitInProgress = false

    init() {
        let nc = NotificationCenter.default
        let events: [(Notification.Name, GameSceneEvent)] = [
            (UIApplication.willResignActiveNotification, .resignActive),
            (UIApplication.didEnterBackgroundNotification, .background),
            (UIApplication.willEnterForegroundNotification, .foreground),
            (UIApplication.didBecomeActiveNotification, .active),
        ]
        for (name, event) in events {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handle(event) }
            })
        }
    }

    /// The game screen goes away: no more events, and the screen may lock again. A game left suspended (the screen closed while
    /// the app was away) is not resumed: the quit that closed it ends the host's process side of it.
    func stop() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// The game is on screen and the host may be loaded: the screen stays on, as the engine keeps it while a game is active.
    /// On a resume (the cover was dismissed under a running game and « Continuer »
    /// re-presents it) no scene notification fires -- the app never left the
    /// foreground from the system's side, yet dismissing the cover backgrounded
    /// the game (focus 3, audio + GPU suspended). Replay the foreground/active
    /// calls so the engine actually resumes; at first boot the host is not
    /// loaded yet and this is a no-op (the boot starts it active).
    func gameShown() {
        if !backgrounded { UIApplication.shared.isIdleTimerDisabled = true }
        guard !Self.quitInProgress, Self.sym("dm_host_probe_boot") != nil else { return }
        backgrounded = false
        RunJournal.app("cycle de vie du jeu : reprise (écran du jeu réaffiché)")
        for call in GameLifecycleLogic.calls(for: .foreground) { perform(call) }
        for call in GameLifecycleLogic.calls(for: .active) { perform(call) }
    }

    private func handle(_ event: GameSceneEvent) {
        guard !Self.quitInProgress else { return }
        if event == .background { backgrounded = true }
        if event == .foreground { backgrounded = false }
        // Before the boot has loaded the host there is no game to tell (`dm_host_probe_boot` is in every host).
        guard Self.sym("dm_host_probe_boot") != nil else { return }
        RunJournal.app("cycle de vie du jeu : \(Self.label(event))")
        for call in GameLifecycleLogic.calls(for: event) { perform(call) }
    }

    private func perform(_ call: HostLifecycleCall) {
        typealias IntFn = @convention(c) (Int32) -> Void
        typealias VoidFn = @convention(c) () -> Void
        func int(_ name: String, _ v: Int32) { if let p = Self.sym(name) { unsafeBitCast(p, to: IntFn.self)(v) } }
        func void(_ name: String) { if let p = Self.sym(name) { unsafeBitCast(p, to: VoidFn.self)() } }
        switch call {
        case .movieActive(let v): int("dm_movie_active", v)
        case .gamepadInactive: void("dm_gamepad_inactive")
        case .gamepadActive: void("dm_gamepad_active")
        case .focus(let v): int("dm_focus_set", v)
        case .audioSession: GameAudioSession.configure()
        case .audioSuspend(let v): int("dm_audio_suspend", v)
        case .clockFreeze(let v):
            if let p = Self.sym("guest_clock_freeze_for") {
                unsafeBitCast(p, to: (@convention(c) (Int32, Int32) -> Void).self)(1, v)
            }
        case .saveFlush: Self.flushSavesInBackground()
        case .gfxSuspend(let v): int("dm_gfx_suspend", v)
        case .idleTimer(let disabled): UIApplication.shared.isIdleTimerDisabled = disabled
        }
    }

    /// `save_sync_flush(20000)` off the main thread, inside a background task (iOS gives one about half a minute), as the engine does.
    /// It returns at once when the host's cloud saves are off.
    private static func flushSavesInBackground() {
        guard let p = sym("save_sync_flush") else { return }
        let flush = unsafeBitCast(p, to: (@convention(c) (Int32) -> Int32).self)
        let app = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        let end = { if task != .invalid { app.endBackgroundTask(task); task = .invalid } }
        // tvOS has no background-task grace of this form: flush directly there.
        if !DeviceCompat.isTV {
            task = app.beginBackgroundTask(withName: "game save", expirationHandler: end)
        }
        DispatchQueue.global(qos: .utility).async {
            // a Quit may have torn the host down since the block was queued: its pointer is not called any more
            if ibuilder_host_torn_down() == 0, flush(20_000) == 0 { RunJournal.app("cycle de vie du jeu : la sauvegarde n'est pas partie avant la suspension") }
            DispatchQueue.main.async(execute: end)
        }
    }

    private static func sym(_ name: String) -> UnsafeMutableRawPointer? {
        name.withCString { ibuilder_host_symbol($0) }
    }

    private static func label(_ e: GameSceneEvent) -> String {
        switch e {
        case .resignActive: return "inactif"
        case .background: return "arrière-plan (GPU suspendu)"
        case .foreground: return "retour au premier plan (GPU repris)"
        case .active: return "actif"
        }
    }
}

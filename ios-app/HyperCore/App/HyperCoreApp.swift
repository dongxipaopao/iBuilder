import SwiftUI

@main
struct HyperCoreApp: App {
    @StateObject private var library = LibraryStore()
    /// The external display's scene (a TV, AirPlay) goes to `ExternalSceneDelegate` (External/ExternalDisplay.swift).
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        LaunchBreadcrumb.mark("init")
        Engine.prepareDocuments()
        // cwd is `/` (read-only) on a non-jailbroken iOS: Documents must be the working directory
        // before any call into the engine, `EnvFile.apply` included.
        Engine.enterDocuments()
        // Documents/env.txt, read and `setenv`-ed here and nowhere later: every switch it carries is
        // consumed when the host initialises, and `logAccelerators` below is already an FFI call --
        // anything after it would be too late for the engine and a lie in the UI.
        EnvFile.apply(reason: "lancement")
        // One line in the log: which experimental flag drives which engine switch (and which flags
        // have none).  No game needed, so a simulator launch shows docs/ENGINE-ACCEL.md's table live.
        Engine.logAccelerators()
        // DirectArchive: the keys the in-place RomFS mounts decrypt with, before any build or boot.
        Engine.loadDirectKeys(reason: "lancement")
        // The game the IPA carries (SlotGames/): copied into Documents/games/ once, never over a
        // title id that is already there.  Before the library scans, so it appears on first paint.
        LaunchBreadcrumb.mark("engine")
        SlotGames.install()
        // An exported IPA (docs/EXPORT-LIVECONTAINER.md): this bundle carries one game; its files go into Documents once.
        LaunchBreadcrumb.mark("slotgames")
        ExportedGame.installIfNeeded()
        // « Médecin automatique »: a search the app was killed in the middle of gets the player's settings back before anything reads them.
        FlagDoctor.shared.restoreAtLaunch()
        // « Préparer les shaders »: the compile function for the Rust core, and the queue the last session left.
        LaunchBreadcrumb.mark("exported-game")
        ShaderPrep.shared.launch()
        // Before anything else: a crash or a Jetsam kill can leave tens of gigabytes in tmp/import
        // or Inbox, and the first thing the user needs after that is the space back.
        _ = TemporaryImportCleanup.purgeStaleImports()
        // Can this device run the games (iOS 26, Metal 4), and what to say about it: the log, Documents/.diag/device.txt, the Library's banner.
        LaunchBreadcrumb.mark("shader-prep")
        DeviceCompat.logOnce()
        // The decisions journal (« Pourquoi ? »): one line naming this app's version and this device, so a shared journal says where it comes from.
        _ = Engine.documents.path.withCString { d in
            HostSurfaceProbe.appVersion.withCString { a in DeviceCompat.hardwareModel().withCString { m in ibuilder_set_journal_context(d, a, m) } }
        }
        // Trim DirectArchive cache under memory pressure so Jetsam doesn't kill an active session.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { _ in
            // off the main thread: the trim walks the cache, and the app is already short of memory
            Task.detached(priority: .utility) {
                let freed = ibuilder_direct_trim_cache(16)
                if freed > 0 {
                    RunJournal.app("memory warning : DirectArchive cache trimmed (\(byteText(Int64(freed))))")
                }
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(library)
                .preferredColorScheme(.dark)
                .font(Theme.body(15))
                .tint(Theme.tint)
                .task {
                    library.refresh()
                    // `-geometrySelftest`: the A1 arithmetic on three drawables and the final 1:1
                    // pass on the GPU, logged with `[mfxgeom]` and written to
                    // Documents/.diag/mfx-geometry.txt.  No game, no layer, no boot needed.
                    let args = ProcessInfo.processInfo.arguments
                    if let i = args.firstIndex(of: "-sourcesSelftest"), i + 1 < args.count {
                        let folder = args[i + 1]
                        Task.detached { SourceStore.selftest(folder: folder) }
                    }
                    if ProcessInfo.processInfo.arguments.contains("-geometrySelftest") {
                        _ = MetalFXSelftest.run()
                    }
                }
        }
        // ⌘R, ⌘I, ⇧⌘I, ⌘1-3 ...: the menu bar and the shortcut overlay, titles in French (App/AppShortcuts.swift)
        .commands { AppCommands() }   // in the one-game player nobody listens: its screen has no tabs
    }
}

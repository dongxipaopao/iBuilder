import SwiftUI

/// Entry point. `SceneBuilder` has no `buildEither`, so `body` cannot branch on
/// `DeviceCompat.isTV` to skip the `commands` modifier (that was the 0.3.7/0.3.8 compile
/// failure: "closure containing control flow statement cannot be used with result builder
/// 'SceneBuilder'"). Two `App` types instead, chosen here at runtime: on a TV the binary is
/// iOS-built and SwiftUI's `commands` scene modifier does not exist on tvOS -- weak-imported
/// it binds to zero and calling it vanishes the app before frame one. iOS keeps the menu bar
/// and shortcuts exactly as before.
@main
enum HyperCoreMain {
    static func main() {
        if DeviceCompat.isTV {
            HyperCoreTVApp.main()
        } else {
            HyperCoreApp.main()
        }
    }
}

/// The TV twin of `HyperCoreApp`: same launch, same window group, no `commands` modifier.
struct HyperCoreTVApp: App {
    @StateObject private var library = LibraryStore()
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() { HyperCoreApp.performLaunchInit() }

    var body: some Scene { HyperCoreApp.makeWindowGroup(library: library) }
}

struct HyperCoreApp: App {
    @StateObject private var library = LibraryStore()
    /// The external display's scene (a TV, AirPlay) goes to `ExternalSceneDelegate` (External/ExternalDisplay.swift).
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    /// An exported tvOS player on a TV: the launch steps below run behind `TVLaunchGate`'s first
    /// screen instead of here, so a step that dies on tvOS (a weak-imported iOS-only API binds to
    /// zero and calling it vanishes the app) is named on screen and in the breadcrumb, not silent.
    /// iOS (the app and iOS players) runs them in `init` exactly as before.
    static var isTVPlayerLaunch: Bool { ExportedGame.isTVPlayer && DeviceCompat.isTV }

    init() { Self.performLaunchInit() }

    static func performLaunchInit() {
        // Chinese by default (0.3.41): the French source strings showed through
        // wherever the device/app language resolved to fr. One-time migration
        // to zh-Hans; a later manual choice in Settings sticks.
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "ChineseDefaultApplied0341") {
            defaults.set(true, forKey: "ChineseDefaultApplied0341")
            defaults.set("zh-Hans", forKey: AppLanguageLogic.choiceKey)
            defaults.set(["zh-Hans"], forKey: AppLanguageLogic.defaultsKey)
        }
        // Before anything overwrites the breadcrumb: the stage the PREVIOUS launch died at.
        LaunchBreadcrumb.capturePrevious()
        // The C shim and the Rust core must read the same documents root the Swift
        // side writes: on tvOS .documentDirectory is Library/Caches, not
        // $HOME/Documents, and the shim guessing Documents found no
        // gameapp.config there (chain rc=2, "engine could not start").
        setenv("IBUILDER_DOCS_ROOT", Engine.documents.path, 1)
        LaunchBreadcrumb.mark("init")
        if Self.isTVPlayerLaunch {
            LaunchBreadcrumb.mark("tv-gate-pending")
            return
        }
        for (stage, step) in Self.launchSteps {
            LaunchBreadcrumb.mark(stage)
            step()
        }
    }

    /// Everything launch does before the first frame, as named steps in the original order.
    /// The tvOS gate runs them one by one after its diagnostic screen is up.
    static var launchSteps: [(String, () -> Void)] { [
        ("documents", {
            Engine.prepareDocuments()
            // cwd is `/` (read-only) on a non-jailbroken iOS: Documents must be the working directory
            // before any call into the engine, `EnvFile.apply` included.
            Engine.enterDocuments()
        }),
        ("env", {
            // Documents/env.txt, read and `setenv`-ed here and nowhere later: every switch it carries is
            // consumed when the host initialises, and `logAccelerators` below is already an FFI call --
            // anything after it would be too late for the engine and a lie in the UI.
            EnvFile.apply(reason: "lancement")
        }),
        ("accelerators", {
            // One line in the log: which experimental flag drives which engine switch (and which flags
            // have none).  No game needed, so a simulator launch shows docs/ENGINE-ACCEL.md's table live.
            Engine.logAccelerators()
        }),
        ("keys", {
            // DirectArchive: the keys the in-place RomFS mounts decrypt with, before any build or boot.
            Engine.loadDirectKeys(reason: "lancement")
        }),
        ("slotgames-install", {
            // The game the IPA carries (SlotGames/): copied into Documents/games/ once, never over a
            // title id that is already there.  Before the library scans, so it appears on first paint.
            SlotGames.install()
        }),
        ("exported-game-install", {
            // An exported IPA (docs/EXPORT-LIVECONTAINER.md): this bundle carries one game; its files go into Documents once.
            ExportedGame.installIfNeeded()
        }),
        ("flagdoctor-shaderprep", {
            // « Médecin automatique »: a search the app was killed in the middle of gets the player's settings back before anything reads them.
            FlagDoctor.shared.restoreAtLaunch()
            // « Préparer les shaders »: the compile function for the Rust core, and the queue the last session left.
            ShaderPrep.shared.launch()
        }),
        ("purge-imports", {
            // Before anything else: a crash or a Jetsam kill can leave tens of gigabytes in tmp/import
            // or Inbox, and the first thing the user needs after that is the space back.
            _ = TemporaryImportCleanup.purgeStaleImports()
        }),
        ("compat-log", {
            // Can this device run the games (iOS 26, Metal 4), and what to say about it: the log, Documents/.diag/device.txt, the Library's banner.
            DeviceCompat.logOnce()
        }),
        ("journal-context", {
            // The decisions journal (« Pourquoi ? »): one line naming this app's version and this device, so a shared journal says where it comes from.
            _ = Engine.documents.path.withCString { d in
                HostSurfaceProbe.appVersion.withCString { a in DeviceCompat.hardwareModel().withCString { m in ibuilder_set_journal_context(d, a, m) } }
            }
        }),
        ("memory-observer", {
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
        }),
    ] }

    var body: some Scene {
        // ⌘R, ⌘I, ⇧⌘I, ⌘1-3 ...: the menu bar and the shortcut overlay, titles in French (App/AppShortcuts.swift).
        // Never reached on a TV: `HyperCoreMain` runs `HyperCoreTVApp` there (see above).
        Self.makeWindowGroup(library: library).commands { AppCommands() }
    }

    static func makeWindowGroup(library: LibraryStore) -> some Scene {
        WindowGroup {
            RootView()
                .environment(\.locale, Locale(identifier: AppLanguageLogic.choice(UserDefaults.standard.string(forKey: AppLanguageLogic.choiceKey)) ?? "zh-Hans"))
                .environmentObject(library)
                .preferredColorScheme(.dark)
                .font(Theme.body(15))
                .tint(Theme.tint)
                .task {
                    if !Self.isTVPlayerLaunch { library.refresh() }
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
    }
}

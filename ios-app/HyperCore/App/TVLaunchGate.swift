import SwiftUI

/// The first screen of an exported tvOS player on a TV (`HyperCoreApp.isTVPlayerLaunch`).
///
/// The iOS-built shell's launch work (engine FFI, file installs, shader preparation) used to run
/// in `HyperCoreApp.init`, before any frame: when a step died on tvOS the app simply flashed and
/// was gone, and the breadcrumb banner sat on a home screen that was never reached. Here the
/// diagnostic screen comes first -- deliberately plain SwiftUI, system font, nothing that itself
/// needs the engine -- then each launch step runs by name, shown as it starts and written to the
/// breadcrumb before it runs. A death names its step on this screen, and the next launch shows
/// the leftover stage at the top. Only when every step is done does the player home appear.
struct TVLaunchGate: View {
    @State private var stage = "tv-gate"
    @State private var stageSince = Date()
    @State private var done = false

    var body: some View {
        if done {
            PlayerRoot()
        } else {
            VStack(spacing: 24) {
                Text(verbatim: ExportedGame.manifest?["name"] ?? "iBuilderNX")
                    .font(.system(size: 44, weight: .bold))
                if let dead = LaunchBreadcrumb.previousDeadStage {
                    Text(verbatim: "⚠️ previous launch stopped at: \(dead)")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.orange)
                }
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let secs = max(0, Int(ctx.date.timeIntervalSince(stageSince)))
                    VStack(spacing: 10) {
                        Text(verbatim: "starting: \(stage)  (\(secs)s)")
                            .font(.system(size: 28, design: .monospaced))
                            .foregroundStyle(.secondary)
                        if secs >= 20 {
                            Text(verbatim: "still on this step after \(secs)s — screenshot this screen")
                                .font(.system(size: 24, weight: .semibold))
                                .foregroundStyle(.yellow)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .foregroundStyle(.white)
            .task { await runSteps() }
        }
    }

    private func runSteps() async {
        for (name, step) in HyperCoreApp.launchSteps {
            stage = name
            stageSince = Date()
            LaunchBreadcrumb.mark(name)
            // Let the stage actually reach the screen before the step it names can kill the app.
            try? await Task.sleep(nanoseconds: 200_000_000)
            step()
        }
        stage = "player-root"
        stageSince = Date()
        LaunchBreadcrumb.mark("player-root")
        try? await Task.sleep(nanoseconds: 200_000_000)
        done = true
    }
}

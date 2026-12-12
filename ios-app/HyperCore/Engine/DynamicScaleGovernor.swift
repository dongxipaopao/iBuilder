import CoreGraphics
import Foundation
#if canImport(UIKit)
import UIKit
#endif

extension Notification.Name {
    static let coolBoostStateChanged = Notification.Name("CoolBoostStateChanged")
}

/// 3-stage thermal governor (« CoolBoost ») and 120 Hz ProMotion policy.
/// Main thread only (`PerfMeter`'s timer and the game screen's observer are both on the main run loop).
final class DynamicScaleGovernor {
    enum ThermalStage: Int {
        case nominal = 0
        case preventive = 1
        case hot = 2
    }

    static let shared = DynamicScaleGovernor()

    #if canImport(UIKit)
    static let willResignNotification = UIApplication.willResignActiveNotification
    static let didBecomeNotification = UIApplication.didBecomeActiveNotification
    private static func screenMaxHz() -> Int { UIScreen.main.maximumFramesPerSecond }
    #else
    static let willResignNotification = Notification.Name("HyperCoreTestWillResignActive")
    static let didBecomeNotification = Notification.Name("HyperCoreTestDidBecomeActive")
    static var testMaxScreenHz = 120
    private static func screenMaxHz() -> Int { testMaxScreenHz }
    #endif

    private static func procAvailableMemory() -> Int {
        // tvOS: the weak-imported iOS symbol binds to zero there; calling it jumps to 0.
        if DeviceCompat.isTV { return 0 }
        #if os(iOS)
        return os_proc_available_memory()
        #else
        return ibuilder_test_available_memory()
        #endif
    }

    private static func procPhysicalMemory() -> UInt64 {
        #if os(iOS)
        return ProcessInfo.processInfo.physicalMemory
        #else
        return ibuilder_test_physical_memory()
        #endif
    }

    static func wants120Hz() -> Bool {
        // No low-power mode on a TV (and no 120 Hz output): never evaluate the properties there.
        guard !DeviceCompat.isTV else { return false }
        let maxHz = screenMaxHz()
        guard maxHz >= 120, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        if let link = getenv("DM_PRESENT_LINK").map({ String(cString: $0) }), link == "0" || link == "1" {
            return false
        }
        return getenv("DM_FPS_TARGET").map { String(cString: $0) } == "60"
    }

    static func nominalFpsCap() -> Int {
        let maxHz = max(screenMaxHz(), 60)
        return wants120Hz() ? min(maxHz, 120) : 60
    }

    private(set) var stage: ThermalStage = .nominal
    private(set) var isGPUBound = false
    private var coolBoostEnabled = false
    private var coolTicks = 0
    private var nominalHoldTicks = 0
    private var recoveryBackoffIndex = 0
    private var gpuBudgetMs = 25.5
    private var lastWarmPause: Bool?
    private var isBackgrounded = false
    private var cachedWarmPause: (@convention(c) (Int32) -> Void)?
    private var cachedMemTrim: (@convention(c) () -> Void)?

    private static let backoffTicks = [60, 120, 240, 300] // 60 s -> 120 s -> 240 s -> 300 s at 1 s/tick

    private init() {
        NotificationCenter.default.addObserver(forName: Self.willResignNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isBackgrounded = true
        }
        NotificationCenter.default.addObserver(forName: Self.didBecomeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.isBackgrounded = false
            self.lastWarmPause = nil
            if self.coolBoostEnabled && self.stage != .nominal {
                self.setWarmPause(true)
            }
        }
    }

    var stageLabel: String {
        guard coolBoostEnabled else { return "" }
        switch stage {
        case .nominal: return "CB"
        case .preventive: return "CB-Éco"
        case .hot: return "CB-Chaud"
        }
    }

    func configure(gameID: String?) {
        coolTicks = 0
        nominalHoldTicks = 0
        recoveryBackoffIndex = 0
        isGPUBound = false
        isBackgrounded = false
        stage = .nominal
        lastWarmPause = nil
        guard let gid = gameID, !gid.isEmpty else {
            coolBoostEnabled = false
            return
        }
        let cbSetting = GameSettingsFile.effective(gid, "coolboost")?.value
        coolBoostEnabled = cbSetting == "balanced" || cbSetting == "1" || cbSetting == "max" || cbSetting == "qos"

        let fpsTarget = GameSettingsFile.effective(gid, "fps")?.value ?? "30"
        switch fpsTarget {
        case "60": gpuBudgetMs = 13.5
        case "40": gpuBudgetMs = 20.0
        default:   gpuBudgetMs = 25.5
        }
    }

    /// Reads the game's CoolBoost setting before boot.  It sets NO environment variable: the core applies `DM_QOS_*` / `DM_SPIN_POLL` and the rest from the
    /// presets and the `coolboost` settings row before the guest starts (`setenv` while other threads call `getenv` is undefined behaviour).
    func prepareBootEnvironment(gameID: String?) {
        configure(gameID: gameID)
    }

    func stop() {
        coolBoostEnabled = false
        stage = .nominal
        coolTicks = 0
        nominalHoldTicks = 0
        recoveryBackoffIndex = 0
        isGPUBound = false
        if lastWarmPause == true {
            setWarmPause(false)
        }
    }

    func step(p95Ms: Double?, thermal: ProcessInfo.ThermalState) {
        guard coolBoostEnabled, !isBackgrounded else { return }

        let prevStage = stage
        let gpuMs = p95Ms ?? 0
        let gpuBound = gpuMs > gpuBudgetMs * 0.85
        isGPUBound = gpuBound
        let nextStage: ThermalStage
        if thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            nextStage = .hot
            coolTicks = 0
            nominalHoldTicks = 0
        } else if thermal == .fair || gpuBound {
            nextStage = .preventive
            coolTicks = 0
            nominalHoldTicks = 0
        } else {
            // Only advance thermal recovery when GPU is not saturated, preventing 30 <-> 60 yo-yo on CPU-bound vs GPU-bound scenes.
            if !gpuBound {
                coolTicks += 1
            } else {
                coolTicks = 0
            }
            let requiredTicks = Self.backoffTicks[min(max(0, recoveryBackoffIndex - 1), Self.backoffTicks.count - 1)]
            if stage != .nominal && coolTicks < requiredTicks {
                nextStage = stage
            } else {
                nextStage = .nominal
            }
        }
        stage = nextStage

        if nextStage.rawValue > prevStage.rawValue {
            recoveryBackoffIndex = min(recoveryBackoffIndex + 1, Self.backoffTicks.count)
            nominalHoldTicks = 0
        } else if nextStage == .nominal {
            nominalHoldTicks += 1
            if nominalHoldTicks >= 60 {
                recoveryBackoffIndex = 0
            }
        }

        if nextStage != prevStage {
            let padAlpha: CGFloat = nextStage == .hot ? 0.50 : (nextStage == .preventive ? 0.70 : 1.0)
            // No real frame cap is applied here: the engine paces its own display link (the game view is paused, so
            // `preferredFramesPerSecond` does not drive it) and has no runtime 40 Hz switch; its own thermal cap
            // (DM_THERMAL_CAP) holds 30 fps.  The nominal value is kept, and the HUD label claims no frequency.
            let fpsCap = Self.nominalFpsCap()
            NotificationCenter.default.post(
                name: .coolBoostStateChanged,
                object: nil,
                userInfo: ["fpsCap": fpsCap, "padAlpha": padAlpha]
            )
            setWarmPause(nextStage != .nominal)
            if nextStage != .nominal && Self.procPhysicalMemory() < 10 * 1024 * 1024 * 1024 {
                let avail = Self.procAvailableMemory()
                if avail > 0 && avail < 900 * 1024 * 1024 {
                    if cachedMemTrim == nil, let sym = "dm_gfx_memtrim".withCString({ ibuilder_host_symbol($0) }) {
                        cachedMemTrim = unsafeBitCast(sym, to: (@convention(c) () -> Void).self)
                    }
                    let memTrim = ibuilder_host_torn_down() == 0 ? cachedMemTrim : nil
                    DispatchQueue.global(qos: .utility).async {
                        _ = ibuilder_direct_trim_cache(32)
                        // checked again just before the call: a Quit may have torn the host down since the block was queued
                        if ibuilder_host_torn_down() == 0 { memTrim?() }
                    }
                }
            }
        }
    }

    private func setWarmPause(_ pause: Bool) {
        // the host torn down by an in-process quit: its cached pointers are not called any more
        guard ibuilder_host_torn_down() == 0 else { return }
        if cachedWarmPause == nil {
            guard let sym = "mtl_warm_pause".withCString({ ibuilder_host_symbol($0) }) else { return }
            cachedWarmPause = unsafeBitCast(sym, to: (@convention(c) (Int32) -> Void).self)
        }
        guard let fn = cachedWarmPause else { return }
        lastWarmPause = pause
        fn(pause ? 1 : 0)
    }
}

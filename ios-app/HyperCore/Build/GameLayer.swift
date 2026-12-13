import UIKit
import MetalKit

/// The layer the engine draws into, registered by the view that actually displays it.
///
/// The engine keeps the pointer for the whole session, so it may only be given once the layer is in a
/// window and has a real size.  Handing it over when the SwiftUI view is *created* (the first version)
/// lost the race against `.onAppear`: the boot ran first, drew into a layer nothing displayed, and the
/// screen stayed black while the log showed frames being presented.
@MainActor
enum GameLayerRegistry {
    private(set) static var layer: CAMetalLayer?
    private static var retainedLayer: CAMetalLayer?

    /// Which present path the run being booted asks for.  Set by the screen that starts the run,
    /// before `attach()`.  `A1 pillarbox` is the default and the recommended mode: MetalFX writes a
    /// private `mfxOutTex` of the 16:9 rectangle and a final 1:1 pass draws it centred in the
    /// drawable.  `A2 direct` is opt-in (`-mfxMode a2`) and only survives on a drawable the picture
    /// fills; `off` leaves the engine's plain present.
    static var requestedMode: MetalFXMode = .off {
        didSet {
            if oldValue != requestedMode {
                plan = nil
                lastDowngrade = ""
            }
        }
    }

    /// The plan actually applied to the layer, once its real drawable size is known.
    private(set) static var plan: MetalFXPlan?
    /// The last A2→A1 demotion logged, so a run of layouts does not repeat it.
    private static var lastDowngrade = ""

    /// Whether the run asks for MetalFX at all (the flag is on and the scaler is wanted).
    static var metalFXActive: Bool { requestedMode.usesScaler }

    /// The `framebufferOnly` the layer must carry right now.  Before a plan exists, the mode's own
    /// rule applies (A1 and off: YES; A2: NO).
    static var effectiveFramebufferOnly: Bool { plan?.framebufferOnly ?? requestedMode.framebufferOnly }

    /// One line for the player HUD: the active mode and the computed rectangles.  With no plan yet it
    /// shows the requested mode and the screen's native size, never a made-up drawable.
    static var hudLine: String {
        if let plan { return plan.summary }
        let screen = UIScreen.main.nativeBounds.size
        return "MetalFX \(requestedMode.label) · drawable \(Int(screen.width))×\(Int(screen.height))"
    }

    /// Why A2 cannot be used on this surface, or `nil` when it can.
    ///
    /// A2 has the scaler *write the drawable*, so in addition to `framebufferOnly = NO` the drawable
    /// must be the view's own size at the screen's scale: a letterboxed crop or a stale resize would
    /// shift the scaler's output.  A1 has neither requirement — the scaler writes `mfxOutTex` and the
    /// final pass is the only writer of the drawable — which is why the fallback is A1, not "no
    /// MetalFX".
    static func directSurfaceIssue(_ candidate: CAMetalLayer? = nil) -> String? {
        guard let layer = candidate ?? Self.layer else { return "aucune couche Metal enregistrée" }
        let scale = layer.contentsScale > 0 ? layer.contentsScale : 1
        let want = CGSize(width: (layer.bounds.width * scale).rounded(),
                          height: (layer.bounds.height * scale).rounded())
        let got = layer.drawableSize
        if abs(got.width - want.width) > 1 || abs(got.height - want.height) > 1 {
            return "drawable \(Int(got.width))×\(Int(got.height)) ≠ vue \(Int(want.width))×\(Int(want.height)) : crop décalé"
        }
        return nil
    }

    static func register(_ layer: CAMetalLayer) {
        guard layer.bounds.width > 0, layer.bounds.height > 0 else { return }
        Self.layer = layer
    }

    static func unregister(_ layer: CAMetalLayer) {
        if Self.layer === layer {
            Self.layer = nil
            plan = nil
            lastDowngrade = ""
        }
    }

    /// Recomputes the plan for the layer's current drawable and applies `framebufferOnly`.  Called
    /// once at attach and again on every layout, because a rotation changes the drawable and the
    /// 16:9 rectangle with it.
    static func refresh(for layer: CAMetalLayer) {
        var requested = requestedMode
        var downgrade = ""
        if requested == .a2Direct, let issue = directSurfaceIssue(layer) {
            requested = .a1Pillarbox
            downgrade = issue
        }
        let w = max(Int(layer.drawableSize.width.rounded()), 1)
        let h = max(Int(layer.drawableSize.height.rounded()), 1)
        let p = MetalFXPlan.make(requested: requested, drawableW: w, drawableH: h,
                                 drawableFormat: layer.pixelFormat)
        plan = p
        let want = p.framebufferOnly
        if layer.framebufferOnly != want {
            layer.framebufferOnly = want
            NSLog("[metalfx] couche framebufferOnly = %@ (mode %@)", want ? "OUI" : "NON", p.mode.label)
        }
        if downgrade != lastDowngrade {
            lastDowngrade = downgrade
            if !downgrade.isEmpty { NSLog("[metalfx] A2 refusé : %@ → A1", downgrade) }
        }
    }

    /// The plan for this run, for the engine's environment: the applied one when a layer exists,
    /// else a conservative A1 plan for the screen (A2 is never announced without a layer to check).
    static func resolvedPlan(word: UInt32, gameID: String? = nil) -> MetalFXPlan {
        if let plan { return plan }
        let requested = Engine.metalFXRequestedMode(word: word, gameID: gameID)
        let screen = UIScreen.main.nativeBounds.size
        let base = MetalFXPlan.make(requested: requested == .a2Direct ? .a1Pillarbox : requested,
                                    drawableW: max(Int(screen.width.rounded()), 1),
                                    drawableH: max(Int(screen.height.rounded()), 1),
                                    drawableFormat: .bgra8Unorm)
        guard requested == .a2Direct else { return base }
        return MetalFXPlan(requested: requested, mode: base.mode, geometry: base.geometry,
                           color: base.color, drawableFormat: base.drawableFormat,
                           reason: "aucune couche Metal : A2 non vérifiable, A1 retenu")
    }

    /// Waits until a laid-out layer exists, then hands it to both halves of the host (the pipeline's
    /// and the app's).  The reference is taken once: the host never releases it.
    static func attach(timeout: Double = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while layer == nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard let layer else { return false }
        if retainedLayer !== layer {
            Unmanaged.passRetained(layer)
            retainedLayer = layer
        }
        refresh(for: layer)
        let p = plan ?? MetalFXPlan.make(requested: .off,
                                        drawableW: Int(layer.drawableSize.width),
                                        drawableH: Int(layer.drawableSize.height),
                                        drawableFormat: layer.pixelFormat)
        // One line per run, before the host gets the layer: the mode, the two rectangles the geometry
        // computes, and the layer property the mode implies (A1 keeps the cheaper YES).
        let g = p.geometry
        NSLog("[metalfx] run %@ : mode %@ · drawable %d×%d · image %d×%d+%d+%d · mfxOutTex %d×%d "
              + "· bandes %d/%d/%d/%d · framebufferOnly = %@",
              p.mode == .off ? "sans MetalFX" : "MetalFX", p.mode.label,
              g.drawableW, g.drawableH, g.width, g.height, g.x, g.y, g.width, g.height,
              g.barsLeft, g.barsRight, g.barsTop, g.barsBottom, layer.framebufferOnly ? "OUI" : "NON")
        NSLog("[metalfx] %@", p.reason)
        ibuilder_set_game_layer(Unmanaged.passUnretained(layer).toOpaque())
        gameapp_set_game_layer(Unmanaged.passUnretained(layer).toOpaque())
        // Resume (Menu dismissed the cover under a running game, « Continuer » brings a
        // NEW screen/layer): the boot's one dm_front_set_layer already happened, so
        // storing the pointer alone left the engine presenting into the dead layer
        // and the resume screen on « Préparation du jeu » forever (Everwarder
        // 0.3.26). When the host is already loaded, hand the layer over directly.
        // At first boot the symbol does not resolve yet and the boot hands it over
        // right after the dlopen, as before.
        if let raw = "dm_front_set_layer".withCString({ ibuilder_host_symbol($0) }) {
            typealias SetLayer = @convention(c) (UnsafeMutableRawPointer) -> Void
            unsafeBitCast(raw, to: SetLayer.self)(Unmanaged.passUnretained(layer).toOpaque())
            NSLog("[gameapp] resume: new game layer handed to the loaded host (dm_front_set_layer)")
        }
        return true
    }
}

/// `MTKView` that tells the registry when it is on screen and sized.
final class GameMetalView: MTKView {
    /// 0: the drawable has the pixels of the screen the view is on.  An external display caps the picture's pixels across
    /// (`External/ExternalDisplay.swift`: 3840 with MetalFX, 1920 without: a 4K drawable on AirPlay measured black).
    var maxPixelWidth: CGFloat = 0 { didSet { if oldValue != maxPixelWidth { setNeedsLayout() } } }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            if let layer = layer as? CAMetalLayer { GameLayerRegistry.unregister(layer) }
        } else {
            notify()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        notify()
    }

    private func notify() {
        guard window != nil, bounds.width > 0, bounds.height > 0, let layer = layer as? CAMetalLayer else { return }
        var scale = window?.screen.scale ?? 2
        if maxPixelWidth > 0, bounds.width * scale > maxPixelWidth {
            scale = maxPixelWidth / bounds.width
            layer.contentsScale = scale
        }
        layer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        // `framebufferOnly` follows the plan, not the view: YES in A1 (the scaler writes mfxOutTex and
        // the final pass samples it, so the drawable is only a render target) and NO in A2 (the scaler
        // writes the drawable itself).  Recomputing on layout also re-centres the 16:9 rectangle when
        // the drawable rotates.  MTKView owns the same property, so this is kept in step with
        // `framebufferOnly` set in makeUIView.
        GameLayerRegistry.refresh(for: layer)
        GameLayerRegistry.register(layer)
    }
}

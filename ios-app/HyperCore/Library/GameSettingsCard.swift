import SwiftUI

/// `Documents/games/<id>/settings.tsv`: the player's choices for one game, read by the chain before the boot
/// (`ibuilder_pipeline::settings::apply_game_settings` and `apply_preset`).
///
/// `accepted` is the one list of the rows and values the core understands (mirrors `settings.rs`: `game_setting`, `apply_game_settings`, `PRESET_*`).  Every screen that writes
/// a row goes through it (`accepts`), and a row of the game sheet is hidden when the core no longer accepts its values: the sheet can never offer a choice that does nothing.
enum GameSettingsFile {
    static func url(_ id: String) -> URL { Engine.gameDir(id).appendingPathComponent("settings.tsv") }

    /// key of settings.tsv -> the values the core accepts for it (`auto` is « leave it to the game or the profile »: the core ignores it).
    static let accepted: [String: [String]] = [
        "DM_PRESET": ["standard", "memory", "performance_8gb", "quality_40", "turbo_fps", "coolboost"],
        "mode": ["auto", "handheld", "docked"],
        "fps": ["auto", "30", "40", "60"],
        "picture": ["fit", "fill"],
        "show_fps": ["0", "1"],
        // `metalfx_game`: MetalFX's spatial scaler IN PLACE OF the game's own upscaler (not temporal: the old
        // `metalfx_temporal` key means the same and stays readable, the sheet no longer writes it)
        "upscaler": ["off", "metalfx_quality", "metalfx_balanced", "metalfx_performance", "metalfx_auto", "metalfx_game", "metalfx_temporal"],
        "render_scale": ["auto", "1.0", "0.75", "0.67", "0.65", "0.59", "0.5", "0.4", "0.33"],
        "framegen": ["off", "on", "perf", "ultra"],
        "pso_nowait": ["0", "1"],
        "pso_nowait_ms": ["auto", "0", "16", "33", "50", "100"],
        "res_trickle": ["auto", "0", "1", "2", "4"],
        "coolboost": ["off", "balanced", "max", "qos"],
        "qos_map": ["0", "1"],
        // levels of the largest mips skipped (`DM_NVN_TEX_MIP_SKIP`); `512`/`256` are the old pixel names of 1/2
        "mip_skip": ["off", "0", "1", "2", "3", "512", "256"],
        "lod_bias": ["auto", "0", "0.5", "1.0", "1.5", "2.0"],
        "memless": ["0", "1"],
        "DM_LIVE_SHADERS": ["pause", "skip", "off"],
        "prewarm": ["auto", "off", "user", "low", "fast"],
        "pso_head": ["auto", "5", "8"],
        "pso_mtl4": ["auto", "bases", "full", "off"],
        "skip_retired": ["0", "1"],
        "skip_shadows": ["0", "rate2", "rate3", "1"],
        "no_trilinear": ["0", "1"],
        "aniso_cap": ["auto", "2", "1"],
        "skip_tess": ["0", "1"],
        "skip_geo": ["0", "1"],
        "skip_bloom": ["0", "1"],
        "skip_cubemap": ["0", "1"],
        "nvn_barrier": ["full", "game"],
        "pass_split": ["256", "0"],
        "gfx_scale": ["0", "1", "2"],
        "fps_hold": ["0", "1"],
        "fps_payback": ["on", "off"],
        "present_snap": ["0", "1"],
        "low_latency": ["auto", "on", "min", "off"],
        "aniso": ["auto", "4", "8", "16"],
        "shader_prefetch": ["auto", "1", "0"],
        "ue_tex_pool": ["auto", "0", "512", "768", "1024"],
        "ue_view_distance": ["auto", "0.4", "0.6", "0.8", "1.0"],
        "ue_lod_bias": ["auto", "0", "1", "2"],
        "low_memory": ["auto", "1", "0"],
        "thermal_cap": ["auto", "1", "0"],
        "present_sharp": ["0", "0.25", "0.5", "0.75", "1.0"],
        "widescreen_aspect": ["off", "16:10", "19.5:9", "21:9"],
        "phone_haptics": ["1", "0"],
        // local multiplayer: DM_NETWORK=lan (sockets on the Wi-Fi, players found by Bonjour, LDN rooms), `0` writes DM_NETWORK=off
        "lan_play": ["0", "1"],
        "air_emit": ["auto", "1", "0"],
    ]

    static func accepts(key: String, value: String) -> Bool { accepted[key]?.contains(value) ?? false }

    /// The games whose profile starts at « Mémoire » (`PRESET_MEMORY_GAMES` of settings.rs: Ocarina of Time, killed for its memory on an iPhone 15 Pro).
    private static let memoryProfileGames: Set<String> = ["0400486024DEC000"]

    /// The games whose engine build honours `DM_FPS_TARGET=40` (a `FRAME_STEP_120` build: Ocarina of Time). Elsewhere the
    /// engine logs it and keeps the game's own rate, so « 40 » is not offered there (settings.rs, docs/PERFORMANCE-TUNING.md).
    static let fps40Games: Set<String> = ["0400486024DEC000"]
    static func supports40(_ id: String) -> Bool { fps40Games.contains(id.uppercased()) }

    /// Whether this game is an Unreal Engine 4/5 title whose console variables (`r.Streaming.PoolSize`, `r.ViewDistanceScale`, `r.MipMapLODBias`) the host can patch.
    static func supportsUnreal(_ id: String) -> Bool {
        UnrealGameDetector.isUnreal(titleID: id, documentsDir: Engine.documents, bundleDir: Bundle.main.bundleURL)
    }

    /// GPU features observed or statically detected for this title (`gfx_features.txt` + `shader_map.tsv` / `pso_manifest.tsv`).
    static func gfxFeatures(_ id: String) -> GameGfxFeatures {
        GameGfxFeatureDetector.detect(titleID: id, documentsDir: Engine.documents, bundleDir: Bundle.main.bundleURL)
    }

    /// Whether this title is a Switch 2 build (`04...`), where `DM_GFX_SCALE` (`nn::oe::GetCurrentGraphicsScale`) applies.
    static func supportsSwitch2(_ id: String) -> Bool { id.uppercased().hasPrefix("04") }

    /// The profile a game starts with when nothing was chosen (`preset_default`).
    static func defaultPreset(for id: String) -> String { memoryProfileGames.contains(id.uppercased()) ? "memory" : "standard" }

    /// An older name of a row: still read (the core still reads it), removed when the row is written under its current name (the first one found wins in the core).
    private static let legacyKeys = ["DM_LIVE_SHADERS": "live_shaders"]

    private static func rows(_ id: String) -> [(String, String)] {
        guard let text = try? String(contentsOf: url(id), encoding: .utf8) else { return [] }
        var out: [(String, String)] = []
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let f = line.split(separator: "\t", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if f.count == 2 { out.append((f[0], f[1])) }
        }
        return out
    }

    static func value(_ id: String, _ key: String) -> String? {
        let all = rows(id)
        if let v = all.first(where: { $0.0 == key })?.1 { return v }
        if let old = legacyKeys[key] { return all.first(where: { $0.0 == old })?.1 }
        return nil
    }

    /// The profile a game runs under: the row if the player chose one, else the game's default.
    static func preset(_ id: String) -> String { value(id, "DM_PRESET") ?? defaultPreset(for: id) }

    private static var presetRowsCache: [String: [String: String]] = [:]

    /// The rows a profile sets for this game, from the core (`ibuilder_preset_rows`: the one table of the profiles, no copy in Swift).  Empty for « standard ».
    static func presetRows(_ preset: String, for id: String) -> [String: String] {
        let key = preset + "|" + id.uppercased()
        if let c = presetRowsCache[key] { return c }
        let text = Engine.text { buf, cap in preset.withCString { p in id.uppercased().withCString { t in ibuilder_preset_rows(p, t, buf, cap) } } }
        var out: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "\t", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if f.count == 2, !f[0].isEmpty { out[f[0]] = f[1] }
        }
        presetRowsCache[key] = out
        return out
    }

    /// The render scale each MetalFX mode asks for (mirrors `game_setting_extras("upscaler", …)` of settings.rs: Apple's presets 1/1.5, 1/1.7, 1/2 of the output).
    /// `metalfx_auto` has none on purpose: a fixed scale would turn the game's dynamic resolution off.
    static let modeScale: [String: Double] = [
        "metalfx_quality": 0.67, "metalfx_balanced": 0.59, "metalfx_performance": 0.5,
    ]

    /// The games whose build has a dynamic resolution the engine can switch on (`DYNAMIC_RESOLUTION_GAMES` of settings.rs): the only place « Auto » does anything.
    static let dynamicResolutionGames: Set<String> = ["0100B8E016F76000", "0400486024DEC000"]
    static func supportsDynamicResolution(_ id: String) -> Bool { dynamicResolutionGames.contains(id.uppercased()) }

    /// MetalFX is on with no `upscaler` row and no profile value for it: frame generation 2× « Perf. » / « Ultra » turns the present's MetalFX scaler on as part of what it is
    /// (`game_setting_extras("framegen", …)`: `DM_PRESENT_UPSCALE=metalfx`).  The row used to read « Aucun » there while the engine logged MetalFX on.
    static func metalFXImpliedByFramegen(_ id: String) -> Bool {
        guard effective(id, "upscaler") == nil, let fg = effective(id, "framegen")?.value else { return false }
        return fg == "perf" || fg == "ultra"
    }

    /// The render scale the game will ask for, as a number: a `render_scale` row or profile value first (it wins over a mode in the core), else the mode's.
    static func effectiveRenderScale(_ id: String) -> Double? {
        if let v = effective(id, "render_scale")?.value, let d = Double(v) { return d }
        if let m = effective(id, "upscaler")?.value { return modeScale[m] }
        return nil
    }

    /// What a row shows: the explicit row, else the profile's value (and `true`), else nothing.
    /// Legacy `coolboost\tqos` maps seamlessly to `qos_map = "1"` and `coolboost = "balanced"`.
    static func effective(_ id: String, _ key: String) -> (value: String, fromProfile: Bool)? {
        if key == "qos_map" {
            if let v = value(id, "qos_map") { return (v, false) }
            if value(id, "coolboost") == "qos" { return ("1", false) }
            if let v = presetRows(preset(id), for: id)["qos_map"] { return (v, true) }
            return nil
        }
        if key == "coolboost", value(id, "coolboost") == "qos" {
            return ("balanced", false)
        }
        if let v = value(id, key) { return (v, false) }
        if let v = presetRows(preset(id), for: id)[key] { return (v, true) }
        return nil
    }

    /// Removes rows from settings.tsv (a profile that covers them takes over), legacy names included.
    @discardableResult
    static func remove(_ id: String, keys: [String]) -> Bool {
        let gone = Set(keys + keys.compactMap { legacyKeys[$0] })
        let all = rows(id)
        let kept = all.filter { !gone.contains($0.0) }
        guard kept.count != all.count else { return true }
        do {
            try kept.map { "\($0.0)\t\($0.1)" }.joined(separator: "\n").appending(kept.isEmpty ? "" : "\n").write(to: url(id), atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    static func set(_ id: String, _ key: String, _ value: String) -> Bool {
        var all = rows(id)
        if let old = legacyKeys[key] { all.removeAll { $0.0 == old } }
        if key == "qos_map", let ci = all.firstIndex(where: { $0.0 == "coolboost" && $0.1 == "qos" }) {
            all[ci].1 = "balanced"
        }
        if let i = all.firstIndex(where: { $0.0 == key }) { all[i].1 = value } else { all.append((key, value)) }
        do {
            try FileManager.default.createDirectory(at: Engine.gameDir(id), withIntermediateDirectories: true)
            try all.map { "\($0.0)\t\($0.1)" }.joined(separator: "\n").appending("\n").write(to: url(id), atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    /// Rows no profile covers nor clears (`replaceAll`).
    static let keptAcrossProfiles = [GameLanguageLogic.key]

    /// The game's `DM_LANG` row of its launcher.json (the languages it lists), or nil.
    static func languageRow(_ id: String) -> GameLanguageLogic.Row? {
        GameLanguageLogic.row(launcherJSON: try? Data(contentsOf: Engine.gameDir(id).appendingPathComponent("launcher.json")))
    }

    static var customProfilesURL: URL {
        Engine.documents.appendingPathComponent("custom-profiles.json")
    }

    static func allExplicitRows(_ id: String) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in rows(id) where k != "DM_PRESET" && k != "PRESET" && !keptAcrossProfiles.contains(k) {
            let canonical = legacyKeys.first(where: { $0.value == k })?.key ?? k
            if out[canonical] == nil { out[canonical] = v }
        }
        return out
    }

    static func allEffectiveRows(_ id: String) -> [String: String] {
        var out = presetRows(preset(id), for: id)
        for (k, v) in allExplicitRows(id) {
            out[k] = v
        }
        return out
    }

    @discardableResult
    static func replaceAll(_ id: String, basePreset: String, rows: [String: String]) -> Bool {
        var lines = ["DM_PRESET\t\(basePreset)"]
        var rows = rows
        // the game's language is the player's, not a profile's: a profile applied keeps it
        for k in keptAcrossProfiles where rows[k] == nil {
            if let v = value(id, k) { rows[k] = v }
        }
        for k in rows.keys.sorted() where k != "DM_PRESET" {
            if let v = rows[k] {
                lines.append("\(k)\t\(v)")
            }
        }
        do {
            try FileManager.default.createDirectory(at: Engine.gameDir(id), withIntermediateDirectories: true)
            try (lines.joined(separator: "\n") + "\n").write(to: url(id), atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    static func applyCustomProfile(_ profile: CustomProfile, to id: String) -> Bool {
        let filtered = CustomProfilesStore.applicableRows(
            for: profile,
            supports40: supports40(id),
            supportsSwitch2: supportsSwitch2(id),
            supportsUnreal: supportsUnreal(id),
            supportsDynRes: supportsDynamicResolution(id),
            gfxFeatures: gfxFeatures(id),
            accepted: accepted
        )
        return replaceAll(id, basePreset: profile.basePreset, rows: filtered)
    }

    @discardableResult
    static func applyBuiltInPreset(_ preset: String, to id: String) -> Bool {
        let old = self.preset(id)
        let clearKeys = Set(presetRows(old, for: id).keys)
            .union(presetRows(preset, for: id).keys)
        _ = remove(id, keys: Array(clearKeys))
        return set(id, "DM_PRESET", preset)
    }

    static func presetDisplayName(_ key: String) -> String {
        switch key {
        case "memory": return String(localized: "Mémoire")
        case "performance_8gb": return String(localized: "Éco 8 Go")
        case "quality_40": return String(localized: "Fluide 40")
        case "coolboost": return "CoolBoost"
        case "turbo_fps": return "Turbo FPS"
        default: return "Standard"
        }
    }
}

/// A segmented choice, in the app's own look: written to the game's settings.tsv (`id`, `key`), or bound to any value (`selection`).
struct Segmented: View {
    let label: LocalizedStringKey
    var caption: LocalizedStringKey?
    /// (stored value, shown label): the value is what is written to settings.tsv and never changes; the label is a key.
    let options: [(String, LocalizedStringKey)]
    private let read: () -> (String, Bool)
    private let write: (String) -> Void
    /// run after a choice was written (a row that implies another one clears it; the card reads its captions again)
    private let after: (() -> Void)?
    /// the effective value is not a row nor a profile's but something else turned it on: says so instead of showing a value that is not true
    private let implied: (() -> Bool)?
    private let binding: Binding<String>?
    @State private var value = ""
    @State private var isImplied = false
    /// the shown value comes from the game's profile, not from a row the player set
    @State private var fromProfile = false
    @Environment(\.gameAccent) private var gameAccent
    @Environment(\.gameOnAccent) private var gameOnAccent

    init(label: LocalizedStringKey, caption: LocalizedStringKey? = nil, options: [(String, LocalizedStringKey)], id: String, key: String, fallback: String,
         implied: (() -> Bool)? = nil, after: (() -> Void)? = nil) {
        self.label = label
        self.caption = caption
        self.options = options
        self.implied = implied
        self.after = after
        self.binding = nil
        // `""` matches no option: nothing is highlighted when the value is implied by something else
        self.read = {
            if let e = GameSettingsFile.effective(id, key) { return (e.value, e.fromProfile) }
            return (implied?() == true ? "" : fallback, false)
        }
        self.write = { GameSettingsFile.set(id, key, $0) }
    }

    init(label: LocalizedStringKey, caption: LocalizedStringKey? = nil, options: [(String, LocalizedStringKey)], selection: Binding<String>) {
        self.label = label
        self.caption = caption
        self.options = options
        self.implied = nil
        self.after = nil
        self.binding = selection
        self.read = { (selection.wrappedValue, false) }
        self.write = { selection.wrappedValue = $0 }
    }

    var body: some View {
        let active = binding?.wrappedValue ?? value
        VStack(alignment: .leading, spacing: TVLayout.size(6, tv: 12)) {
            HStack(spacing: 6) {
                Text(label).font(Theme.body(TVLayout.size(14, tv: 26), .semibold)).foregroundStyle(Theme.text)
                if let caption {
                    InfoHintButton(title: label, message: caption)
                }
                if fromProfile {
                    Text("profil").font(Theme.body(TVLayout.size(10, tv: 19), .semibold)).foregroundStyle(gameAccent)
                        .padding(.horizontal, TVLayout.size(6, tv: 12)).padding(.vertical, TVLayout.size(2, tv: 6))
                        .background(Capsule().fill(gameAccent.opacity(0.14)))
                }
                if isImplied {
                    Text("via 2×").font(Theme.body(TVLayout.size(10, tv: 19), .semibold)).foregroundStyle(gameAccent)
                        .padding(.horizontal, TVLayout.size(6, tv: 12)).padding(.vertical, TVLayout.size(2, tv: 6))
                        .background(Capsule().fill(gameAccent.opacity(0.14)))
                }
            }
            HStack(spacing: TVLayout.size(0, tv: 20)) {
                ForEach(options, id: \.0) { opt in
                    Button {
                        value = opt.0
                        fromProfile = false
                        isImplied = false
                        write(opt.0)
                        after?()
                    } label: {
                        Text(opt.1).font(Theme.body(TVLayout.size(12, tv: 23), .semibold))
                            .lineLimit(1).minimumScaleFactor(0.7)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(active == opt.0 ? gameOnAccent : Color.white.opacity(0.75))
                            .padding(.horizontal, TVLayout.size(2, tv: 16))
                            .frame(maxWidth: .infinity, alignment: .center).frame(height: TVLayout.size(36, tv: 72))
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(active == opt.0 ? gameAccent : Color.white.opacity(0.06)))
                    }
                    .tvPlayerButtonStyle(cornerRadius: 14)
                }
            }
            .padding(.horizontal, TVLayout.size(0, tv: 20)).padding(.vertical, TVLayout.size(0, tv: 14))
            .background(RoundedRectangle(cornerRadius: TVLayout.size(10, tv: 18), style: .continuous).fill(Theme.ground))
        }
        .onAppear { (value, fromProfile) = read(); isImplied = value.isEmpty && implied?() == true }
    }
}

/// « Langue du jeu »: the languages the game lists (its launcher.json `DM_LANG` row), written as settings.tsv's `DM_LANG` (the core passes it to the engine:
/// `apply_game_settings`).  Hidden when the game lists fewer than two or has no launcher.json yet (it is written at the first launch).
struct GameLanguagePicker: View {
    let id: String
    @State private var row: GameLanguageLogic.Row?
    @State private var chosen: String?
    @Environment(\.gameAccent) private var gameAccent

    private var locale: Locale { Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en") }

    var body: some View {
        Group {
            if let row {
                let current = GameLanguageLogic.effective(row: row, chosen: chosen)
                let suggested = GameLanguageLogic.suggestion(row: row, preferred: Bundle.main.preferredLocalizations + Locale.preferredLanguages)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Langue du jeu").font(Theme.body(TVLayout.size(14, tv: 26), .semibold)).foregroundStyle(Theme.text)
                        InfoHintButton(title: "Langue du jeu",
                                       message: "La langue de la console que le jeu voit au lancement : menus, textes et, dans la plupart des jeux, voix et sous-titres. Certains jeux ont en plus leurs propres options de voix ou de sous-titres dans leur menu.")
                    }
                    Menu {
                        Button { pick(nil) } label: {
                            let def = String(localized: "Par défaut (\(GameLanguageLogic.name(row.defaultCode, row: row, in: locale)))")
                            if chosen == nil { Label(def, systemImage: "checkmark") } else { Text(verbatim: def) }
                        }
                        Divider()
                        ForEach(row.codes, id: \.self) { code in
                            Button { pick(code) } label: {
                                let n = GameLanguageLogic.name(code, row: row, in: locale)
                                if chosen == code { Label(n, systemImage: "checkmark") } else { Text(verbatim: n) }
                            }
                        }
                    } label: {
                        HStack {
                            Text(verbatim: GameLanguageLogic.name(current, row: row, in: locale))
                                .font(Theme.body(TVLayout.size(13, tv: 23), .semibold)).foregroundStyle(Theme.text)
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: TVLayout.size(11, tv: 22), weight: .semibold)).foregroundStyle(Theme.dim)
                        }
                        .padding(.horizontal, TVLayout.size(12, tv: 24)).frame(height: TVLayout.size(36, tv: 72))
                        .background(RoundedRectangle(cornerRadius: TVLayout.size(10, tv: 18), style: .continuous).fill(Theme.ground))
                    }
                    .accessibilityIdentifier("game-language")
                    if chosen == nil, let suggested, suggested != current {
                        Button { pick(suggested) } label: {
                            Text("Passer en \(GameLanguageLogic.name(suggested, row: row, in: locale))")
                                .font(Theme.body(TVLayout.size(12, tv: 22), .semibold)).foregroundStyle(gameAccent)
                                .padding(.horizontal, TVLayout.size(0, tv: 18)).padding(.vertical, TVLayout.size(0, tv: 12))
                        }
                        .tvPlayerButtonStyle()
                        .accessibilityIdentifier("game-language-suggested")
                    }
                }
            }
        }
        .onAppear {
            row = GameSettingsFile.languageRow(id)
            chosen = GameSettingsFile.value(id, GameLanguageLogic.key).flatMap { c in row?.codes.contains(c) == true ? c : nil }
        }
    }

    private func pick(_ code: String?) {
        if let code, GameLanguageLogic.valid(code) {
            GameSettingsFile.set(id, GameLanguageLogic.key, code)
        } else {
            GameSettingsFile.remove(id, keys: [GameLanguageLogic.key])
        }
        chosen = code
    }
}

/// « Profil rapide »: core built-in presets plus player-saved custom profiles.
struct ProfilePicker: View {
    let id: String
    /// bumped after a choice: the rows of the card read their effective value again
    @Binding var refresh: Int
    @State private var value = ""
    @State private var customProfiles: [CustomProfile] = []
    @State private var creatingProfile = false
    @State private var newProfileName = ""
    @State private var renamingProfile: CustomProfile?
    @State private var renameText = ""
    @Environment(\.gameAccent) private var gameAccent

    fileprivate struct Profile { let key: String; let title: LocalizedStringKey; let line: LocalizedStringKey }
    private static let coreProfiles: [Profile] = [
        .init(key: "standard", title: "Standard", line: "Les réglages du jeu tels quels"),
        .init(key: "memory", title: "Mémoire", line: "30 images/s, 3D à moitié taille, préparation des shaders douce"),
        .init(key: "performance_8gb", title: "Éco 8 Go", line: "30 images/s, 3D réduite, MetalFX équilibré, préparation des shaders douce"),
        .init(key: "quality_40", title: "Fluide 40", line: "40 images/s, MetalFX qualité"),
    ]
    fileprivate static let experimentalProfiles: [Profile] = [
        .init(key: "turbo_fps", title: "Turbo ×2–×3", line: "FrameGen 2×, MetalFX 50 % (expérimental, gain non mesuré)"),
        .init(key: "coolboost", title: "CoolBoost Éco", line: "Sans FrameGen, 3D à moitié taille, attente réduite, anti-chauffe (expérimental)"),
    ]

    private var profiles: [Profile] { Self.coreProfiles.filter { GameSettingsFile.accepts(key: "DM_PRESET", value: $0.key) } }

    private var activeCustomID: String? {
        guard !customProfiles.isEmpty else { return nil }
        let base = GameSettingsFile.preset(id)
        let eff = GameSettingsFile.allEffectiveRows(id)
        let s40 = GameSettingsFile.supports40(id)
        let s2 = GameSettingsFile.supportsSwitch2(id)
        let sue = GameSettingsFile.supportsUnreal(id)
        let sdyn = GameSettingsFile.supportsDynamicResolution(id)
        let gfx = GameSettingsFile.gfxFeatures(id)
        return customProfiles.first {
            CustomProfilesStore.matches(
                profile: $0,
                basePreset: base,
                effectiveRows: eff,
                supports40: s40,
                supportsSwitch2: s2,
                supportsUnreal: sue,
                supportsDynRes: sdyn,
                gfxFeatures: gfx,
                accepted: GameSettingsFile.accepted
            )
        }?.id
    }

    var body: some View {
        let cols = Array(repeating: GridItem(.flexible(), spacing: TVLayout.size(8, tv: 18)), count: DeviceCompat.isTV ? 4 : 2)
        let matchedCustom = activeCustomID
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Profil rapide").font(Theme.body(TVLayout.size(14, tv: 26), .semibold)).foregroundStyle(Theme.text)
                if matchedCustom == nil && (value == "turbo_fps" || value == "coolboost") {
                    Text("expérimental actif").font(Theme.body(TVLayout.size(10, tv: 19), .semibold)).foregroundStyle(Theme.warn)
                        .padding(.horizontal, TVLayout.size(6, tv: 12)).padding(.vertical, TVLayout.size(2, tv: 6))
                        .background(Capsule().fill(Theme.warn.opacity(0.16)))
                }
            }
            LazyVGrid(columns: cols, spacing: TVLayout.size(8, tv: 16)) {
                ForEach(profiles, id: \.key) { p in
                    let on = matchedCustom == nil && value == p.key
                    Button {
                        applyBuiltIn(p.key)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.title).font(Theme.body(TVLayout.size(14, tv: 24), .semibold)).foregroundStyle(on ? gameAccent : Theme.text)
                            Text(p.key == "quality_40" && !GameSettingsFile.supports40(id) ? "MetalFX qualité ; 40 images/s pour les seuls jeux qui le gèrent" : p.line)
                                .font(Theme.body(TVLayout.size(11, tv: 19))).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, minHeight: TVLayout.size(52, tv: 150), alignment: .topLeading)
                        .padding(.horizontal, TVLayout.size(12, tv: 20)).padding(.vertical, TVLayout.size(8, tv: 18))
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(on ? gameAccent.opacity(0.14) : Theme.ground))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(on ? gameAccent.opacity(0.7) : Theme.line))
                    }
                    .tvPlayerButtonStyle(cornerRadius: 16)
                    .accessibilityIdentifier("profile-\(p.key)")
                }
            }

            HStack {
                Text("Profils personnalisés").font(Theme.body(TVLayout.size(13, tv: 24), .semibold)).foregroundStyle(Theme.muted)
                Spacer()
                Button {
                    newProfileName = ""
                    creatingProfile = true
                } label: {
                    Label("Enregistrer", systemImage: "plus.circle.fill")
                        .font(Theme.body(TVLayout.size(12, tv: 23), .semibold)).foregroundStyle(gameAccent)
                        .padding(.horizontal, TVLayout.size(8, tv: 20)).padding(.vertical, TVLayout.size(4, tv: 14))
                }
                .tvPlayerButtonStyle()
                .accessibilityIdentifier("profile-custom-add")
            }
            .padding(.top, 2)

            if customProfiles.isEmpty {
                Text("Enregistre les réglages actuels de ce jeu pour les réappliquer en un tap sur n'importe quel jeu.")
                    .font(Theme.body(TVLayout.size(11, tv: 20))).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            } else {
                LazyVGrid(columns: cols, spacing: TVLayout.size(8, tv: 18)) {
                    ForEach(customProfiles) { cp in
                        customCard(cp, on: matchedCustom == cp.id)
                    }
                }
            }

            Text("Plusieurs réglages d'un coup, au prochain lancement ; chacun reste modifiable ci-dessous.")
                .font(Theme.body(TVLayout.size(11, tv: 20))).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { reloadState() }
        .onChange(of: refresh) { _, _ in reloadState() }
        .alert("Nouveau profil personnalisé", isPresented: $creatingProfile) {
            TextField("Nom du profil (ex. Zelda 33 %)", text: $newProfileName)
            Button("Enregistrer") {
                let explicit = GameSettingsFile.allExplicitRows(id)
                let rowsToSave = explicit.isEmpty ? GameSettingsFile.allEffectiveRows(id) : explicit
                let base = GameSettingsFile.preset(id)
                if CustomProfilesStore.create(name: newProfileName, basePreset: base, rows: rowsToSave, in: GameSettingsFile.customProfilesURL) != nil {
                    customProfiles = CustomProfilesStore.load(from: GameSettingsFile.customProfilesURL)
                }
            }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("Sauvegarde la configuration actuelle de ce jeu dans un profil réutilisable.")
        }
        .alert("Renommer le profil", isPresented: Binding(get: { renamingProfile != nil }, set: { if !$0 { renamingProfile = nil } })) {
            TextField("Nom du profil", text: $renameText)
            Button("Renommer") {
                if let target = renamingProfile {
                    _ = CustomProfilesStore.rename(id: target.id, to: renameText, in: GameSettingsFile.customProfilesURL)
                    customProfiles = CustomProfilesStore.load(from: GameSettingsFile.customProfilesURL)
                }
                renamingProfile = nil
            }
            Button("Annuler", role: .cancel) { renamingProfile = nil }
        }
    }

    private func customCard(_ cp: CustomProfile, on: Bool) -> some View {
        let chips = CustomProfilesStore.summaryChips(for: cp)
        return VStack(alignment: .leading, spacing: TVLayout.size(4, tv: 8)) {
            HStack(spacing: 4) {
                Text(verbatim: cp.name).font(Theme.body(TVLayout.size(13, tv: 24), .semibold)).foregroundStyle(on ? gameAccent : Theme.text).lineLimit(1)
                Spacer(minLength: 2)
                Menu {
                    Button {
                        renameText = cp.name
                        renamingProfile = cp
                    } label: { Label("Renommer", systemImage: "pencil") }
                    Button(role: .destructive) {
                        _ = CustomProfilesStore.delete(id: cp.id, in: GameSettingsFile.customProfilesURL)
                        customProfiles = CustomProfilesStore.load(from: GameSettingsFile.customProfilesURL)
                    } label: { Label("Supprimer", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: TVLayout.size(13, tv: 28))).foregroundStyle(Theme.muted)
                        .frame(width: TVLayout.size(24, tv: 56), height: TVLayout.size(24, tv: 56)).contentShape(Rectangle())
                }
            }
            Text(verbatim: chips.isEmpty ? cp.basePreset : chips.joined(separator: " · "))
                .font(Theme.body(TVLayout.size(10, tv: 19))).foregroundStyle(Theme.muted).lineLimit(2)
        }
        .frame(maxWidth: .infinity, minHeight: TVLayout.size(52, tv: 150), alignment: .leading)
        .padding(.horizontal, TVLayout.size(10, tv: 20)).padding(.vertical, TVLayout.size(8, tv: 18))
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(on ? gameAccent.opacity(0.14) : Theme.ground))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(on ? gameAccent.opacity(0.7) : Theme.line))
        .contentShape(Rectangle())
        .onTapGesture {
            _ = GameSettingsFile.applyCustomProfile(cp, to: id)
            value = cp.basePreset
            refresh += 1
        }
    }

    private func applyBuiltIn(_ key: String) {
        _ = GameSettingsFile.applyBuiltInPreset(key, to: id)
        value = key
        refresh += 1
    }

    private func reloadState() {
        value = GameSettingsFile.value(id, "DM_PRESET") ?? GameSettingsFile.defaultPreset(for: id)
        customProfiles = CustomProfilesStore.load(from: GameSettingsFile.customProfilesURL)
    }
}

@MainActor
private final class GameSettingsViewModel: ObservableObject {
    @Published var supportsUnreal = false
    @Published var gfxFeatures = GameGfxFeatures(
        hasRuntimeFile: false,
        shadows: true, trilinear: true, aniso: true,
        tess: false, geo: false, bloom: false, cubemap: false
    )
    private var loadedID: String?

    func loadIfNeeded(id: String) {
        guard loadedID != id else { return }
        loadedID = id
        let docs = Engine.documents
        let bundle = Bundle.main.bundleURL
        Task.detached(priority: .userInitiated) {
            let ue = UnrealGameDetector.isUnreal(titleID: id, documentsDir: docs, bundleDir: bundle)
            let gfx = GameGfxFeatureDetector.detect(titleID: id, documentsDir: docs, bundleDir: bundle)
            await MainActor.run {
                self.supportsUnreal = ue
                self.gfxFeatures = gfx
            }
        }
    }
}

/// « Réglages de ce jeu »: Essentiel, then Avancé (grouped & merged), then Expérimental (collapsed), then advice.
struct GameSettingsCard: View {
    let id: String
    @StateObject private var vm = GameSettingsViewModel()
    @State private var advancedOpen = false
    @State private var experimentalOpen = false
    /// bumped when something wrote rows behind the segments' back (the advice, the diagnostic): they read their value again
    @Binding var refresh: Int
    @State private var advice: (QualityAdvisor.Advice)?
    @State private var feedback: (text: String, ok: Bool)?
    /// bumped when the engine's report arrives: the « Pendant une partie » captions read it (no `.id` reset of the rows)
    @State private var capsProbe = 0
    /// the game's measured sessions (`SessionHistory`): the comparison card and the battery line
    @State private var history: [SessionSummary] = []
    @State private var answered: SessionHistory.Answer?
    @Environment(\.gameAccent) private var gameAccent

    private func row(_ label: LocalizedStringKey, caption: LocalizedStringKey? = nil, key: String, fallback: String,
                     implied: (() -> Bool)? = nil, after: (() -> Void)? = nil, _ options: [(String, LocalizedStringKey)]) -> AnyView {
        let usable = options.filter { GameSettingsFile.accepts(key: key, value: $0.0) }
        guard usable.count >= 2 else { return AnyView(EmptyView()) }
        let onDone = after ?? { refresh += 1 }
        return AnyView(Segmented(label: label, caption: caption, options: usable, id: id, key: key, fallback: fallback, implied: implied, after: onDone))
    }

    /// The line under the MetalFX row: what the mode does and the render scale it ends up with (the effective one: a custom size row or a profile wins over the mode's).
    private func upscalerCaption() -> LocalizedStringKey {
        let mode = GameSettingsFile.effective(id, "upscaler")?.value
        let scale = GameSettingsFile.effectiveRenderScale(id)
        func pct(_ d: Double) -> Int { Int((d * 100).rounded()) }
        var lines: [String] = []
        if GameSettingsFile.metalFXImpliedByFramegen(id) {
            lines.append(String(localized: "MetalFX est actif parce que la frame generation 2× l'allume ; choisis un mode pour fixer la taille de la 3D."))
        } else if mode == "metalfx_auto" {
            lines.append(String(localized: "Auto : la résolution suit la charge, dans les bornes du jeu. Seuls Ocarina of Time et NieR:Automata savent le faire ; ailleurs, MetalFX agrandit sans changer la taille de la 3D."))
        } else if mode == "metalfx_game" {
            lines.append(String(localized: "« Du jeu » remplace l'upscaler interne du jeu par MetalFX en une seule passe et coupe la seconde passe de présentation (~3 ms GPU gagnés)."))
        } else {
            lines.append(String(localized: "Dessine en plus petit puis agrandit : plus fluide, un peu moins net."))
        }
        if mode == "metalfx_auto", scale == nil {
            // no fixed size: nothing to print
        } else if let scale, mode != nil, mode != "off" {
            let size = pct(scale)
            lines.append(String(localized: "3D rendue à \(size) % de la taille du jeu, pour les jeux qui acceptent une taille de rendu."))
        }
        return LocalizedStringKey(lines.joined(separator: "\n"))
    }

    /// A MetalFX mode with a fixed scale (`qualité`, `équilibré`, `perf.`) drops any prior custom `render_scale`;
    /// `metalfx_game`, `metalfx_auto`, and `off` keep the user's custom 3D render scale.
    private func modeChosen() {
        if let chosen = GameSettingsFile.value(id, "upscaler"),
           GameSettingsFile.modeScale[chosen] != nil {
            GameSettingsFile.remove(id, keys: ["render_scale"])
        }
        refresh += 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TVLayout.size(10, tv: 20)) {
            SectionLabel(title: "Réglages de ce jeu")
            if id.isEmpty {
                Text("Ce fichier n'a pas d'identifiant de titre : ses réglages ne peuvent pas être enregistrés.").font(Theme.body(TVLayout.size(12, tv: 21))).foregroundStyle(Theme.warn)
            } else {
                GroupCard {
                    VStack(alignment: .leading, spacing: TVLayout.size(16, tv: 30)) {
                        ProfilePicker(id: id, refresh: $refresh)
                        row("Images par seconde", caption: inGame(.fpsCap), key: "fps", fallback: "auto",
                            [("auto", "Du jeu"), ("30", "30")] + (GameSettingsFile.supports40(id) ? [("40", "40")] : []) + [("60", "60")])
                        row("Upscaling MetalFX", caption: upscalerCaption(), key: "upscaler", fallback: "off",
                            implied: { GameSettingsFile.metalFXImpliedByFramegen(id) }, after: modeChosen,
                            [("off", "Aucun"), ("metalfx_quality", "Qualité"), ("metalfx_balanced", "Équil."), ("metalfx_performance", "Perf."), ("metalfx_game", "Du jeu")]
                                + (GameSettingsFile.supportsDynamicResolution(id) ? [("metalfx_auto", "Auto")] : []))
                        row("Mode de la console", caption: inGame(.consoleMode), key: "mode", fallback: "auto", [("auto", "Auto"), ("handheld", "Portable"), ("docked", "Dock")])
                        GameLanguagePicker(id: id)
                        row("Cadrage de l'image", caption: inGame(.pictureFit), key: "picture", fallback: "fit", [("fit", "Ajustée"), ("fill", "Remplie")])
                        row("Afficher les images par seconde", key: "show_fps", fallback: "1", [("0", "Non"), ("1", "Oui")])
                        // No phone haptics on a television: the row is meaningless there.
                        if !DeviceCompat.isTV {
                            row("Vibrations (Haptics)", caption: inGame(.rumble),
                                key: "phone_haptics", fallback: "1",
                                [("1", "Activées"), ("0", "Coupées")])
                        }
                        row("Multijoueur local", caption: "Joue avec d'autres appareils sur le même Wi-Fi (modes LAN et sans fil local du jeu). iOS demande l'accès au réseau local au lancement du jeu.",
                            key: "lan_play", fallback: "0",
                            [("0", "Non"), ("1", "Oui")])
                    }
                    .padding(TVLayout.size(16, tv: 34))
                    Hairline()
                    Button { withAnimation(.easeInOut(duration: 0.2)) { advancedOpen.toggle() } } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Avancé").font(Theme.display(TVLayout.size(16, tv: 28), .semibold)).foregroundStyle(Theme.text)
                                Text("Qualité 3D, shaders, mémoire et cadence").font(Theme.body(TVLayout.size(12, tv: 22))).foregroundStyle(Theme.muted)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: advancedOpen ? "chevron.up" : "chevron.down").font(.system(size: TVLayout.size(12, tv: 28), weight: .semibold)).foregroundStyle(Theme.dim)
                        }
                        .padding(.horizontal, TVLayout.size(16, tv: 34)).padding(.vertical, TVLayout.size(13, tv: 26)).contentShape(Rectangle())
                    }
                    .tvPlayerButtonStyle()
                    .padding(.horizontal, TVLayout.size(0, tv: 20)).padding(.vertical, TVLayout.size(0, tv: 10))
                    .accessibilityIdentifier("game-settings-advanced")
                    if advancedOpen {
                        Hairline()
                        advancedSection
                    }
                    Hairline()
                    Button { withAnimation(.easeInOut(duration: 0.2)) { experimentalOpen.toggle() } } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Expérimental").font(Theme.display(TVLayout.size(16, tv: 28), .semibold)).foregroundStyle(Theme.warn)
                                Text("Profils Turbo/CoolBoost, FrameGen, Metal 4, format large").font(Theme.body(TVLayout.size(12, tv: 22))).foregroundStyle(Theme.muted)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: experimentalOpen ? "chevron.up" : "chevron.down").font(.system(size: TVLayout.size(12, tv: 28), weight: .semibold)).foregroundStyle(Theme.dim)
                        }
                        .padding(.horizontal, TVLayout.size(16, tv: 34)).padding(.vertical, TVLayout.size(13, tv: 26)).contentShape(Rectangle())
                    }
                    .tvPlayerButtonStyle()
                    .padding(.horizontal, TVLayout.size(0, tv: 20)).padding(.vertical, TVLayout.size(0, tv: 10))
                    .accessibilityIdentifier("game-settings-experimental")
                    if experimentalOpen {
                        Hairline()
                        experimentalSection
                    }
                }
                .id(refresh)
                comparisonBlock
                adviceBlock
                Text("Les réglages s'appliquent au prochain lancement du jeu.").font(Theme.body(TVLayout.size(11, tv: 20))).foregroundStyle(Theme.dim)
            }
        }
        .onAppear {
            vm.loadIfNeeded(id: id)
            advice = QualityAdvisor.recommend(for: id)
            // which engine entry points exist: the captions say « en direct », « au prochain lancement » or « non exporté par ce moteur »
            HostSurfaceProbe.refresh { _, _ in capsProbe += 1 }
            loadHistory()
        }
        .onChange(of: refresh) { _, _ in advice = QualityAdvisor.recommend(for: id) }
    }

    /// How the setting changes during a game with the engine examined (`HostCapabilities`): never « ça marche », only what is known.
    private func inGameText(_ s: HostCapabilities.Setting) -> String {
        _ = capsProbe
        return String(localized: "Pendant une partie : \(InGameLiveBridge.availability(s).label)")
    }

    // MARK: Réglages mesurés

    private func loadHistory() {
        let tid = id
        let docs = Engine.documents
        Task.detached(priority: .utility) {
            let h = SessionHistory.load(titleID: tid, documents: docs)
            let a = SessionHistory.answered(titleID: tid, documents: docs)
            await MainActor.run { history = h; answered = a }
        }
    }

    private static func settingText(_ v: String?) -> String { v ?? String(localized: "profil") }

    private static func thermalText(_ raw: Int) -> String {
        switch raw {
        case 0: return String(localized: "Nominal")
        case 1: return String(localized: "Correct")
        case 2: return String(localized: "Sérieux")
        default: return String(localized: "Critique")
        }
    }

    private static func signed(_ v: Double) -> String { (v >= 0 ? "+" : "−") + String(format: "%.1f", abs(v)) }

    /// « Garder / Revenir »: the last session against the one before the change, measured, refused when the comparison would not be the
    /// settings' (`SessionHistory.compare`); and the battery drain measured per frame cap.  Nothing is written without a tap.
    @ViewBuilder private var comparisonBlock: some View {
        let result = SessionHistory.compare(history)
        let battery = SessionHistory.batteryByFps(history)
        VStack(alignment: .leading, spacing: 8) {
            switch result {
            case .success(let c) where !SessionHistory.isAnswered(c, by: answered):
                Text(c.after.trial != nil ? String(localized: "Essai mesuré : \(c.after.trial ?? "")") : String(localized: "Depuis ton changement"))
                    .font(Theme.body(TVLayout.size(15, tv: 26), .semibold)).foregroundStyle(Theme.text)
                ForEach(c.changes, id: \.key) { ch in
                    Text(verbatim: "\(ch.key) : \(Self.settingText(ch.from)) → \(Self.settingText(ch.to))").font(Theme.body(TVLayout.size(12, tv: 21), .medium)).foregroundStyle(Theme.muted)
                }
                Text(String(localized: "Images par seconde : \(String(format: "%.1f", c.before.avgFps)) → \(String(format: "%.1f", c.after.avgFps)) (\(Self.signed(c.fpsDelta)))"))
                    .font(Theme.body(TVLayout.size(12, tv: 21))).foregroundStyle(Theme.muted)
                if let g = c.gpuDelta, let b = c.before.avgGpuMs, let a = c.after.avgGpuMs {
                    Text(String(localized: "GPU : \(String(format: "%.1f", b)) → \(String(format: "%.1f", a)) ms (\(Self.signed(g)))")).font(Theme.body(TVLayout.size(12, tv: 21))).foregroundStyle(Theme.muted)
                }
                Text(String(localized: "Chaleur max : \(Self.thermalText(c.before.peakThermalRaw)) → \(Self.thermalText(c.after.peakThermalRaw))"))
                    .font(Theme.body(TVLayout.size(12, tv: 21))).foregroundStyle(Theme.muted)
                if let bd = c.batteryDelta, let a = SessionHistory.batteryPerHour(c.after), let b = SessionHistory.batteryPerHour(c.before) {
                    Text(String(localized: "Batterie : \(String(format: "%.0f", b)) → \(String(format: "%.0f", a)) %/h (\(Self.signed(bd)))")).font(Theme.body(TVLayout.size(12, tv: 21))).foregroundStyle(Theme.muted)
                } else {
                    Text("Batterie : non mesurée (il faut deux parties d'au moins 15 min sur batterie).").font(Theme.body(TVLayout.size(11, tv: 20))).foregroundStyle(Theme.dim)
                }
                Text("Deux parties seulement : la scène jouée compte autant que le réglage.").font(Theme.body(TVLayout.size(11, tv: 20))).foregroundStyle(Theme.dim)
                HStack(spacing: 10) {
                    CapsuleButton(title: "Garder", symbol: "checkmark", kind: .secondary, height: TVLayout.size(40, tv: 72), font: TVLayout.size(14, tv: 23)) { answer(c, revert: false) }
                    CapsuleButton(title: "Revenir", symbol: "arrow.uturn.backward", kind: .secondary, height: TVLayout.size(40, tv: 72), font: TVLayout.size(14, tv: 23)) { answer(c, revert: true) }
                }
            case .failure(.tooShort):
                Text("Comparaison en attente : il faut une partie d'au moins 90 s avant et après le changement.").font(Theme.body(TVLayout.size(11, tv: 20))).foregroundStyle(Theme.dim)
            case .failure(.otherBuild):
                Text("Pas de comparaison : le jeu a été reconstruit entre les deux parties (mise à jour ou autre moteur).").font(Theme.body(TVLayout.size(11, tv: 20))).foregroundStyle(Theme.dim)
            case .failure(.otherMods):
                Text("Pas de comparaison : les mods ont changé entre les deux parties.").font(Theme.body(TVLayout.size(11, tv: 20))).foregroundStyle(Theme.dim)
            default:
                EmptyView()
            }
            if !battery.isEmpty {
                let parts = battery.map { b in
                    let cap = b.fps == "auto" ? String(localized: "fps du jeu") : String(localized: "\(b.fps) i/s")
                    return String(localized: "\(cap) ≈ \(String(format: "%.0f", b.perHour)) %/h (n = \(b.sessions))")
                }
                Text(String(localized: "Batterie mesurée sur tes parties : \(parts.joined(separator: " · "))")).font(Theme.body(TVLayout.size(11, tv: 20))).foregroundStyle(Theme.dim)
            }
        }
    }

    private func answer(_ c: SessionHistory.Comparison, revert: Bool) {
        if revert {
            // the « before » session's configuration as it was, profile included; the cosmetic rows stay as they are now
            var rows = SessionHistory.comparableSettings(c.before.settings)
            for (k, v) in GameSettingsFile.allExplicitRows(id) where SessionHistory.cosmeticKeys.contains(k) { rows[k] = v }
            let ok = GameSettingsFile.replaceAll(id, basePreset: rows["DM_PRESET"] ?? GameSettingsFile.preset(id), rows: rows)
            feedback = ok ? (String(localized: "Réglages d'avant remis : ils s'appliquent au prochain lancement."), true)
                          : (String(localized: "Les réglages d'avant n'ont pas pu être écrits."), false)
            refresh += 1
        } else {
            feedback = (String(localized: "Réglages gardés."), true)
        }
        SessionHistory.setAnswered(c, titleID: id, documents: Engine.documents)
        answered = SessionHistory.Answer(c)
    }

    private func inGame(_ s: HostCapabilities.Setting) -> LocalizedStringKey {
        LocalizedStringKey(inGameText(s))
    }

    private func subHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(Theme.body(TVLayout.size(11, tv: 20), .semibold))
            .foregroundStyle(gameAccent)
            .textCase(.uppercase)
            .padding(.top, 4)
    }

    private var psoNoWaitSelection: Binding<String> {
        Binding(
            get: {
                MergedSettings.PsoNoWaitMode.read(
                    psoNoWait: GameSettingsFile.effective(id, "pso_nowait")?.value,
                    psoNoWaitMs: GameSettingsFile.effective(id, "pso_nowait_ms")?.value
                ).rawValue
            },
            set: { raw in
                guard let mode = MergedSettings.PsoNoWaitMode(rawValue: raw) else { return }
                let plan = MergedSettings.PsoNoWaitMode.write(mode)
                if !plan.remove.isEmpty { GameSettingsFile.remove(id, keys: plan.remove) }
                for (k, v) in plan.set { GameSettingsFile.set(id, k, v) }
                refresh += 1
            }
        )
    }

    private var presentLatencySelection: Binding<String> {
        Binding(
            get: {
                MergedSettings.PresentLatencyMode.read(
                    presentSnap: GameSettingsFile.effective(id, "present_snap")?.value,
                    lowLatency: GameSettingsFile.effective(id, "low_latency")?.value
                ).rawValue
            },
            set: { raw in
                guard let mode = MergedSettings.PresentLatencyMode(rawValue: raw) else { return }
                let plan = MergedSettings.PresentLatencyMode.write(mode)
                if !plan.remove.isEmpty { GameSettingsFile.remove(id, keys: plan.remove) }
                for (k, v) in plan.set { GameSettingsFile.set(id, k, v) }
                refresh += 1
            }
        )
    }

    private var coolBoostSelection: Binding<String> {
        Binding(
            get: {
                MergedSettings.CoolBoostMode.read(
                    coolboost: GameSettingsFile.effective(id, "coolboost")?.value,
                    qosMap: GameSettingsFile.effective(id, "qos_map")?.value
                ).rawValue
            },
            set: { raw in
                guard let mode = MergedSettings.CoolBoostMode(rawValue: raw) else { return }
                let plan = MergedSettings.CoolBoostMode.write(mode)
                if !plan.remove.isEmpty { GameSettingsFile.remove(id, keys: plan.remove) }
                for (k, v) in plan.set { GameSettingsFile.set(id, k, v) }
                refresh += 1
            }
        )
    }

    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            subHeader("Qualité & 3D")
            row("Taille de la 3D", caption: "Fixe la taille du rendu 3D, avec ou sans MetalFX (un mode MetalFX la fixe déjà, et ce réglage l'emporte s'il est posé après). Pour les jeux qui acceptent une taille de rendu.",
                key: "render_scale", fallback: "auto", after: { refresh += 1 },
                [("auto", "Auto"), ("0.75", "75 %"), ("0.67", "67 %"), ("0.5", "50 %"), ("0.4", "40 %"), ("0.33", "33 %")])
            if GameSettingsFile.supportsSwitch2(id) {
                row("Échelle graphique Switch 2", caption: "Réduit le budget GPU natif des jeux Switch 2 (80 % ou Éco) : moins de bande passante mémoire et de chauffe.",
                    key: "gfx_scale", fallback: "0", [("0", "100 %"), ("1", "80 %"), ("2", "Éco")])
            }
            row("Textures réduites", caption: "Saute les plus grandes versions des textures (un à trois niveaux) : moins de mémoire, moins de netteté.",
                key: "mip_skip", fallback: "off", [("off", "Non"), ("1", "1 niveau"), ("2", "2 niveaux"), ("3", "3 niveaux")])
            row("Détail des textures (LOD)", caption: "Décale les textures 3D vers des niveaux plus légers : moins de bande passante GPU et de chauffe.",
                key: "lod_bias", fallback: "auto", [("auto", "Auto"), ("0", "Normal"), ("0.5", "+0,5"), ("1.0", "+1"), ("2.0", "+2")])
            row("Filtrage anisotrope", caption: "Rend les sols et textures en angle rasant beaucoup plus nets pour un coût GPU quasi nul sur Apple Silicon (ignore le pixel art et les ombres).",
                key: "aniso", fallback: "auto", after: {
                    if let v = GameSettingsFile.value(id, "aniso"), v != "auto" {
                        GameSettingsFile.remove(id, keys: ["aniso_cap"])
                    }
                    refresh += 1
                }, [("auto", "Auto"), ("4", "4×"), ("8", "8×"), ("16", "16×")])
            row("Netteté (RCAS)", caption: LocalizedStringKey(String(localized: "Accentue les détails de l'image finale (filtre RCAS 5 taps, compatible MetalFX) sans flou sur les zones plates.") + "\n" + inGameText(.sharpness)),
                key: "present_sharp", fallback: "0", [("0", "Non"), ("0.25", "Légère"), ("0.5", "Moyenne"), ("0.75", "Forte"), ("1.0", "Max")])
            if vm.supportsUnreal {
                row("Pool textures Unreal Engine", caption: "Uniquement pour les jeux Unreal Engine (sans effet ailleurs) : agrandit r.Streaming.PoolSize pour éviter les textures floues. Prudence au-delà de 512–768 Mo sur iPhone 8 Go.",
                    key: "ue_tex_pool", fallback: "auto", [("auto", "Auto"), ("0", "Jeu"), ("512", "512 Mo"), ("768", "768 Mo"), ("1024", "1 Go")])
                row("Distance d'affichage (Unreal)", caption: "Uniquement pour les jeux Unreal Engine : réduit la distance de vue, le feuillage et les ombres (sans effet ailleurs).",
                    key: "ue_view_distance", fallback: "auto", [("auto", "Auto"), ("0.4", "40 %"), ("0.6", "60 %"), ("0.8", "80 %"), ("1.0", "100 %")])
                row("Textures distantes (Unreal)", caption: "Uniquement pour les jeux Unreal Engine : règle r.MipMapLODBias pour alléger les textures.",
                    key: "ue_lod_bias", fallback: "auto", [("auto", "Auto"), ("0", "Jeu"), ("1", "+1"), ("2", "+2")])
            }

            subHeader("Shaders & Mémoire")
            if !ExportedGame.isPlayer {
                row("Shaders manquants en partie", caption: "Quand un shader n'a pas été préparé : attendre sa traduction, continuer sans lui, ou ne rien traduire.",
                    key: "DM_LIVE_SHADERS", fallback: "pause", [("pause", "Attendre"), ("skip", "Continuer"), ("off", "Aucun")])
            }
            row("Préparation pendant la partie", caption: "Prépare en arrière-plan les shaders qui vont servir. « Vus » ne prépare que ceux de cet \(DeviceCompat.deviceWord).",
                key: "prewarm", fallback: "auto", [("auto", "Auto"), ("off", "Aucune"), ("user", "Vus"), ("low", "Douce"), ("fast", "Rapide")])
            row("Pré-chargement des shaders", caption: "Activé : charge les bibliothèques en arrière-plan dès qu'une scène se crée. Coupé : économise CPU et RAM au lancement (utile sur les gros jeux).",
                key: "shader_prefetch", fallback: "auto", [("auto", "Auto"), ("1", "Activé"), ("0", "Coupé")])
            row("Pré-compilation au lancement", caption: "Part des pipelines compilés avant la première image (écran de progression). « 5 % » ou « 8 % » évite le figeage écran noir sur les vidéos d'intro des gros jeux comme Ocarina of Time.",
                key: "pso_head", fallback: "auto", [("auto", "Auto"), ("5", "5 %"), ("8", "8 %")])
            Segmented(
                label: "Compilation sans blocage",
                caption: "Auto : l'app choisit pour ce jeu (elle attend les pipelines, sauf pour les très grosses listes de shaders). 16 / 33 / 50 ms : l'image continue sans figer pendant qu'un pipeline compile, avec ce budget par image ; un dessin peut manquer le temps de la compilation.",
                options: [("off", "Non"), ("auto", "Auto"), ("16", "16 ms"), ("33", "33 ms"), ("50", "50 ms")],
                selection: psoNoWaitSelection
            )
            row("Mode mémoire GPU basse (anti-Jetsam)", caption: "Réduit les buffers d'upload (8/16 Mo), libère les cibles inutilisées au bout d'1 s et limite à 2 allocators. Très recommandé si tu actives Metal 4 ou si un gros jeu ferme par manque de RAM.",
                key: "low_memory", fallback: "auto", [("auto", "Auto"), ("1", "Activé"), ("0", "Non")])

            subHeader("Cadence & Latence")
            row("Rattrapage de cadence (Payback)", caption: "Coupé : après une frame lente, le jeu n'accélère pas brutalement pour rattraper le retard (supprime les micro-saccades à 30 images/s sur Ocarina of Time).",
                key: "fps_payback", fallback: "on", [("on", "Activé"), ("off", "Coupé")])
            Segmented(
                label: "Présentation & latence",
                caption: "Fluide (3×) lisse les mouvements (+1 frame de latence). Basse / Min 1f réduit le délai commandes → écran (~16 ms à 60 i/s).",
                options: [("auto", "Auto"), ("smooth", "Fluide (3×)"), ("low", "Basse"), ("min", "Min 1f")],
                selection: presentLatencySelection
            )
            row("Bridage thermique 30 FPS", caption: "Par défaut, iOS/moteur verrouille à 30 FPS dès que l'\(DeviceCompat.deviceWord) chauffe (état sérieux). « Coupé » lève ce bridage pour garder 40/60 FPS si tu joues avec un ventilateur MagSafe.",
                key: "thermal_cap", fallback: "auto", [("auto", "Auto"), ("1", "Activé"), ("0", "Coupé")])
            if GameSettingsFile.supportsDynamicResolution(id) {
                row("Lissage de résolution", caption: "Nombre d'images par seconde de montée/descente progressive pour la résolution dynamique (0 = immédiat).",
                    key: "res_trickle", fallback: "auto", [("auto", "Auto"), ("0", "0"), ("1", "1"), ("2", "2"), ("4", "4")])
            }
        }
        .padding(TVLayout.size(16, tv: 34))
    }

    private var experimentalSection: some View {
        let currentPreset = GameSettingsFile.value(id, "DM_PRESET") ?? GameSettingsFile.defaultPreset(for: id)
        let cols = Array(repeating: GridItem(.flexible(), spacing: TVLayout.size(8, tv: 18)), count: DeviceCompat.isTV ? 4 : 2)
        return VStack(alignment: .leading, spacing: 16) {
            Label("Options expérimentales ou à gain non mesuré : peuvent provoquer des artefacts, ralentir le jeu ou augmenter la chauffe.",
                  systemImage: "exclamationmark.triangle.fill")
                .font(Theme.body(TVLayout.size(11, tv: 20), .medium))
                .foregroundStyle(Theme.warn)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.warn.opacity(0.12)))

            LazyVGrid(columns: cols, spacing: TVLayout.size(8, tv: 18)) {
                ForEach(ProfilePicker.experimentalProfiles, id: \.key) { p in
                    let on = currentPreset == p.key
                    Button {
                        let clearKeys = Set(GameSettingsFile.presetRows(currentPreset, for: id).keys)
                            .union(GameSettingsFile.presetRows(p.key, for: id).keys)
                        GameSettingsFile.remove(id, keys: Array(clearKeys))
                        GameSettingsFile.set(id, "DM_PRESET", p.key)
                        refresh += 1
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.title).font(Theme.body(TVLayout.size(13, tv: 24), .semibold)).foregroundStyle(on ? Theme.warn : Theme.text)
                            Text(p.line).font(Theme.body(TVLayout.size(10, tv: 19))).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, minHeight: TVLayout.size(52, tv: 150), alignment: .topLeading)
                        .padding(.horizontal, TVLayout.size(10, tv: 20)).padding(.vertical, TVLayout.size(8, tv: 18))
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(on ? Theme.warn.opacity(0.14) : Theme.ground))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(on ? Theme.warn.opacity(0.7) : Theme.line))
                    }
                    .tvPlayerButtonStyle(cornerRadius: 16)
                    .accessibilityIdentifier("profile-\(p.key)")
                }
            }

            row("Frame generation", caption: "Double la fluidité (30 → 60 ou 60 → 120 images/s sur écran 120 Hz) en interpolant une image intermédiaire.",
                key: "framegen", fallback: "off", [("off", "Aucune"), ("on", "2× Qualité"), ("perf", "2× Perf."), ("ultra", "2× Ultra")])
            if !ExportedGame.isPlayer {
                row("Format large (Widescreen)",
                    caption: "Étend le ratio 16:9 natif vers un format plus large (expérimental, selon le jeu). Nécessite de reconstruire le jeu (étape 2).",
                    key: "widescreen_aspect", fallback: "off",
                    [("off", "Non"), ("16:10", "16:10"), ("19.5:9", "19.5:9"), ("21:9", "21:9")])
            }
            row("Pipelines Metal 4 (expérimental)", caption: "« Bases » active les bases Metal 4 (~4 µs) et l'archive disque illimitée sans reconstruire le jeu. « Complet » ajoute les shaders hybrides anti-stutter (nécessite l'option build « Shaders hybrides Metal 4 »). Empreinte RAM plus élevée : risque d'arrêt Jetsam sur les gros jeux.",
                key: "pso_mtl4", fallback: "auto", [("auto", "Auto"), ("bases", "Bases"), ("full", "Complet"), ("off", "Non")])
            row("Mémoire GPU économisée (expérimental)", caption: "Garde certaines cibles de rendu hors de la mémoire. Peut abîmer l'image : à n'essayer qu'en cas de manque de mémoire.",
                key: "memless", fallback: "0", [("0", "Non"), ("1", "Oui")])
            Segmented(
                label: "CoolBoost & cœurs éco",
                caption: "Réduit l'attente active des threads. « Cœurs éco » (DM_QOS_MAP) peut ralentir le jeu à chaud (mesuré : 0,58× à l'état thermique sérieux).",
                options: [("off", "Non"), ("balanced", "Équilibré"), ("max", "Max Éco"), ("qos", "Cœurs éco")],
                selection: coolBoostSelection
            )
            row("Ignorer textures libérées (expérimental)", caption: "Expérimental, gain non mesuré : évite de recréer les textures libérées par le jeu. Peut causer des artefacts.",
                key: "skip_retired", fallback: "0", [("0", "Non"), ("1", "Oui")])
            let rows = GameSettingsFile.allEffectiveRows(id)
            let feats = vm.gfxFeatures
            if feats.shadows || (rows["skip_shadows"] ?? "0") != "0" {
                row("Ombres dynamiques (expérimental)", caption: "Réduit la fréquence (1/2, 1/3) ou coupe les passes d'ombres profondeur carrées (≥ 512×512) pour alléger le GPU.",
                    key: "skip_shadows", fallback: "0", [("0", "Auto"), ("rate2", "1/2"), ("rate3", "1/3"), ("1", "Off")])
            }
            if feats.trilinear || (rows["no_trilinear"] ?? "0") != "0" {
                row("Filtrage bilinéaire (sans trilinéaire)", caption: "Expérimental : force le filtrage mipmap Nearest sur les surfaces 3D pour diviser par 2 les lectures de textures.",
                    key: "no_trilinear", fallback: "0", [("0", "Non"), ("1", "Oui")])
            }
            if feats.aniso || (rows["aniso_cap"] ?? "auto") != "auto" {
                row("Plafond d'anisotropie (expérimental)", caption: "Expérimental : limite l'anisotropie maximale des textures 3D pour réduire la bande passante mémoire.",
                    key: "aniso_cap", fallback: "auto", after: {
                        if let v = GameSettingsFile.value(id, "aniso_cap"), v != "auto" {
                            GameSettingsFile.remove(id, keys: ["aniso"])
                        }
                        refresh += 1
                    }, [("auto", "Jeu"), ("2", "2×"), ("1", "1×")])
            }
            if feats.tess || (rows["skip_tess"] ?? "0") != "0" {
                row("Ignorer la tessellation (expérimental)", caption: "Expérimental : ignore les passes de tessellation (herbe, neige, déformation) pour éviter les pics GPU.",
                    key: "skip_tess", fallback: "0", [("0", "Non"), ("1", "Oui")])
            }
            if feats.geo || (rows["skip_geo"] ?? "0") != "0" {
                row("Ignorer les geometry shaders (expérimental)", caption: "Expérimental : ignore les geometry shaders émulés sur Metal (particules, fourrure, géométrie procédurale).",
                    key: "skip_geo", fallback: "0", [("0", "Non"), ("1", "Oui")])
            }
            if feats.bloom || (rows["skip_bloom"] ?? "0") != "0" {
                row("Couper le Bloom / Glow HDR (expérimental)", caption: "Expérimental : saute les passes HDR flottantes basse résolution (bloom, lueur) tout en protégeant l'auto-exposition.",
                    key: "skip_bloom", fallback: "0", [("0", "Non"), ("1", "Oui")])
            }
            if feats.cubemap || (rows["skip_cubemap"] ?? "0") != "0" {
                row("Ignorer les réflexions cubemap (expérimental)", caption: "Expérimental : ignore la mise à jour des sondes cubemap dynamiques chaque image.",
                    key: "skip_cubemap", fallback: "0", [("0", "Non"), ("1", "Oui")])
            }
            row("Maintien de cadence (FPS Hold)", caption: "Expérimental, gain non mesuré : tente de lisser les chutes sous le plafond de cadence.",
                key: "fps_hold", fallback: "1", [("1", "Oui"), ("0", "Non")])
            if !feats.hasRuntimeFile {
                Text("Lancez le jeu une fois pour détecter automatiquement ses effets GPU compatibles (bloom, cubemaps, ombres, tessellation…).")
                    .font(Theme.body(TVLayout.size(11, tv: 20)))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
        }
        .padding(TVLayout.size(16, tv: 34))
    }

    @ViewBuilder private var adviceBlock: some View {
        if let advice {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "sparkles").font(.system(size: TVLayout.size(15, tv: 26), weight: .medium)).foregroundStyle(gameAccent).frame(width: TVLayout.size(22, tv: 36))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(advice.title).font(Theme.body(TVLayout.size(15, tv: 26), .semibold)).foregroundStyle(Theme.text)
                        Text(advice.detail).font(Theme.body(TVLayout.size(12, tv: 21))).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                Text("C'est un essai : après une partie d'au moins 90 s, l'app compare avec la précédente et te propose de garder ou de revenir.")
                    .font(Theme.body(TVLayout.size(11, tv: 20))).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
                CapsuleButton(title: "Essayer ce conseil", symbol: "checkmark", kind: .secondary, height: TVLayout.size(40, tv: 72), font: TVLayout.size(14, tv: 23)) {
                    let line = QualityAdvisor.apply(advice, to: id)
                    let wrote = advice.rows.allSatisfy { GameSettingsFile.value(id, $0.key) == $0.value }
                    if wrote {
                        SessionHistory.setTrial(advice.rows.map { "\($0.key)=\($0.value)" }.joined(separator: " "), titleID: id, documents: Engine.documents)
                    }
                    feedback = (wrote ? line : String(localized: "Le conseil n'a pas pu être écrit : le dossier du jeu est inaccessible."), wrote)
                    refresh += 1
                }
                .accessibilityIdentifier("advice-apply")
            }
            .padding(TVLayout.size(16, tv: 34))
            .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.surface))
        }
        if let feedback {
            Label(feedback.text, systemImage: feedback.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(Theme.body(TVLayout.size(12, tv: 21), .medium)).foregroundStyle(feedback.ok ? Theme.ok : Theme.error)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

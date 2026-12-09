import SwiftUI

/// Réglages › Export IPA: the signature an export proposes first (docs/EXPORT-LIVECONTAINER.md).
///
/// Ad hoc is the default: LiveContainer signs every executable of an imported IPA again with its own certificate (and
/// ignores the entitlements of the IPA), SideStore and AltStore do the same at install, so an ad hoc IPA is what they all
/// expect.  The app's certificate is for an IPA that must carry the signature of the identity this app holds
/// (Réglages › Certificat); it falls back to ad hoc, said so, while no .p12 is imported.
enum ExportSettings {
    enum Signing: String, CaseIterable, Identifiable {
        case adhoc, certificate
        var id: String { rawValue }
        var title: String {
            switch self {
            case .adhoc: String(localized: "Ad hoc (sans certificat)")
            case .certificate: String(localized: "Certificat de l'app (.p12)")
            }
        }
    }

    /// The platform an export is built for: the sheet's choice, per export (not a kept setting). A tvOS export is a
    /// standard tvOS package (`IBUILDER_EXPORT_TARGET_TVOS`): sideloaded on the Apple TV itself or loaded by TVContainer;
    /// this app stays an iPhone/iPad app either way.
    enum Platform: String, CaseIterable, Identifiable {
        case ios, tvos
        var id: String { rawValue }
    }

    static let signingKey = "exportSigningMode"

    static var signing: Signing {
        get { Signing(rawValue: UserDefaults.standard.string(forKey: signingKey) ?? "") ?? .adhoc }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: signingKey) }
    }

    /// 1 when the Keychain holds an imported .p12 (what `gameapp_identity_status` answers: 0 none, 1 holding one).
    static var identityPresent: Bool {
        var len = 0
        return gameapp_identity_status(&len) == 1
    }
}

struct ExportSigningCard: View {
    @AppStorage(ExportSettings.signingKey) private var raw = ExportSettings.Signing.adhoc.rawValue
    @State private var identity = ExportSettings.identityPresent

    var body: some View {
        Theme.card(
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Export IPA", caption: "signature par défaut")
                ForEach(ExportSettings.Signing.allCases) { mode in
                    let unavailable = mode == .certificate && !identity
                    Button {
                        raw = mode.rawValue
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: raw == mode.rawValue ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(raw == mode.rawValue ? Theme.tint : Theme.dim)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(mode.title).font(.hyper(13, .medium)).foregroundStyle(unavailable ? Theme.dim : Theme.text)
                                Text(mode == .adhoc
                                     ? "Recommandé pour LiveContainer, SideStore, AltStore : ils resignent tout."
                                     : (identity ? "Chaque exécutable est signé avec le .p12 importé." : "Aucun .p12 importé : Réglages › Certificat. L'export le demandera."))
                                    .font(.hyper(10)).foregroundStyle(Theme.dim)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("export-signing-\(mode.rawValue)")
                }
                Text("L'IPA exporté est cette app devenue le lecteur d'un jeu (identifiant dev.ibuildernx.game.<id>). Sa signature ne change rien dans LiveContainer, qui la remplace par la sienne.")
                    .font(.hyper(11)).foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            })
            .onAppear { identity = ExportSettings.identityPresent }
            .onReceive(NotificationCenter.default.publisher(for: .identityDidChange)) { _ in identity = ExportSettings.identityPresent }
    }
}

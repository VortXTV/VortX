import SwiftUI

/// "Import from Nuvio" - lets a Nuvio user bring the Stremio-compatible add-on(s) they already use in
/// Nuvio into VortX. This importer uses the shared Stremio add-on protocol, not Nuvio's account service.
/// Paste manifest URL(s) already configured in Nuvio; this does not import a Nuvio account, watch
/// history or collection layout. VortX keeps its own account and add-on list (see SyncSettingsView).
///
/// Mirrors StremioImportView's batch-install card: same copy shape, same CoreBridge.installAddonConfirmed path
/// (manifest.json suffixing, already-installed dedupe, AddonURLGuard SSRF validation), same success/failure
/// summary. It has no sign-in card because Nuvio account connection is not implemented here.
/// VortX keeps NO curated third-party add-on list: the user brings their own manifest URL, never a bundled
/// one.
///
/// Cross-platform (iPhone / iPad / Mac / Apple TV): reached from IntegrationsSettingsView's Nuvio card,
/// which both the iOS and tvOS settings screens push to, so both surfaces get it by construction.
struct NuvioImportView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Text("Import from Nuvio").screenTitleStyle()

                card {
                    Text("Import using add-on links").font(Theme.Typography.cardTitle)
                        .foregroundStyle(Theme.Palette.textPrimary)
                    Text("Paste the Stremio-compatible add-on links you use in Nuvio to bring their catalogs and streams into VortX. This import does not connect your Nuvio account or copy its watch history and collection layout. VortX keeps its own account and add-on list.")
                        .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                }

                card {
                    Text("Add your Nuvio add-ons").font(Theme.Typography.cardTitle)
                        .foregroundStyle(Theme.Palette.textPrimary)
                    AddonManifestBatchForm()
                }
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
    }

    @ViewBuilder private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) { content() }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vortxSettingsCard()
    }
}

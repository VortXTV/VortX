import SwiftUI

// Signature stubs for the Live TV list screens in scripts/test-live-guide-views.sh, on top of
// ForYouViewStubs.swift, NetworkShareViewStubs.swift and LiveGuideViewStubs.swift. Each mirrors the real
// declaration's name, labels and shape; behavior is irrelevant.

extension Theme.Palette { static let hairline = Color.gray }

struct CoreDescriptor {
    struct Manifest {
        struct Catalog {
            let type: String
            let id: String
            var permitsHome = true
            var onDemandAllowance = CoreMeta.LiveAllowance()
        }
        let name: String
        let catalogs: [Catalog]
        var types: [String]?
        var idPrefixes: [String]?
        var resources: [CoreManifestResource]? = try? JSONDecoder().decode(
            [CoreManifestResource].self, from: Data(#"["meta","stream"]"#.utf8))
    }
    var manifest: Manifest
    var onDemandAllowance: CoreMeta.LiveAllowance?
    let transportUrl: String
    var providesMeta: Bool { (manifest.resources ?? []).contains { $0.name == "meta" } }
    var providesStreams: Bool { (manifest.resources ?? []).contains { $0.name == "stream" } }
}

enum CatalogPrefsStore {
    static func hidden() -> Set<String> { [] }
}

extension UserProfile {
    func pinMatches(_ input: String) -> Bool { false }
}

enum ContinueWatchingPreferences {
    static let selectionEpoch: UInt64 = 0
}

extension ProfileStore {
    struct PickerPresentation { var pinChallenge: UUID? }
    func pickerPresentation() -> PickerPresentation { .init() }
    static func activeDisabledAddons() -> Set<String> { [] }
    static func activeIsKids() -> Bool { false }
}

enum VortxNativeCoreFacade {
    struct RegistryBinding: Equatable {
        struct Scope: Equatable { let ownerProfileID: String; let account: String }
        let profileID: String
        let generation: UUID
        let scope: Scope
    }
}


extension CoreBridge {
    var nativeRegistryBinding: VortxNativeCoreFacade.RegistryBinding? { nil }
    struct SearchChoice {
        let explicitOnly: Bool
        func allows(_ type: String) -> Bool { false }
    }
    var installedSearchRevision: UUID { UUID() }
    func installedSearchChoice(for transport: String) -> SearchChoice? { nil }
    var liveBoardRows: [CoreBoardRow] { [] }
    var liveOnDemandRows: [CoreBoardRow] { [] }
    func rawAddonDescriptorsOrdered() -> [[String: Any]] { [] }
    func loadBoardRowNextPage(_ row: CoreBoardRow, retry: Bool = false) {}
    var addons: [CoreDescriptor] { [] }
    func ensureLiveCatalogsLoaded() {}
    func canLoadHomeWatchPage(_ row: CoreBoardRow) -> Bool { false }
    func canChallengeLiveOwner(_ target: PlaybackMutationTarget) -> Bool { false }
    func refreshLiveProtection() {}
    var playerActive: Bool { false }
}

#if os(tvOS)
struct TVTabStackAnchor: View {
    let tab: Int
    var body: some View { Color.clear }
}

let kPosterWidth: CGFloat = 200

@propertyWrapper
struct VisibleCore: DynamicProperty {
    @MainActor init() {}
    @MainActor var wrappedValue: CoreBridge { CoreBridge.shared }
}

final class StremioAccount: ObservableObject { var isSignedIn: Bool { false } }

struct FocusedHero: Hashable {}

extension CoreMeta {
    var focusedHero: FocusedHero { FocusedHero() }
    func stationHero(title: String) -> FocusedHero { FocusedHero() }
}

extension FocusedItemModel {
    func focus(_ hero: FocusedHero) {}
    func seedIfEmpty(_ hero: FocusedHero?) {}
    func resetFocus() {}
    static func configureMetaSources(transportUrls: [String]) {}
}

struct BrowseHeroBackdrop: View {
    @ObservedObject var model: FocusedItemModel
    var detailsTop: CGFloat = 90
    var detailsBottom: CGFloat? = nil
    var body: some View { Color.clear }
}

extension View {
    func heroBottomStrip(height: CGFloat = 470) -> some View { frame(height: height) }
}

struct CoreEmptyState: View {
    let systemImage: String
    let title: String
    let message: String
    var showsSignInButton = false
    var body: some View { Text(title) }
    static var signedOut: CoreEmptyState { CoreEmptyState(systemImage: "person", title: "", message: "") }
}

struct CardFocusStyle: ButtonStyle {
    var scale: CGFloat = 1.08
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

struct FocusReporter: View {
    let onFocus: () -> Void
    var body: some View { Color.clear }
}
#else
struct FeaturedHeroItem: Identifiable, Hashable {
    let id: String
    let type: String
    let name: String
    let backdrop: String?
    let logo: String?
    static func from(meta: CoreMeta) -> FeaturedHeroItem {
        FeaturedHeroItem(id: meta.id, type: meta.type, name: meta.name, backdrop: nil, logo: meta.logo)
    }
}

struct iOSDetailView: View {
    let id: String
    let type: String
    var title: String? = nil
    var seedBackdrop: String? = nil
    var seedLogo: String? = nil
    var body: some View { Text(id) }
}

enum TabScrollKeys { static let live = "vortx.tab.live" }

extension View {
    func scrollToTopAnchor() -> some View { self }
    func scrollToTopOnBump(_ key: String) -> some View { self }
    func popToRootOnBump<Element>(_ key: String, path: Binding<[Element]>) -> some View { self }
    func stremioWordmarkTitle(_ pageTitle: String, isActive: Bool = true, showsPhoneParty: Bool = true) -> some View { self }
}

struct ContentUnavailableViewCompat: View {
    let title: String
    let systemImage: String
    let message: String
    var body: some View { Text(title) }
}
#endif

#if os(macOS)
enum MacBrowseFocus: Hashable {
    case card(rail: String, item: String)
}

extension EnvironmentValues {
    var homeReleaseFocus: FocusState<MacBrowseFocus?>.Binding? { nil }
}
#endif

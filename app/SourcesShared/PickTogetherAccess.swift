import Combine
import Foundation

/// A sheet cannot borrow titles or a detail action from the next viewer. The feedback
/// grant is issued only for an acknowledged, unrestricted viewer, including on this device.
@MainActor final class PickTogetherAccess: ObservableObject, Identifiable {
    private let viewer: RecommendationFeedback.Viewer
    private let navigation: CoreBridge.NativeAcceptedNavigationTarget
    private let region: String
    private var subscriptions = Set<AnyCancellable>()
    @Published private(set) var retired = false
    let titles: [PickTogether.Title]
    let genres: [String]

    init?() {
        let feedback = RecommendationFeedback.shared
        let core = CoreBridge.shared
        let prefs = CatalogPreferences.shared
        guard let viewer = feedback.viewer, let navigation = core.captureNativeAcceptedNavigationTarget(),
              let titles = Self.available() else { return nil }
        self.viewer = viewer
        self.navigation = navigation
        self.region = Self.regionCode
        self.titles = titles
        let counts = titles.reduce(into: [String: Int]()) { counts, title in
            for genre in title.genres { counts[genre, default: 0] += 1 }
        }
        genres = Array(counts.keys.sorted {
            counts[$0] == counts[$1] ? $0 < $1 : counts[$0, default: 0] > counts[$1, default: 0]
        }.prefix(20))

        // Retire synchronously on publication, even when the old value returns before a render.
        func revoke<P: Publisher>(_ publisher: P) where P.Failure == Never {
            publisher.dropFirst().sink { [weak self] _ in self?.retired = true }.store(in: &subscriptions)
        }
        revoke(feedback.$revision)
        // Observe the roster change itself, without interpreting anyone else's profile.
        revoke(ProfileStore.shared.$profiles.map { _ in () })
        revoke(core.$discover)
        revoke(core.$addons)
        revoke(prefs.$regionOverride.removeDuplicates())
        revoke(prefs.$discoverFilters.removeDuplicates())
        revoke(prefs.$hidden.removeDuplicates())
        revoke(HomeCatalogueStore.shared.$revision)
        NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.retired = true }.store(in: &subscriptions)
        guard isCurrent else { return nil }
    }

    private static var regionCode: String {
        CatalogPreferences.shared.regionOverride ?? Locale.autoupdatingCurrent.region?.identifier ?? ""
    }

    var isCurrent: Bool {
        !retired && Self.regionCode == region && RecommendationFeedback.shared.viewer == viewer
            && CoreBridge.shared.nativeAcceptedNavigationTargetIsCurrent(navigation)
    }

    /// Check again after dismissal, before handing the actual preview to normal Discover navigation.
    func open(_ title: PickTogether.Title) -> CoreMeta? {
        guard isCurrent, titles.contains(where: title.agrees),
              let item = Self.available()?.first(where: title.agrees), isCurrent else { return nil }
        return item.meta
    }

    private static func available() -> [PickTogether.Title]? {
        let core = CoreBridge.shared, prefs = CatalogPreferences.shared
        let feedback = RecommendationFeedback.shared
        guard let mask = feedback.mask, let discover = core.discover else { return nil }
        guard let request = discover.catalog.first?.request else { return [] }
        // The selected genre can itself identify a private or explicit section on sparse previews.
        guard discover.selectable.extra.count <= 32 else { return [] }
        for extra in discover.selectable.extra {
            guard extra.options.count <= 512, extra.name.lowercased() != "search" else { return [] }
            for option in extra.options where option.selected {
                if let value = option.value, !PickTogether.safeCatalog(value) { return [] }
            }
        }
        let path = request.path
        let key = CatalogLayoutKey.make(base: request.base, type: path.type, id: path.id)
        // Ask the current installed registry for its explicit-only policy. This never runs a search.
        guard core.installedSearchChoice(for: request.base)?.explicitOnly == false,
              !prefs.hidden.contains(key), HomeCatalogueStore.shared.layout.admitsCatalogue(key),
              !ProfileStore.activeDisabledAddons().contains(ProfileAddonPreferencesPolicy.identity(request.base)),
              PickTogether.safeCatalog(path.id),
              let addon = core.addons.first(where: { $0.transportUrl.utf8.elementsEqual(request.base.utf8) }),
              PickTogether.safeCatalog(addon.manifest.name),
              let catalog = addon.manifest.catalogs.first(where: { $0.type == path.type && $0.id == path.id }),
              catalog.permitsHome, PickTogether.safeCatalog(catalog.name ?? path.id) else { return [] }
        return PickTogether.titles(in: discover, filters: prefs.discoverFilters, region: regionCode, allows: mask.allows)
    }
}

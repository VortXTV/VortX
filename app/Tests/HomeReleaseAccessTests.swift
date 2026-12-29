import Combine
import Foundation

// Only the account and installation peers are synthetic. The actual store, projection,
// publication check and action-time visit run against them.
@MainActor extension ProfileStore {
    static var disabled = Set<String>()
    static func activeDisabledAddons() -> Set<String> { disabled }
}

@MainActor enum CatalogPrefsStore {
    static var hiddenRows = Set<String>()
    static func hidden() -> Set<String> { hiddenRows }
}

@MainActor enum HomeRailPreferences {
    enum Rail { case addonCatalogs }
    static var shared: Self.Type { self }
    static var hidden = false
    static func isHidden(_ rail: Rail) -> Bool { hidden }
}

enum VortxNativeCoreFacade {
    struct ChangeReceipt: Sendable {
        var sourceID = UUID(), accountGeneration = UUID(), profileGeneration = UUID(), registryGeneration = UUID()
        var profileID = "owner"
        var values: [String: VortxJSON]
    }
}

@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    let homeProfilePublished = PassthroughSubject<PlaybackMutationTarget, Never>()
    let homeHistoryPublished = PassthroughSubject<PlaybackMutationTarget, Never>()
    var binding: PlaybackMutationTarget.Binding?
    var refreshCount = 0
    func refreshHomeCatalogueDemand() { refreshCount += 1 }
    struct Catalog { let type = "movie", id = "row"; var permitsHome = true }
    struct Manifest { var catalogs = [Catalog()] }
    struct Addon { let transportUrl = "source"; var manifest = Manifest() }
    var addons = [Addon()]
    var homeCatalogueDemand: HomeCatalogueDemand?
    var boardRows = [CoreBoardRow]()
    var homeCatalogueAdmitted = false
    var current: VortxNativeCoreFacade.ChangeReceipt?
    private var homeReleaseBoard: NativeHomeReleaseBoard?

    struct NavigationTarget {
        struct Navigation {
            struct Owner { let facade: VortxNativeCoreFacade.ChangeReceipt }
            let owner: Owner
        }
        struct Receipt {
            struct Registry { let generation: UUID }
            let owner: VortxNativeCoreFacade.ChangeReceipt
            let registry: Registry
        }
        let navigation: Navigation
        let receipt: Receipt
    }

    func captureNativeAcceptedNavigationTarget() -> NavigationTarget? {
        guard let current else { return nil }
        return .init(navigation: .init(owner: .init(facade: current)),
                     receipt: .init(owner: current, registry: .init(generation: current.registryGeneration)))
    }

    func publish(_ receipt: VortxNativeCoreFacade.ChangeReceipt) {
        current = receipt
        homeReleaseBoard = .init(receipt)
    }
}

@MainActor enum HomeReleaseAccessTests {
    static func run() throws {
        let store = HomeCatalogueStore.shared, core = CoreBridge.shared, profiles = ProfileStore.shared
        let profile = profiles.active!.id, namespace = UUID().uuidString
        func bind(_ id: UUID) {
            core.binding = .init(profileID: id, sessionGeneration: UUID(), credential: .init(namespace: namespace))
        }
        bind(profile)
        let owner = store.owner!, clock = UUID()
        defer { store.purge(account: namespace, profileID: profile) }
        let key = "source|movie|row"
        let id = HomeCatalogueLayout.catalogue(key)
        let raw = #"{"selected":{"extra":[]},"catalogs":[[{"request":{"base":"source","path":{"resource":"catalog","id":"row","type":"movie","extra":[]}},"content":{"type":"Ready"},"pageGeneration":"p"}]]}"#
        let value = try JSONDecoder().decode(VortxJSON.self, from: Data(raw.utf8))
        let receipt = VortxNativeCoreFacade.ChangeReceipt(values: ["board": value])
        let preview = try JSONDecoder().decode(CoreMeta.self, from: Data(#"{"id":"tt1234567","type":"movie","name":"Example","released":"2026-12-27"}"#.utf8))
        core.boardRows = [.init(pageGeneration: "p", id: key, title: "Example", type: "movie", items: [preview], engineIndex: 0)]
        func visit(_ request: HomeWatchRequest? = nil) -> HomeReleaseVisit? {
            HomeReleaseVisit.capture(owner: owner, history: .init(), watchRequest: request, filtered: [:], clock: clock)
        }
        var layout = store.layout
        precondition(layout == .fresh && !layout.watching.split)
        let folder = layout.createFolder("Group")!
        layout.place(id, in: folder)
        precondition(store.save(layout, for: owner))
        var window = HomeCatalogueWindow()
        window.open(folder)
        store.show(window, replacing: .init(), for: owner, revision: store.revision)
        let refreshes = core.refreshCount, revision = store.revision
        layout[style: id] = .init(ranking: .earliest, shape: .portrait)
        layout.hideRepeats = true
        precondition(store.save(layout, for: owner) && store.revision == revision)
        precondition(store.window == window && core.refreshCount == refreshes)
        precondition(layout.useAllReleaseSources)
        precondition(store.save(layout, for: owner) && store.revision == revision)
        precondition(store.window == window && core.refreshCount == refreshes)
        precondition(visit() == nil)
        core.homeCatalogueAdmitted = true
        precondition(visit() == nil, "a plan has no authority over retained titles")
        core.publish(receipt)
        let original = visit()!.key
        core.publish(receipt)
        precondition(visit()?.key == original, "unrelated board updates must not discard the selected cards")
        let nextPage = try JSONDecoder().decode(VortxJSON.self, from: Data(raw.replacingOccurrences(of: #""p""#, with: #""next""#).utf8))
        var replacement = receipt
        replacement.values["board"] = nextPage
        core.publish(replacement)
        precondition(visit() == nil)
        core.boardRows[0].pageGeneration = "next"
        precondition(visit()?.key != nil && visit()?.key != original)
        core.boardRows[0].pageGeneration = "p"
        core.publish(receipt)
        core.current?.registryGeneration = UUID()
        precondition(visit() == nil)
        core.current = receipt
        core.current?.profileGeneration = UUID()
        precondition(visit() == nil)
        core.current = receipt
        core.current?.accountGeneration = UUID()
        precondition(visit() == nil)
        core.current = receipt
        core.current?.sourceID = UUID()
        precondition(visit() == nil)
        core.current = receipt
        core.addons[0].manifest.catalogs[0].permitsHome = false
        precondition(visit() == nil)
        core.addons[0].manifest.catalogs[0].permitsHome = true
        ProfileStore.disabled = ["source"]
        precondition(visit() == nil)
        ProfileStore.disabled = []
        CatalogPrefsStore.hiddenRows = [key]
        precondition(visit() == nil)
        CatalogPrefsStore.hiddenRows = []
        HomeRailPreferences.hidden = true
        precondition(visit() == nil)
        HomeRailPreferences.hidden = false
        precondition(visit()?.key == original)
        layout.useAllReleaseSources = false
        precondition(store.save(layout, for: owner) && visit() == nil)
        precondition(store.releaseRevision != original.selection)
        layout.releaseSources = [id]
        precondition(store.save(layout, for: owner) && visit()?.key != original)
        precondition(core.refreshCount == refreshes)
        layout.watching.visibility = .hide
        precondition(store.save(layout, for: owner) && visit() == nil)
        precondition(visit(store.watchRequest) != nil)
        store.show(.init(), replacing: window, for: owner, revision: revision)
        precondition(visit(store.watchRequest) == nil)
        store.show(window, replacing: .init(), for: owner, revision: revision)
        profiles.needsPicker = true
        precondition(visit(store.watchRequest) == nil)
        profiles.needsPicker = false
        profiles.active?.isKids = true
        precondition(store.layout[style: id] == .init() && !store.layout.hideRepeats)
        precondition(!store.save(layout, for: owner))
        precondition(visit(store.watchRequest) == nil)
        profiles.active?.isKids = false
        core.binding = nil
        precondition(visit(store.watchRequest) == nil && store.layout.releaseSources.isEmpty)
        let other = UUID()
        profiles.active = .init(id: other)
        bind(other)
        precondition(store.layout == .fresh && store.layout[style: id] == .init())
        precondition(!store.save(layout, for: owner))
        precondition(visit(store.watchRequest) == nil && store.layout.releaseSources.isEmpty)
        profiles.active = .init(id: profile)
        bind(profile)
        precondition(visit(store.watchRequest) == nil && store.layout.releaseSources == [id])
        precondition(store.layout[style: id].shape == .portrait && store.layout.hideRepeats)
        precondition(!store.save(.init(), for: owner))
        print("PASS Home release access • no loads, owner, registry, picker, Kids, hidden, collapse, retirement and local restore")
    }
}

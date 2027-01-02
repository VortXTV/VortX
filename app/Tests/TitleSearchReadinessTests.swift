import Foundation

// The runner supplies the shipped readers, debounce, loading and presentation
// methods. Only the viewer, provider dispatch and published inputs are synthetic.
@MainActor final class SearchReadinessFixture {
    typealias CoreBridge = SearchReadinessFixture
    @MainActor final class ProfileStore {
        static let shared = ProfileStore()
        var activeID: UUID? = UUID()
        var active: ProfileStore? { self }
        var needsPicker = false
        var isKids = false
        static func activeDisabledAddons() -> Set<String> { [] }
    }
    @MainActor struct CredentialScopeRegistry {
        typealias Capture = UUID
        static let shared = CredentialScopeRegistry()
        let id = UUID()
        func capture() -> UUID { id }
        func isCurrent(_ token: UUID) -> Bool { token == id }
    }
    @MainActor enum LegacyWatchOwnership {
        static var epoch = UUID()
        static func session() -> UUID { epoch }
        static func applicationEpochIsCurrent(_ value: UUID) -> Bool { value == epoch }
    }
    typealias NativeAcceptedNavigationTarget = UUID
    struct Scope { let credential: UUID; let profileID: UUID? }
    struct Library { let catalog: [CoreCWItem] }
    struct Row { let id: String; let items: [CoreMeta] }
    struct Choice { func allows(_ type: String) -> Bool { type == "series" || type == "movie" } }
    enum LiveStationPrivacy { static let membership = LiveStationMembership() }

    var accepted: UUID? = UUID()
    var nativeRegistryBinding: UUID? = UUID()
    var installedSearchRevision = UUID()
    var nativeSearchRequestScope: Scope?
    let nativeFacadeLock = NSLock()
    let searchPublication = CoreSearchPublicationFence()
    static let searchLoadRangeEnd = 15
    var searchLoaded = false, searchUnloadIssued = false, searchIsLoading = false, titleSearchRetry = false, enginePublicationBlocked = false
    var searchPageOptions = [Int](), searchSuggestions = [String]()
    var searchResults = [CoreMeta](), boardRows = [Row]()
    var library: Library?
    var searchLibrary: (owner: UUID, revision: UUID)?
    var stationSearch: (token: UUID, items: [CoreMeta])?
    var instantTitles: (token: UUID, items: [CoreMeta])?
    private var searchReader: SearchReader?
    var searchBoardReader: UUID?
    var pendingLocalMatches: Task<Void, Never>?
    var pendingTitleSearch: Task<Void, Never>?
    var calls = [String]()
    var refuseRange = false
    func captureNativeAcceptedNavigationTarget() -> UUID? { accepted }
    func nativeAcceptedNavigationTargetIsCurrent(_ target: UUID) -> Bool { target == accepted }
    func currentLibraryOwner() -> UUID? { ProfileStore.shared.activeID }
    func searchableHomeRows() -> [String: Choice] { ["catalog": Choice()] }
    @discardableResult func dispatch(action: [String: Any], field: String) -> Bool {
        let action = action["action"] as! String
        calls.append(action)
        return !(refuseRange && action == "CatalogsWithExtra")
    }

    static func verify(first: CoreMeta, saved: CoreCWItem) async {
        let host = SearchReadinessFixture()
        let owner = ProfileStore.shared.activeID!
        host.accepted = nil
        host.prepareSearch("F")
        precondition(host.searchResults.isEmpty && !host.searchIsLoading)
        host.library = Library(catalog: [saved])
        host.searchLibrary = (owner, UUID())
        host.refreshLocalMatches()
        await host.pendingLocalMatches?.value
        precondition(host.searchResults.map(\.id) == [saved.id])
        host.accepted = UUID()
        host.searchBoardReader = host.accepted
        host.boardRows = [Row(id: "catalog", items: [first])]
        host.refreshLocalMatches()
        await host.pendingLocalMatches?.value
        precondition(Set(host.searchResults.map(\.id)) == [first.id, saved.id])
        host.accepted = UUID()
        host.refreshLocalMatches()
        await host.pendingLocalMatches?.value
        precondition(host.searchResults.map(\.id) == [saved.id] && !host.calls.contains("Load"))

        host.nativeRegistryBinding = nil
        host.search("From")
        precondition(host.searchIsLoading && !host.calls.contains("Load"))
        host.nativeRegistryBinding = host.accepted
        await host.pendingTitleSearch?.value
        precondition(host.searchLoaded && host.calls.suffix(2) == ["Load", "CatalogsWithExtra"])
        host.refuseRange = true
        host.loadSearchRange()
        let token = host.searchPublication.typed!.1
        precondition(!host.acceptsTitleSample(token) && !host.searchIsLoading && host.needsTitleSearchRetry(for: "From"))
        host.refuseRange = false
        host.search("From")
        precondition(host.searchLoaded && !host.needsTitleSearchRetry(for: "From"))
        host.accepted = UUID()
        precondition(!host.acceptsTitleSample(token) && !host.searchIsLoading)
        precondition(host.needsTitleSearchRetry(for: "From"))
        host.nativeRegistryBinding = nil
        host.search("From")
        let pending = host.pendingTitleSearch
        host.search("Spider")
        host.search("From")
        host.nativeRegistryBinding = host.accepted
        let sent = host.calls.count
        await pending?.value
        await host.pendingTitleSearch?.value
        precondition(host.calls.count == sent + 2 && !host.acceptsTitleSample(token))

        host.nativeRegistryBinding = nil
        host.search("Ferry")
        host.refreshLocalMatches()
        let beforeSwitch = host.calls.count
        ProfileStore.shared.activeID = UUID()
        LegacyWatchOwnership.epoch = UUID()
        host.nativeRegistryBinding = UUID()
        await host.pendingLocalMatches?.value
        await host.pendingTitleSearch?.value
        precondition(host.calls.count == beforeSwitch && !host.searchIsLoading && host.searchResults.isEmpty)
        host.prepareSearch("F")
        precondition(host.searchResults.isEmpty)
        host.searchLibrary = (ProfileStore.shared.activeID!, UUID())
        host.refreshLocalMatches()
        await host.pendingLocalMatches?.value
        precondition(host.searchResults.map(\.id) == [saved.id])
        print("PASS  late Library and Board, interrupted LoadRange, sync wait, new registry, A-B-A, profile switch")
    }
}

struct LiveStationMembership: Sendable {}
extension Array where Element == CoreCWItem {
    func excludingUnboundLive(_ membership: LiveStationMembership, always: Bool) -> Self { self }
}
extension Array where Element == CoreMeta {
    func visibleSearch(_ membership: LiveStationMembership) -> Self { self }
}

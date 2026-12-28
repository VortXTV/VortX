import Combine
import Foundation

// Stand-ins for the acknowledged owner and the local read. The production layout store,
// request admission, snapshot installation and expiry run unchanged.
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    struct Profile { let id: UUID; var isKids = false }
    var active: Profile? = .init(id: UUID())
    var needsPicker = false
    static func activeIsKids() -> Bool { shared.active?.isKids == true }
}

enum PlaybackMutationTarget: Equatable, Sendable {
    struct Credential: Equatable { let namespace: String }
    struct Binding: Equatable {
        let profileID: UUID
        let sessionGeneration: UUID
        let credential: Credential
    }
    case native(Binding?)
    @MainActor static func capture(core: CoreBridge) -> Self { .native(core.binding) }
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { self == .native(core.binding) }
}

struct HomeCatalogueWindow: Equatable { var expanded: String? }

@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    let homeProfilePublished = PassthroughSubject<PlaybackMutationTarget, Never>()
    let homeHistoryPublished = PassthroughSubject<PlaybackMutationTarget, Never>()
    var historyID = "a"
    var binding: PlaybackMutationTarget.Binding?
    var refreshCount = 0
    var reads = 0
    func refreshHomeCatalogueDemand() { refreshCount += 1 }
    func nativePlaybackSnapshot() -> VortxJSON? {
        reads += 1
        return .object(["history": .array([HomeWatchingTests.row("movie", historyID, 1)]), "continueWatching": .array([])])
    }
}

@MainActor enum HomeWatchingOwnerTests {
    static func run() async {
        let store = HomeCatalogueStore.shared, core = CoreBridge.shared, profiles = ProfileStore.shared
        let profile = profiles.active!.id, account = UUID().uuidString
        func acknowledge(_ profile: UUID) {
            core.binding = .init(profileID: profile, sessionGeneration: UUID(), credential: .init(namespace: account))
        }
        acknowledge(profile)
        defer { store.purge(account: account, profileID: profile) }
        let owner = store.owner!
        precondition(store.watchRequest == nil && core.reads == 0)
        let revision = store.revision
        store.show(.init(expanded: "folder"), replacing: .init(), for: owner, revision: revision)
        let count = core.refreshCount
        var next = store.layout
        next.watching.recent = true
        precondition(store.save(next, for: owner))
        precondition(store.revision == revision && store.window.expanded == "folder" && count == core.refreshCount)
        let request = store.watchRequest!
        let snapshot = await HomeWatchSnapshot.load(request)!
        precondition(snapshot.current.recent.count == 1 && core.reads == 1)
        profiles.needsPicker = true
        precondition(snapshot.current.recent.isEmpty && store.watchRequest == nil)
        profiles.needsPicker = false
        profiles.active?.isKids = true
        precondition(store.watchRequest == nil && snapshot.current.recent.isEmpty && !store.save(.init(), for: owner))
        profiles.active?.isKids = false
        profiles.active = .init(id: UUID())
        precondition(store.watchRequest == nil && snapshot.current.recent.isEmpty)
        acknowledge(profiles.active!.id)
        precondition(store.watchRequest == nil && snapshot.current.recent.isEmpty)
        profiles.active = .init(id: profile)
        acknowledge(profile)
        precondition(snapshot.current.recent.isEmpty && !store.save(.init(), for: owner))
        let stale = await HomeWatchSnapshot.load(request)
        precondition(stale == nil && core.reads == 1)
        let current = await HomeWatchSnapshot.load(store.watchRequest!)!
        // The Library can be filtered to a different type. A finished play changes only
        // the native history, leaving both its Library receipt and resume queue untouched.
        core.historyID = "updated"
        core.homeHistoryPublished.send(owner.target)
        precondition(current.current.recent.first?.id == "a")
        core.homeHistoryPublished.send(store.owner!.target)
        precondition(current.current.recent.isEmpty, "history-only change retained the old rail")
        let fresh = await HomeWatchSnapshot.load(store.watchRequest!)!
        precondition(fresh.current.recent.first?.id == "updated")
        precondition(store.save(.init(), for: store.owner!))
        precondition(store.watchRequest == nil && current.current.recent.isEmpty)
        let reads = core.reads
        core.historyID = "replacement"
        core.homeHistoryPublished.send(store.owner!.target)
        precondition(store.save(next, for: store.owner!))
        precondition(fresh.current.recent.isEmpty, "a previous Recent snapshot revived after off → on")
        let invalid = await HomeWatchSnapshot.load(fresh.request)
        precondition(invalid == nil && core.reads == reads)
        let replacement = await HomeWatchSnapshot.load(store.watchRequest!)!
        precondition(replacement.current.recent.first?.id == "replacement")
        precondition(store.revision == revision && core.refreshCount == count)
    }
}

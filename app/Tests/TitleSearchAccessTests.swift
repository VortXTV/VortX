import Foundation

// The runner appends the production bridge methods. Only their external owner and
// station dependencies are inert fixtures. All IDs and viewer changes are synthetic.
@MainActor final class SearchAccessFixture {
    @MainActor enum SearchHistoryStore {
        static var active = true
        static func currentViewer() -> Viewer? { active ? Viewer() : nil }
    }
    struct Registry { var generation = UUID() }
    struct Viewer { var isCurrentViewer = true }
    struct Owner {
        let token: UUID
        @MainActor func stillOwnsCurrentContext(core: SearchAccessFixture) -> Bool { token == core.currentOwner }
    }
    var currentOwner = UUID()
    var nativeRegistryBinding: Registry? = .init()
    var enginePublicationBlocked = false
    var searchLoaded = true
    var installedSearchRevision = UUID()
    let searchPublication = CoreSearchPublicationFence()
    var stationSearch: (token: UUID, viewer: Viewer, items: [CoreMeta], revision: UUID, registry: UUID)?
    var searchLibrary: (owner: Owner, revision: UUID)?
    var library: [CoreCWItem]?

    static func verify() {
        let host = SearchAccessFixture()
        let token = host.searchPublication.prepare("film").token
        host.library = []
        host.searchLibrary = (.init(token: host.currentOwner), UUID())
        host.stationSearch = (token, .init(), [], UUID(), host.nativeRegistryBinding!.generation)
        guard let visit = host.titleSearchRevision(for: " film ") else { fatalError("missing current visit") }
        precondition(visit.page != nil && visit.library != nil)
        precondition(host.titleSearchRevision(for: "different") == nil)
        SearchHistoryStore.active = false
        precondition(host.titleSearchRevision(for: "film") == nil, "a missing viewer cannot mount an empty pane")
        SearchHistoryStore.active = true
        host.stationSearch?.revision = UUID()
        let page = host.titleSearchRevision(for: "film")
        precondition(page != visit && page?.owner == visit.owner)
        host.installedSearchRevision = UUID()
        precondition(host.titleSearchRevision(for: "film")?.owner != visit.owner)
        host.currentOwner = UUID()
        precondition(host.titleSearchRevision(for: "film")?.library == nil)
        host.stationSearch?.viewer.isCurrentViewer = false
        precondition(host.titleSearchRevision(for: "film") == nil)
        host.stationSearch?.viewer.isCurrentViewer = true
        host.nativeRegistryBinding = Registry()
        precondition(host.titleSearchRevision(for: "film") == nil)
        host.stationSearch = nil
        host.enginePublicationBlocked = true
        precondition(host.titleSearchRevision(for: "film") == nil)
        host.enginePublicationBlocked = false
        host.searchLoaded = false
        precondition(host.titleSearchRevision(for: "film") == nil)
        print("PASS  10 owner, registry, query and page admission checks")
    }
}

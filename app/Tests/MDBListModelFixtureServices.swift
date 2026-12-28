#if MDBLIST_MODEL_FIXTURES
import Combine
import Foundation

// Stand-ins only for the app-wide services consumed by the real My Lists model.
@MainActor final class ApiKeys {
    static let shared = ApiKeys()
    @Published var mdblist = "KEY"
    var owner = FixtureOwner()
    static func mdblistKey() -> String { shared.mdblist }
}

struct FixtureOwner {
    var storageNamespace = "viewer"
}

@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    @Published var activeID: UUID? = UUID()
    @Published var pickedThisLaunch = true
    @Published var profiles: [Bool] = [false]
    var needsPicker: Bool { !pickedThisLaunch }
    var kids: Bool {
        get { profiles.first == true }
        set { profiles = [newValue] }
    }
    struct Viewer { let id: UUID; let isKids: Bool }
    var active: Viewer? { activeID.map { Viewer(id: $0, isKids: kids) } }
    static func activeIsKids() -> Bool { shared.kids }
}

struct RawListEntry: Sendable {
    let imdbID: String?
    let tmdbID: Int?
    let tmdbType: String
    let title: String?
    let year: Int?
    let typeHint: String
}

typealias ImportedListItem = RawListEntry
struct AddonClient {
    @MainActor static func forTitleSearch() -> Self { Self() }
}
enum ListImport {
    static func resolve(_ entries: [RawListEntry], client: AddonClient) async -> [ImportedListItem] { entries }
}

struct ImportedListCatalog {
    enum Provider { case mdblist }
    let id: String
    let title: String
    let provider: Provider
    let sourceURL: String
    let items: [ImportedListItem]
    let addedAt: Date
    let requiresConnection: Bool
    let connectionSessionID: String?
}

@MainActor final class ImportedCatalogs {
    static let shared = ImportedCatalogs()
    private(set) var published: [ImportedListCatalog] = []
    func publishMDBListLive(_ rows: [ImportedListCatalog]) { published = rows }
}
#endif

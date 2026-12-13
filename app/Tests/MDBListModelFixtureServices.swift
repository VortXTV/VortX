#if MDBLIST_MODEL_FIXTURES
import Combine
import Foundation

// Stand-ins only for the app-wide services consumed by the real My Lists model.
@MainActor final class ApiKeys {
    static let shared = ApiKeys()
    @Published var mdblist = "KEY"
    static func mdblistKey() -> String { shared.mdblist }
}

@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    @Published var activeID = "adult"
    static func activeIsKids() -> Bool { false }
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
enum ListImport {
    static func resolve(_ entries: [RawListEntry]) async -> [ImportedListItem] { entries }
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

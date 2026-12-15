import Combine
import CoreFoundation
import Foundation

/// A membership from the existing movie detail request. A title, year or poster
/// is never proof of a match. Keep no artwork, library records or media URLs.
struct LibraryFranchise: Equatable, Sendable {
    let imdb: String
    let movie: Int
    let collection: Int
    let name: String

    private static func positiveID(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let id = Int(number.stringValue), id > 0 else { return nil }
        return id
    }

    fileprivate static func acceptsPage(_ id: String, imdb: String) -> Bool {
        guard imdb.hasPrefix("tt"), (9...12).contains(imdb.utf8.count),
              imdb.utf8.dropFirst(2).allSatisfy({ (48...57).contains($0) }),
              imdb.utf8.dropFirst(2).contains(where: { $0 != 48 }) else { return false }
        if id == imdb { return true }
        guard id.utf8.count <= 30, let suffix = id.split(separator: ":").last,
              let movie = Int(suffix), movie > 0 else { return false }
        return id == "tmdb:\(movie)" || id == "tmdb:movie:\(movie)"
    }

    static func verified(imdb: String, find: [String: Any], movie: [String: Any],
                         payload: [String: Any]) -> Self? {
        // Optional fields can be absent, but an explicit disagreement on any
        // record in the chain defeats the match. The movie must certify its IMDb id.
        func consistent(_ record: [String: Any]) -> Bool {
            (record["media_type"] == nil || record["media_type"] as? String == "movie")
                && (record["imdb_id"] == nil || record["imdb_id"] as? String == imdb)
        }
        guard acceptsPage(imdb, imdb: imdb),
              let results = find["movie_results"] as? [[String: Any]], results.count == 1,
              let id = positiveID(results[0]["id"]), positiveID(movie["id"]) == id,
              movie["imdb_id"] as? String == imdb, consistent(results[0]), consistent(movie),
              let group = movie["belongs_to_collection"] as? [String: Any],
              let collection = positiveID(group["id"]), positiveID(payload["id"]) == collection,
              let parts = payload["parts"] as? [[String: Any]],
              let part = parts.first(where: { positiveID($0["id"]) == id }),
              consistent(part),
              parts.filter({ positiveID($0["id"]) == id }).count == 1,
              let rawName = payload["name"] as? String else { return nil }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 250, !name.contains("://"),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return Self(imdb: imdb, movie: id, collection: collection, name: name)
    }

    func identifies(_ id: String) -> Bool {
        id == imdb || id == "tmdb:\(movie)" || id == "tmdb:movie:\(movie)"
    }
}

/// The index and display choice are local to one live viewer. Each film needs
/// its own evidence. No catalogue enumeration or follow-up lookup is necessary.
@MainActor final class LibraryFranchises: ObservableObject {
    static let shared = LibraryFranchises()

    struct Viewer: Equatable {
        let profile: UUID
        let target: PlaybackMutationTarget

        @MainActor static func current() -> Viewer? {
            let profiles = ProfileStore.shared
            guard let profile = profiles.active, !profile.isKids, !profiles.needsPicker else { return nil }
            let target = PlaybackMutationTarget.capture(core: .shared)
            guard case .native(let binding?) = target, binding.profileID == profile.id,
                  target.stillOwnsCurrentContext(core: .shared) else { return nil }
            return Viewer(profile: profile.id, target: target)
        }
    }

    struct Request {
        let viewer: Viewer
        let id: String
        let imdb: String
        let nonce = UUID()
    }

    struct Section<Item>: Identifiable {
        let id: Int
        let name: String
        var items: [Item]
    }

    private var owner: Viewer?
    private var pending: [String: UUID] = [:]
    @Published private var facts: [String: LibraryFranchise] = [:]
    @Published private(set) var groupedFor: Viewer?

    func begin(id: String, type: String, imdb: String) -> Request? {
        guard type == "movie", LibraryFranchise.acceptsPage(id, imdb: imdb),
              let viewer = Viewer.current() else { return nil }
        if owner != viewer {
            owner = viewer
            pending.removeAll()
            facts.removeAll()
            groupedFor = nil
        }
        guard pending[imdb] != nil || pending.count < 128 else { return nil }
        let request = Request(viewer: viewer, id: id, imdb: imdb)
        pending[imdb] = request.nonce
        return request
    }

    func discard(_ request: Request) {
        if pending[request.imdb] == request.nonce { pending[request.imdb] = nil }
    }

    func finish(_ request: Request, fact: LibraryFranchise?) {
        guard pending[request.imdb] == request.nonce else { return }
        pending[request.imdb] = nil
        guard owner == request.viewer, Viewer.current() == request.viewer else { return }
        guard let fact, fact.imdb == request.imdb, fact.identifies(request.id) else {
            if facts[request.imdb]?.identifies(request.id) == true { facts[request.imdb] = nil }
            return
        }
        if facts.count >= 512, facts[fact.imdb] == nil, let first = facts.keys.min() { facts[first] = nil }
        facts[fact.imdb] = fact
    }

    func toggle(for viewer: Viewer) {
        guard owner == viewer, Viewer.current() == viewer else { return }
        groupedFor = groupedFor == viewer ? nil : viewer
    }

    /// Work exclusively from the caller's filtered rows. Keep the current sort
    /// within each group. Two aliases of a single film cannot form a franchise.
    func sections<Item>(_ visible: [Item], viewer: Viewer,
                        key: (Item) -> (id: String, type: String)) -> [Section<Item>] {
        guard owner == viewer, Viewer.current() == viewer, facts.count >= 2 else { return [] }
        var byMovie: [Int: LibraryFranchise] = [:], aliases: [String: Int] = [:]
        var conflicts = Set<Int>()
        for fact in facts.values {
            if byMovie.updateValue(fact, forKey: fact.movie) != nil { conflicts.insert(fact.movie) }
            for id in [fact.imdb, "tmdb:\(fact.movie)", "tmdb:movie:\(fact.movie)"] {
                aliases[id] = fact.movie
            }
        }
        let matches = visible.map { item -> LibraryFranchise? in
            let identity = key(item)
            guard identity.type == "movie", let id = aliases[identity.id], !conflicts.contains(id) else { return nil }
            return byMovie[id]
        }
        var members: [Int: Set<Int>] = [:]
        for fact in matches.compactMap({ $0 }) { members[fact.collection, default: []].insert(fact.movie) }
        guard members.values.contains(where: { $0.count > 1 }) else { return [] }
        var rows: [Section<Item>] = [], positions: [Int: Int] = [:], other: [Item] = []
        for (item, fact) in zip(visible, matches) {
            guard let fact, (members[fact.collection]?.count ?? 0) > 1 else { other.append(item); continue }
            if let index = positions[fact.collection] {
                rows[index].items.append(item)
            } else {
                positions[fact.collection] = rows.count
                rows.append(.init(id: fact.collection, name: fact.name, items: [item]))
            }
        }
        if !other.isEmpty { rows.append(.init(id: 0, name: String(localized: "Other titles"), items: other)) }
        return rows
    }
}

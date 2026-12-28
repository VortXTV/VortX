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
    fileprivate var siblings: Set<Int>

    private static func positiveID(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let id = Int(number.stringValue), id > 0 else { return nil }
        return id
    }

    fileprivate static func acceptsPage(_ id: String, imdb: String) -> Bool {
        guard imdb.hasPrefix("tt"), (9...12).contains(imdb.utf8.count),
              imdb.utf8.dropFirst(2).allSatisfy({ (48...57).contains($0) }),
              imdb.utf8.dropFirst(2).contains(where: { $0 != 48 }) else { return false }
        return id == imdb || tmdbMovie(id) != nil
    }

    fileprivate static func tmdbMovie(_ id: String) -> Int? {
        guard id.utf8.count <= 30, let suffix = id.split(separator: ":").last,
              let movie = Int(suffix), movie > 0,
              id == "tmdb:\(movie)" || id == "tmdb:movie:\(movie)" else { return nil }
        return movie
    }

    static func verified(imdb: String, find: [String: Any], movie: [String: Any],
                         payload: [String: Any]) -> Self? {
        // Optional fields can be absent, but an explicit disagreement on any
        // record in the chain defeats the match. The movie must certify its IMDb id.
        func consistent(_ record: [String: Any]) -> Bool {
            (record["media_type"] == nil || record["media_type"] as? String == "movie")
                && (record["imdb_id"] == nil || record["imdb_id"] as? String == imdb)
        }
        func agreesWithGroup(_ record: [String: Any], _ collection: Int) -> Bool {
            guard let group = record["belongs_to_collection"] else { return true }
            guard let details = group as? [String: Any] else { return false }
            return positiveID(details["id"]) == collection
        }
        guard acceptsPage(imdb, imdb: imdb),
              let results = find["movie_results"] as? [[String: Any]], results.count == 1,
              let id = positiveID(results[0]["id"]), positiveID(movie["id"]) == id,
              movie["imdb_id"] as? String == imdb, consistent(results[0]), consistent(movie),
              let group = movie["belongs_to_collection"] as? [String: Any],
              let collection = positiveID(group["id"]), positiveID(payload["id"]) == collection,
              let parts = payload["parts"] as? [[String: Any]],
              let part = parts.first(where: { positiveID($0["id"]) == id }),
              consistent(part), agreesWithGroup(part, collection), agreesWithGroup(results[0], collection),
              parts.filter({ positiveID($0["id"]) == id }).count == 1,
              let rawName = payload["name"] as? String else { return nil }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 250, !name.contains("://"),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        // The confirmed collection is also a membership record for its other TMDB movies.
        // A part cannot establish an IMDb alias. That still requires its own movie lookup.
        var siblings = Set<Int>()
        if parts.count <= 512 {
            var seen = Set<Int>()
            for part in parts {
                guard let other = positiveID(part["id"]), other != id else { continue }
                guard seen.insert(other).inserted else { siblings.remove(other); continue }
                guard part["media_type"] == nil || part["media_type"] as? String == "movie" else { continue }
                guard agreesWithGroup(part, collection) else { continue }
                if let external = part["imdb_id"] {
                    guard let alias = external as? String, acceptsPage(alias, imdb: alias), alias != imdb else { continue }
                }
                siblings.insert(other)
            }
        }
        return Self(imdb: imdb, movie: id, collection: collection, name: name, siblings: siblings)
    }

    func contains(movie id: Int) -> Bool { id == movie || siblings.contains(id) }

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
    private struct Pending {
        let nonce: UUID
        // A newer denial takes precedence over in-flight collection snapshots.
        // A nil set conservatively drops all sibling claims after too many denials.
        var withdrawals: Set<Int>? = []
    }
    private var pending: [String: Pending] = [:]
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
        pending[imdb] = Pending(nonce: request.nonce)
        return request
    }

    func discard(_ request: Request) {
        if pending[request.imdb]?.nonce == request.nonce { pending[request.imdb] = nil }
    }

    func finish(_ request: Request, fact: LibraryFranchise?) {
        guard let snapshot = pending[request.imdb], snapshot.nonce == request.nonce else { return }
        pending[request.imdb] = nil
        guard owner == request.viewer, Viewer.current() == request.viewer else { return }
        guard var fact, fact.imdb == request.imdb, fact.identifies(request.id) else {
            let old = facts[request.imdb]
            let retiring = old?.identifies(request.id) == true
            guard let movie = retiring ? old?.movie : LibraryFranchise.tmdbMovie(request.id) else { return }
            for key in pending.keys {
                if pending[key]?.withdrawals?.count == 512 { pending[key]?.withdrawals = nil }
                pending[key]?.withdrawals?.insert(movie)
            }
            var retained = facts
            if retiring { retained[request.imdb] = nil }
            for key in retained.keys where retained[key]?.siblings.contains(movie) == true {
                retained[key]?.siblings.remove(movie)
            }
            facts = retained
            return
        }
        if facts.count >= 512, facts[fact.imdb] == nil, let first = facts.keys.min() { facts[first] = nil }
        if let withdrawals = snapshot.withdrawals { fact.siblings.subtract(withdrawals) }
        else { fact.siblings.removeAll() }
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
        guard owner == viewer, Viewer.current() == viewer, !facts.isEmpty else { return [] }
        var byMovie: [Int: LibraryFranchise] = [:], aliases: [String: Int] = [:]
        var conflicts = Set<Int>()
        for fact in facts.values {
            if byMovie.updateValue(fact, forKey: fact.movie) != nil { conflicts.insert(fact.movie) }
            aliases[fact.imdb] = fact.movie
        }
        let directConflicts = conflicts
        for fact in facts.values where !directConflicts.contains(fact.movie) {
            for id in fact.siblings {
                if let other = byMovie[id], other.collection != fact.collection {
                    conflicts.insert(id)
                } else if byMovie[id] == nil {
                    byMovie[id] = fact
                }
            }
        }
        let matches = visible.map { item -> (movie: Int, collection: Int, name: String)? in
            let identity = key(item)
            guard identity.type == "movie",
                  let id = aliases[identity.id] ?? LibraryFranchise.tmdbMovie(identity.id),
                  !conflicts.contains(id), let fact = byMovie[id] else { return nil }
            return (id, fact.collection, fact.name)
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

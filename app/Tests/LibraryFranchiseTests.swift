// Run from the repository root alongside SourcesShared/LibraryFranchises.swift.
// Only the viewer and native playback owner are synthetic. No requests or storage.
import Foundation

@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var generation = UUID()
    var settled = true
}

enum PlaybackMutationTarget: Equatable {
    struct Binding: Equatable { let profileID: UUID; let generation: UUID }
    case native(Binding?)
    @MainActor static func capture(core: CoreBridge) -> Self {
        .native(ProfileStore.shared.active.map { .init(profileID: $0.id, generation: core.generation) })
    }
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { core.settled && self == .capture(core: core) }
}

@MainActor final class ProfileStore {
    struct Profile { var id = UUID(); var isKids = false }
    static let shared = ProfileStore()
    var active: Profile? = Profile()
    var needsPicker = false
}

@main enum LibraryFranchiseTests {
    struct Card: Equatable {
        let id: String
        var type = "movie"
        var title = "One name"
    }

    private static func proof(_ imdb: String, _ id: Int, _ collection: Int, found: [Int]? = nil,
                              movieID: Any? = nil, external: String? = nil, groupID: Any? = nil,
                              parts: [Int]? = nil, name: String = "Family") -> LibraryFranchise? {
        LibraryFranchise.verified(imdb: imdb,
            find: ["movie_results": (found ?? [id]).map { ["id": $0] }],
            movie: ["id": movieID ?? id, "imdb_id": external ?? imdb, "belongs_to_collection": ["id": collection]],
            payload: ["id": groupID ?? collection, "name": name, "parts": (parts ?? [id]).map { ["id": $0] }])
    }

    @MainActor static func main() throws {
        var count = 0
        func check(_ valid: Bool, _ message: String) {
            guard valid else { print("FAIL " + message); exit(1) }
            count += 1
            print("PASS " + message)
        }
        let a = Card(id: "tt1000001"), b = Card(id: "tt1000002")
        let remake = Card(id: "tt1000003"), missing = Card(id: "tt1000004")
        let otherType = Card(id: a.id, type: "series")
        let first = proof(a.id, 101, 11)!, sequel = proof(b.id, 202, 11)!
        let lookup = LibraryFranchises()
        let viewer = LibraryFranchises.Viewer.current()!
        let visible = [b, remake, missing, otherType, a]
        @MainActor func groups(_ rows: [Card]) -> [LibraryFranchises.Section<Card>] {
            lookup.sections(rows, viewer: viewer, key: { ($0.id, $0.type) })
        }
        @MainActor func record(_ fact: LibraryFranchise, id: String? = nil) {
            let ticket = lookup.begin(id: id ?? fact.imdb, type: "movie", imdb: fact.imdb)!
            lookup.finish(ticket, fact: fact)
        }
        check(proof(a.id, 101, 11, found: [101, 202]) == nil &&
              proof(a.id, 101, 11, found: [202]) == nil, "ambiguous or wrong find response")
        check(proof(a.id, 101, 11, movieID: 202) == nil &&
              proof(a.id, 101, 11, external: b.id) == nil, "mismatched movie or external id")
        func changing(_ index: Int, field: String, to value: Any) -> LibraryFranchise? {
            var records: [[String: Any]] = [
                ["id": 101],
                ["id": 101, "imdb_id": a.id, "belongs_to_collection": ["id": 11]],
                ["id": 101]
            ]
            records[index][field] = value
            return LibraryFranchise.verified(imdb: a.id, find: ["movie_results": [records[0]]],
                movie: records[1], payload: ["id": 11, "name": "Family", "parts": [records[2]]])
        }
        for index in 0..<3 {
            check(changing(index, field: "media_type", to: "tv") == nil &&
                  changing(index, field: "media_type", to: 1) == nil &&
                  changing(index, field: "imdb_id", to: b.id) == nil &&
                  changing(index, field: "imdb_id", to: NSNull()) == nil,
                  "find, movie and part reject conflicting or malformed explicit identities")
            check(changing(index, field: "media_type", to: "movie") == first &&
                  changing(index, field: "imdb_id", to: a.id) == first,
                  "matching optional identities are retained")
        }
        check(proof(a.id, 101, 11, groupID: 12) == nil &&
              proof(a.id, 101, 11, parts: [202]) == nil &&
              proof(a.id, 101, 11, parts: [101, 101]) == nil, "collection and membership must corroborate")
        check(proof(a.id, 1, 11, movieID: true) == nil && proof(a.id, 101, 1, groupID: true) == nil &&
              proof(a.id, 0, 11) == nil && proof(a.id, 101, -1) == nil, "boolean, zero and negative ids")
        check(proof(a.id + ":1:2", 101, 11) == nil && proof("tt0000000", 101, 11) == nil &&
              proof("tt２000001", 101, 11) == nil, "strict movie identifier")
        check(proof(a.id, 101, 11, name: "Family\nOther") == nil &&
              proof(a.id, 101, 11, name: "https://fixture.invalid") == nil, "unsafe header text")
        check(lookup.begin(id: a.id, type: "series", imdb: a.id) == nil &&
              lookup.begin(id: a.id, type: "channel", imdb: a.id) == nil, "movie-only direct caller")
        let legitimate = lookup.begin(id: a.id, type: "movie", imdb: a.id)!
        for id in [b.id, "custom:film", "tmdb:tv:101", "tmdb:0101", "tmdb:+101", "tmdb:0", "tmdb:movie:101:2"] {
            check(lookup.begin(id: id, type: "movie", imdb: a.id) == nil,
                  "an unrelated page cannot supersede a pending film")
        }
        check(lookup.begin(id: "tmdb:101", type: "movie", imdb: a.id + ":1:2") == nil,
              "invalid IMDb cannot reserve a canonical page")
        lookup.finish(legitimate, fact: first)
        let unseen = Card(id: "tmdb:movie:202")
        let unverified = Card(id: "tmdb:303")
        let signedParts: [[String: Any]] = [
            ["id": 101], ["id": 202, "media_type": "movie"], ["id": 303, "media_type": "tv"],
            ["id": 404], ["id": 404], ["id": true], ["id": 505, "belongs_to_collection": ["id": 17]],
            ["id": 606, "imdb_id": a.id],
        ]
        let members = LibraryFranchise.verified(imdb: a.id, find: ["movie_results": [["id": 101]]],
            movie: ["id": 101, "imdb_id": a.id, "belongs_to_collection": ["id": 11]],
            payload: ["id": 11, "name": "Family", "parts": signedParts])!
        record(members)
        check(groups([unseen, unverified, b, a]).first?.items == [unseen, a],
              "one confirmed collection can group a visible unvisited film by exact TMDB id")
        check(groups([a, unverified, b, Card(id: "tmdb:404"), Card(id: "tmdb:1"),
                      Card(id: "tmdb:505"), Card(id: "tmdb:606")]).isEmpty,
              "a title, bad namespace, duplicate, malformed or conflicting part cannot donate identity")
        record(proof(remake.id, 303, 22, parts: [303, 202])!)
        check(groups([a, unseen, remake]).isEmpty, "conflicting providers for a member leave that member flat")
        record(proof(remake.id, 303, 22)!)
        check(groups([a, unseen]).first?.items == [a, unseen], "a replacement snapshot retires only its own evidence")
        let oldAnchor = lookup.begin(id: a.id, type: "movie", imdb: a.id)!
        let retiredPart = lookup.begin(id: unseen.id, type: "movie", imdb: b.id)!
        lookup.finish(retiredPart, fact: nil)
        check(groups([a, unseen]).isEmpty, "a denied first visit retires older direct TMDB membership")
        lookup.finish(oldAnchor, fact: members)
        check(groups([a, unseen]).isEmpty, "a delayed anchor cannot resurrect an explicitly withdrawn sibling")
        check(changing(2, field: "belongs_to_collection", to: ["id": 17]) == nil &&
              changing(2, field: "belongs_to_collection", to: NSNull()) == nil &&
              changing(2, field: "belongs_to_collection", to: ["id": 11]) == first,
              "the anchor itself must not disagree with the collection")
        record(members)
        record(sequel)
        let removed = lookup.begin(id: b.id, type: "movie", imdb: b.id)!
        lookup.finish(removed, fact: nil)
        check(groups([a, unseen]).isEmpty, "a direct withdrawal overrides a sibling's older member list")
        record(first)
        check(groups([a, unseen]).isEmpty, "removed parts are absent after refreshing the anchor")
        record(sequel, id: "tmdb:999")
        check(groups(visible).isEmpty, "wrong page does not donate membership")
        record(sequel, id: "tmdb:movie:202")
        record(proof(remake.id, 303, 22)!)
        let projection = groups(visible)
        check(projection.map(\.id) == [11, 0] && projection.first?.items == [b, a] &&
              projection.last?.items == [remake, missing, otherType],
              "only verified sequels group, even with the same title or collection name")
        check(projection.flatMap(\.items).count == visible.count &&
              Set(projection.flatMap(\.items).map { $0.type + $0.id }).count == visible.count,
              "all filtered posters survive exactly once")
        check(groups([a, remake, missing]).isEmpty &&
              groups([a, Card(id: "tmdb:101"), Card(id: "tmdb:movie:101")]).isEmpty,
              "hidden sequel and aliases of a single film cannot form a group")
        check(groups([Card(id: "tmdb:202"), a]).first?.items == [Card(id: "tmdb:202"), a],
              "canonical TMDB and IMDb forms preserve the current order")
        check(groups([a, Card(id: "tmdb:tv:202"), Card(id: "tmdb:0202")]).isEmpty,
              "no namespace or malformed alias guessing")
        check(lookup.groupedFor == nil, "default flat Library")
        lookup.toggle(for: viewer)
        check(lookup.groupedFor == viewer, "same viewer enables grouping")
        lookup.toggle(for: viewer)
        check(lookup.groupedFor == nil, "flat list can be restored")
        let aliasRefresh = lookup.begin(id: "tmdb:101", type: "movie", imdb: a.id)!
        lookup.finish(aliasRefresh, fact: nil)
        check(groups(visible).isEmpty, "retired TMDB alias drops its earlier membership")
        record(first)
        let late = lookup.begin(id: a.id, type: "movie", imdb: a.id)!
        let replacement = lookup.begin(id: a.id, type: "movie", imdb: a.id)!
        lookup.discard(late)
        lookup.finish(replacement, fact: nil)
        lookup.finish(late, fact: first)
        check(groups(visible).isEmpty, "late success cannot reintroduce a retired membership")
        record(first)
        record(proof(missing.id, 101, 11)!)
        check(groups(visible).isEmpty, "conflicting IMDb mappings for the same film stay flat")
        record(proof(missing.id, 404, 22)!)
        check(groups(visible).map(\.id) == [11, 22, 0], "collections appear in first visible order")
        ProfileStore.shared.needsPicker = true
        check(groups(visible).isEmpty, "picker blocks prior viewer")
        ProfileStore.shared.needsPicker = false
        ProfileStore.shared.active?.isKids = true
        check(groups(visible).isEmpty, "Kids never inherits an adult grouping")
        ProfileStore.shared.active?.isKids = false
        let pending = lookup.begin(id: a.id, type: "movie", imdb: a.id)!
        let oldProfile = ProfileStore.shared.active
        ProfileStore.shared.active = .init()
        lookup.toggle(for: viewer)
        check(groups(visible).isEmpty && lookup.groupedFor == nil, "stale mode tap is denied")
        ProfileStore.shared.active = oldProfile
        CoreBridge.shared.generation = UUID()
        lookup.finish(pending, fact: first)
        check(groups(visible).isEmpty && lookup.sections(visible, viewer: LibraryFranchises.Viewer.current()!,
            key: { ($0.id, $0.type) }).isEmpty, "A to B to A and delayed callback cannot revive old groups")
        CoreBridge.shared.settled = false
        check(LibraryFranchises.Viewer.current() == nil, "unsettled native profile")

        func source(_ file: String) throws -> String { try String(contentsOfFile: "app/" + file, encoding: .utf8) }
        let client = try source("SourcesShared/TMDBClient.swift")
        check(client.contains("LibraryFranchise.verified(imdb: imdbID, find: found, movie: movie, payload: payload)") &&
              client.contains("libraryFranchise: found.libraryFranchise"), "existing collection response supplies evidence")
        for file in ["SourcesTV/DetailView.swift", "SourcesiOS/iOSDetailView.swift"] {
            let body = try source(file).components(separatedBy: "private func loadCollection()").last!
                .components(separatedBy: "\n    }").first!
            let parts = body.components(separatedBy: "await TMDBClient.movieCollectionChronology(")
            check(parts.count == 2 && parts.first!.contains("LibraryFranchises.shared.begin(") &&
                  parts.last!.contains("ratingsImdbID == imdb") &&
                  parts.last!.contains("LibraryFranchises.shared.finish(request, fact: result?.libraryFranchise)"),
                  file + " captures the viewer before the existing request")
        }
        let tv = try source("SourcesTV/LibraryView.swift"), touch = try source("SourcesiOS/iOSRootView.swift")
        check(tv.components(separatedBy: "grid(shown)").count == 3 &&
              tv.contains("LibraryFranchiseGrid(items: items") && tv.contains("grid: posterGrid") &&
              tv.contains("onFocus: { focusModel.focus(item.focusedHero) }"), "TV owner and overlay retain poster focus")
        check(touch.contains("LibraryFranchiseGrid(items: shown") &&
              touch.contains("PosterGrid(items: titles, onTap: handleTap, onWatch: watchFromQuickView, menu: .library)"),
              "touch and Mac keep filtered cards and playback actions")
        let collections = try source("SourcesShared/CurationCollectionsIntegration.swift")
        let ui = try source("SourcesShared/LibraryFranchiseGrid.swift")
        check(collections.contains("if ticket.isCurrent { LibraryFranchiseSetting(ticket: ticket) }") &&
              collections.contains("ForEach(editableCollections)") && ui.contains("grid(section.items)") &&
              ui.contains("grid(items)") && ui.contains("ticket?.isCurrent != false"),
              "existing Collections screen and reversible flat grid")
        let policy = try source("SourcesShared/LibraryFranchises.swift")
        check(["URLSession", "TMDBClient.", "UserDefaults", "ForYouStore", "saveCollection", "http://"]
            .allSatisfy { !policy.contains($0) && !ui.contains($0) }, "no new requests, persistence or server edits")
        print("ALL PASS \(count)")
    }
}

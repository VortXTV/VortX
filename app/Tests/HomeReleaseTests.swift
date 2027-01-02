import Foundation

@main enum HomeReleaseTests {
    private static let utc = TimeZone(secondsFromGMT: 0)!
    private static let london = TimeZone(identifier: "Europe/London")!
    private static let west = TimeZone(identifier: "America/Los_Angeles")!
    private static let a = HomeCatalogueLayout.catalogue("a")
    private static let b = HomeCatalogueLayout.catalogue("b")

    static func main() async throws {
        try HomeCatalogueCardsTests.run()
        try settings()
        try HomeReleaseAccessTests.run()
        board()
        localDays()
        projection()
        providerIdentities()
        await cancellation()
        print("PASS Home releases • fresh defaults, opt-out, visibility, admission, civil dates, ordering, identity, watch history and cancellation")
    }

    private static func settings() throws {
        let old = Data(#"{"folders":[],"members":{},"order":[],"pins":{},"visibility":{}}"#.utf8)
        var layout = HomeCatalogueLayout.read(old)!
        precondition(!layout.showsReleases && !layout.hideRepeats, "respect older saved layouts")
        var fresh = HomeCatalogueLayout.fresh
        precondition(fresh.useAllReleaseSources && fresh.hideRepeats && !fresh.watching.split)
        precondition(!fresh.customisesCatalogues && !fresh.watching.requiresHistory)
        precondition(!fresh.includesReleaseSource(HomeCatalogueLayout.collection("private")))
        fresh.hideRepeats = false
        fresh.useAllReleaseSources = false
        precondition(fresh == layout, "an explicit opt-out must survive encoding")
        layout.releaseSources = [a, b]
        precondition(!layout.customisesCatalogues)
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = UUID()
        let key = HomeCatalogueLayout.storageKey(account: "first", profile: profile)
        precondition(fresh.persist(in: defaults, key: key, current: { true }))
        precondition(defaults.data(forKey: key).flatMap(HomeCatalogueLayout.read) == fresh)
        precondition(HomeCatalogueLayout.fresh.persist(in: defaults, key: key, current: { true }))
        precondition(defaults.data(forKey: key) == nil)
        precondition(!layout.persist(in: defaults, key: key, current: { false }))
        precondition(layout.persist(in: defaults, key: key, current: { true }))
        precondition(defaults.data(forKey: HomeCatalogueLayout.storageKey(account: "second", profile: profile)) == nil)
        precondition(defaults.data(forKey: HomeCatalogueLayout.storageKey(account: "first", profile: UUID())) == nil)
        let restored = HomeCatalogueLayout.read(defaults.data(forKey: key)!)!
        precondition(restored.releaseSources == [a, b])
        layout.pins[a] = true
        let reset = layout.resetKeepingReleaseSources
        precondition(reset.hideRepeats && !reset.useAllReleaseSources && reset.releaseSources == restored.releaseSources)
        layout.useAllReleaseSources = true
        let automatic = try layout.encoded()
        layout = HomeCatalogueLayout.read(automatic)!
        precondition(layout.useAllReleaseSources && layout.includesReleaseSource(HomeCatalogueLayout.catalogue("new")))
        layout.useAllReleaseSources = false
        precondition(layout.releaseSources == [a, b], "switching back restores the hand-picked sources")
        layout.releaseSources = [HomeCatalogueLayout.collection("private")]
        precondition((try? layout.encoded()) == nil)
        layout.releaseSources = ["private"]
        precondition((try? layout.encoded()) == nil)
        layout = restored
        layout.releaseSources = []
        precondition(layout == .init())
    }

    private static func row(_ id: String, _ items: [CoreMeta], index: Int = 0) -> CoreBoardRow {
        .init(pageGeneration: "p", id: id, title: id, type: "movie", items: items, engineIndex: index)
    }

    private static func board() {
        func grant(_ selection: String = "[]", first: String = "[]", more: String? = nil,
                   resource: String = "catalog", state: String = "Ready") -> HomeReleaseBoard {
            func page(_ extras: String) -> String {
                #"{"request":{"base":"source","path":{"resource":"\#(resource)","id":"row","type":"movie","extra":\#(extras)}},"content":{"type":"\#(state)"},"pageGeneration":"p"}"#
            }
            let pages = [page(first), more.map(page)].compactMap { $0 }.joined(separator: ",")
            let wire = #"{"selected":{"extra":\#(selection)},"catalogs":[[\#(pages)]]}"#
            return HomeReleaseBoard(try! JSONDecoder().decode(VortxJSON.self, from: Data(wire.utf8)), registry: UUID())
        }
        var candidate = row("source|movie|row", [item("tt1234567", "2026-12-27")])
        precondition(grant().admits(candidate))
        precondition(grant(more: #"[["skip","20"]]"#).admits(candidate))
        precondition(!grant(#"[["search","private"]]"#).admits(candidate))
        precondition(!grant(first: #"[["search","private"]]"#).admits(candidate))
        precondition(!grant(more: #"[["genre","Drama"]]"#).admits(candidate))
        precondition(!grant(resource: "meta").admits(candidate))
        precondition(!grant(state: "Loading").admits(candidate))
        precondition(!grant().admits(row("source|movie|other", candidate.items)))
        candidate.pageGeneration = "old"
        precondition(!grant().admits(candidate))
        let rows = [row("a", []), row("b", []), row("c", [])]
        var layout = HomeCatalogueLayout()
        func visible(_ folder: String? = nil, hidden: Set<String> = []) -> [String] {
            HomeCataloguePresentation(board: rows, layout: layout, hidden: hidden)
                .releaseIDs(layout: layout, expanded: folder)
        }
        precondition(visible().isEmpty)
        layout = .fresh
        precondition(visible(hidden: ["c"]) == [a, b])
        let newID = HomeCatalogueLayout.catalogue("c")
        precondition(visible() == [a, b, newID])
        layout.releaseSources = [a, b, HomeCatalogueLayout.catalogue("not-loaded")]
        precondition(visible() == [a, b] && visible(hidden: ["a"]) == [b])
        layout.pins[b] = true
        precondition(visible() == [b, a])
        let folder = layout.createFolder("Group")!
        layout.place(b, in: folder)
        precondition(visible() == [a] && visible(folder) == [b, a])
        layout.visibility[folder] = false
        precondition(visible(folder) == [a])
        layout.visibility[a] = false
        precondition(visible(folder).isEmpty)
    }

    private static func item(_ id: String, _ released: Any?, name: String = "Example",
                             type: String = "movie", fallback: String = "2026") -> CoreMeta {
        var raw: [String: Any] = ["type": type, "id": id, "name": name, "releaseInfo": fallback]
        raw["released"] = released
        return try! JSONDecoder().decode(CoreMeta.self, from: JSONSerialization.data(withJSONObject: raw))
    }

    private static func instant(_ time: String) -> Date { try! Date(time, strategy: .iso8601) }

    private static func localDays() {
        func sample(_ stamps: [String], _ now: String, _ zone: TimeZone) -> HomeReleases {
            let items = stamps.enumerated().map { item("tt123456" + String($0.offset), $0.element, name: $0.element) }
            return HomeReleases(sources: [.init(row: a, type: "movie", items: items)], history: .init(),
                                now: instant(now), zone: zone)
        }
        let boundary = ["2026-12-31", "2027-01-01", "2026-12-30", "2027-01-01T00:30:00Z",
                        "2027-01-01T09:00:00+08:00", "2027-01-01T04:00:00Z"]
        let us = sample(boundary, "2027-01-01T02:00:00Z", west)
        precondition(us.cards.map(\.name) == [boundary[4], boundary[3], boundary[0], boundary[2]])
        precondition(us.cards.map(\.today) == [true, true, true, false])
        precondition(us.refresh == instant(boundary[5]))
        let gmt = sample(boundary, "2027-01-01T02:00:00Z", utc)
        precondition(gmt.cards.map(\.name) == [boundary[4], boundary[3], boundary[1], boundary[0]])
        precondition(sample(boundary, "2027-01-03T00:00:00Z", utc).cards.isEmpty)
        let short = sample(["2026-03-28", "2026-03-29"], "2026-03-29T12:00:00Z", london)
        precondition(short.cards.map(\.today) == [true, false] && short.refresh == instant("2026-03-29T23:00:00Z"))
        let long = sample(["2026-10-24", "2026-10-25"], "2026-10-25T23:59:00Z", london)
        precondition(long.cards.map(\.today) == [true, false] && long.refresh == instant("2026-10-26T00:00:00Z"))
        let invalid = ["2026", "2026-02-29", "2026-02-29T00:00:00Z", "2026-03-01T00:00:00",
                       "2026-03-01T00:00:00Z!", "2026-03-01T01:00:00+00:80", "2026-02-28T24:00:00Z",
                       "2026-03-01T00:00:00+15:00", "2026-03-01T00:00:00.0oopsZ"]
        precondition(sample(invalid, "2026-03-01T03:00:00Z", utc).cards.isEmpty)
        let leap = sample(["2028-02-29", "2028-02-29T23:30:00.456-01:00"], "2028-03-01T01:00:00Z", utc)
        precondition(leap.cards.map(\.today) == [true, false])
    }

    private static func projection() {
        let now = instant("2026-12-27T22:00:00Z")
        let day = "2026-12-27", dated = day + "T02:00:00Z"
        let datedAlias = try! JSONDecoder().decode(CoreMeta.self, from: Data(#"{"type":"movie","id":"tt7654321","name":"Alias","released":"2026","releaseDate":"2026-12-27"}"#.utf8))
        let aliases = HomeReleases(sources: [.init(row: a, type: "movie", items: [datedAlias])],
                                   history: .init(), now: now, zone: utc)
        precondition(aliases.cards.map(\.name) == ["Alias"], "a year is not an explicit release day")
        let first = [item("tt1234567", day, name: "First"), item("tt1234568", dated, name: "Early"),
                     item("tt1234569", nil), item("tt1234570", nil, fallback: day),
                     item("tt1234571", "2027-01-01", fallback: day), item("tt1234572", 12345),
                     item("tt1234573", day, name: "https://private.invalid"), item("", day),
                     item("tt1234574", day, type: "series"), item("tt1234575", day, type: "tv")]
        let second = [item("tt1234567", day, name: "Repeated"), item("tt1234568", day + "T20:00:00Z", name: "Latest"),
                      item("tt1234576", day, name: "Same day")]
        let sources = [HomeReleases.Source(row: a, type: "movie", items: first),
                       .init(row: b, type: "movie", items: second),
                       .init(row: b, type: "series", items: [item("tt1234567", day, name: "Series", type: "series")])]
        let result = HomeReleases(sources: sources, history: .init(), now: now, zone: utc)
        precondition(result.cards.map(\.name) == ["Latest", "First", "Example", "Same day", "Series"])
        let history: VortxJSON = .object(["history": .array([.object(["type": .string("movie"),
            "metaId": .string("tt1234567"), "name": .string("First"), "watched": .bool(true), "updatedAt": .integer(1)])]),
            "continueWatching": .array([])])
        let hide = HomeWatchHistory.read(history, options: .init(visibility: .hide), now: 2)
        let hidden = HomeReleases(sources: sources, history: hide, now: now, zone: utc)
        precondition(hidden.cards.map(\.name) == ["Latest", "Example", "Same day", "Series"])
        let many = (0..<100).map { item("tt" + String(1_000_000 + $0), day) }
        let bounded = HomeReleases(sources: [.init(row: a, type: "movie", items: many + second)],
                                   history: .init(), now: now, zone: utc)
        precondition(bounded.cards.count == HomeReleases.limit && bounded.cards.first?.name == "Latest")
    }

    private static func providerIdentities() {
        let now = instant("2026-12-27T22:00:00Z")
        let day = "2026-12-27", later = day + "T12:00:00Z"
        let movies = [
            item("tt1234567", day), item("tmdb:movie:47", day, name: "Preferred"),
            item("Opaque:A", day), item("opaque:A", day), item("tmdb:tv:47", day),
            item("tmdb:movie:047", day), item("tt0000000", day), item("tmdb:0", day)
        ]
        let aliases = [item("imdb:tt1234567", later, name: "Newest"), item("tmdb:47", day),
                       item("Opaque:A", day), item("imdb:tt1234567:1:3", day)]
        let series = ["tt1234567", "tmdb:47", "tmdb:tv:47", "tmdb:series:47",
                      "tmdb:movie:47", "tt1111111", "tt1111111:1:3", "tmdb:tv:47:1:3",
                      "tvdb:47:1:3", "tvdb:47:4", "tvdb:0", "tvdb:movie:47", "tvdb:tv:47", "tvdb:47",
                      "tvdb:series:47", "Opaque:47:1:3", "kitsu:7:5", "kitsu:7", "mal:0", "anidb:51:7"]
            .map { item($0, day, type: "series") }
        let sources = [HomeReleases.Source(row: a, type: "movie", items: movies),
                       .init(row: b, type: "movie", items: aliases),
                       .init(row: b, type: "series", items: series)]
        let cards = HomeReleases(sources: sources, history: .init(), now: now, zone: utc).cards
        let ids = cards.map(\.id)
        precondition(ids == ["imdb:tt1234567", "tmdb:movie:47", "Opaque:A", "opaque:A",
                             "tt1234567", "tmdb:47", "tt1111111", "tvdb:tv:47", "Opaque:47:1:3", "kitsu:7"], "release detail routes: \(ids)")
        precondition(cards[0].name == "Newest" && cards[0].row == b && cards[0].type == "movie")
        precondition(cards[1].name == "Preferred" && cards[1].row == a && cards[5].type == "series")
        precondition(Set(cards.map(\.focusID)).count == cards.count)
        let opaque = ["tt7Feed", "tt7feed", "Other", "other"].map { item($0, day) }
        let separate = HomeReleases(sources: [.init(row: a, type: "movie", items: opaque)],
                                    history: .init(), now: now, zone: utc)
        precondition(separate.cards.map(\.id) == opaque.map(\.id), "an opaque id may start with tt and a digit")
        print("PASS provider aliases retain the newest original route, resolve ties by source, preserve opaque case and exclude episodes")
    }

    private static func cancellation() async {
        let work = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let source = HomeReleases.Source(row: a, type: "movie", items: [item("tt1234567", "2026-12-27")])
            return HomeReleases(sources: [source], history: .init(), now: instant("2026-12-27T22:00:00Z"), zone: utc)
        }
        let result = await work.value
        precondition(result.cards.isEmpty)
    }
}

import Foundation

/// Run with scripts/test-apple-pick-together.sh. All previews are synthetic.
@main enum PickTogetherTests {
    typealias Person = PickTogether.Person
    typealias Title = PickTogether.Title

    static func item(_ id: String, _ genres: [String] = ["Drama"], rating: [String] = ["PG"],
                     runtime: [String] = ["90 min"], type: String = "movie", name: String = "Feature",
                     fields: [String: Any] = [:]) -> CoreMeta {
        let links = genres.map { ["category": "Genres", "name": $0] }
            + rating.map { ["category": "Certification", "name": $0] }
            + runtime.map { ["category": "Runtime", "name": $0] }
        var value: [String: Any] = ["type": type, "id": id, "name": name, "links": links]
        value.merge(fields) { _, new in new }
        return try! JSONDecoder().decode(CoreMeta.self, from: JSONSerialization.data(withJSONObject: value))
    }

    static func catalog(_ items: [CoreMeta], type: String = "movie", root: String? = "root",
                        base: String = "https://fixture.invalid/manifest.json") -> CoreDiscover {
        let request = CoreResourceRequest(base: base, path: .init(resource: "catalog", type: type, id: "top"))
        return .init(selectable: .init(types: [], catalogs: [], extra: [], nextPage: nil),
                     catalog: [.init(pageGeneration: root, request: request, content: .ready(items))], retryRequest: nil)
    }

    static func pool(_ items: [CoreMeta], filters: DiscoverFilters = .empty, type: String = "movie") -> [Title] {
        PickTogether.titles(in: catalog(items, type: type), filters: filters, region: "GB") { _, id in id != "dismissed" }
    }

    static func admission() {
        let typed = item("tmdb:movie:42", fields: ["releaseInfo": "2022"])
        let plain = item("tmdb:42", fields: ["releaseInfo": "2022"])
        precondition(pool([typed, plain]).map(\.meta.id) == [typed.id])
        precondition(pool([plain, typed]).map(\.meta.id) == [plain.id])
        precondition(!pool([typed])[0].agrees(with: pool([plain])[0]), "a tap must keep the exact route")
        for (id, hidden) in [(typed.id, plain.id), (plain.id, typed.id), ("tt1000001", "imdb:tt1000001"),
                            ("imdb:tt1000001", "tt1000001"), ("tmdb:movie:992", "tt9000021")] {
            let rows = PickTogether.titles(in: catalog([item(id)]), filters: .empty) { _, id in id != hidden }
            precondition(rows.isEmpty)
        }
        let vetoes = [item(plain.id, fields: ["hidden": true]), item(plain.id, rating: ["R"]),
            item(plain.id, runtime: ["125 min"]), item(plain.id, ["Horror"]),
            item(plain.id, fields: ["releaseInfo": "2025"]), item(plain.id, fields: ["released": "2024-10-05"]),
            item(plain.id, fields: ["behaviorHints": ["maturityRating": "R"]])]
        for veto in vetoes {
            precondition(pool([typed, veto]).isEmpty && pool([veto, typed]).isEmpty)
        }
        precondition(pool([item("self", fields: ["releaseInfo": "2021", "releaseDate": "2023-01-01"])]).isEmpty)
        precondition(pool([item("self", fields: ["maturityRating": "R"])]).isEmpty)
        precondition(pool([item("self", fields: ["behaviorHints": ["certification": "R"]])]).isEmpty)
        for fields in [["releaseInfo": "2021", "year": 2023], ["releaseInfo": "2022", "release_date": "2023-01-01"],
                       ["releaseDate": "2099-01-30"], ["scheduled": true], ["behaviorHints": ["isScheduled": true]]]
            as [[String: Any]] {
            precondition(pool([item("self", fields: fields)]).isEmpty)
        }
        let hint = item("tmdb:42", fields: ["releaseInfo": "2022", "behaviorHints": ["defaultVideoId": "tt1000001"]])
        let imdb = item("tt1000001", fields: ["releaseInfo": "2022"])
        precondition(pool([typed, imdb, hint]).map(\.meta.id) == [typed.id])
        let bridged = PickTogether.titles(in: catalog([typed, hint]), filters: .empty) { _, id in id != "tt1000001" }
        precondition(bridged.isEmpty)
        let aliases = [item("tmdb:tv:42", type: "series"), item("tmdb:42", type: "series")]
        precondition(pool(aliases, type: "series").map(\.meta.id) == ["tmdb:tv:42"])
        let opaque = ["Example:one", "example:one", "a:\u{e9}", "a:e\u{301}"]
        precondition(pool(opaque.map { item($0) }).map { Data($0.meta.id.utf8) } == opaque.map { Data($0.utf8) })
        print("PASS typed aliases, retained routes, opaque bytes, late vetoes and contradictory release or certification")
    }

    static func main() {
        admission()
        var group = PickTogether()
        let film = item("first", ["Drama", "Comedy"])
        let titles = pool([film, item("second", ["Comedy"])])
        precondition(group.people.count == 2 && group.ranked(titles).isEmpty)
        group.resize(1)
        group.resize(7)
        precondition(group.people.count == 2)
        group.resize(6)
        for index in 0..<5 { group.confirm(index) }
        precondition(group.ranked(titles).isEmpty)
        group.confirm(5)
        precondition(group.ranked(titles).count == 2)
        group.edit(0) { $0.cycle("Drama") }
        precondition(group.ranked(titles).isEmpty && group.people[0].likes == ["Drama"])
        group.edit(0) { $0.cycle("Drama") }
        group.confirm(0)
        precondition(group.people[0].avoids == ["Drama"] && group.people[0].likes.isEmpty)
        precondition(group.ranked(titles).map(\.title.meta.id) == ["second"])
        group.edit(0) { $0.cycle("Drama") }
        precondition(group.people[0].avoids.isEmpty)
        group.resize(2)
        precondition(group.people.count == 2 && group.ranked(titles).isEmpty)
        print("PASS 2–6 explicit votes, revocation on edits and roster changes, genre veto")

        let votes = [Person(likes: ["Drama", "Action", "Mystery"]), Person(likes: ["Comedy"])]
        let fair = pool([item("one", ["Drama", "Action", "Mystery"]), film, item("other", ["Thriller"])])
        let matches = PickTogether.rank(fair, for: votes)
        precondition(matches.map(\.title.meta.id) == ["first", "one"])
        precondition(matches[0].supporters == 2 && matches[0].genres == ["Comedy", "Drama"])
        precondition(PickTogether.rank(fair, for: [Person()]).isEmpty)
        precondition(PickTogether.rank(fair, for: Array(repeating: Person(), count: 7)).isEmpty)
        var deck = PickTogether.Deck(matches)
        precondition(deck.current?.title.meta.id == "first")
        deck.next()
        precondition(deck.current?.title.meta.id == "one")
        deck.next()
        precondition(deck.current?.title.meta.id == "first")
        var empty = PickTogether.Deck([])
        empty.next()
        precondition(empty.current == nil)
        let films = pool([item("calm", ["Drama"]), item("fun", ["Comedy", "Family"]),
                          item("trip", ["Action", "Adventure"]), item("tense", ["Mystery"])])
        let upbeat = Person(mood: .upbeat)
        let moods = PickTogether.rank(films, for: [upbeat, Person()])
        precondition(moods.map(\.title.meta.id) == ["fun", "calm", "trip", "tense"])
        precondition(moods.first?.moods == [.upbeat] && moods[1].moods.isEmpty)
        precondition(PickTogether.rank(films, for: [upbeat, Person(mood: .heartfelt)]).first?.title.meta.id == "calm")
        precondition(PickTogether.rank(films, for: [upbeat, Person(likes: ["Mystery"])], broaden: true).first?.title.meta.id == "tense")
        precondition(PickTogether.rank(films, for: [upbeat, Person(avoids: ["Comedy"])], broaden: true).count == 3)
        precondition(PickTogether.rank(films, for: [Person(mood: .adventurous), Person()]).first?.title.meta.id == "trip")
        precondition(PickTogether.rank(films, for: [Person(mood: .suspenseful), Person()]).first?.title.meta.id == "tense")
        print("PASS one mood vote per person, stable ties, explicit likes and vetoes first")

        let short = Person(length: .short)
        let lengths = pool([item("long", runtime: ["132 min"]), film])
        precondition(PickTogether.rank(lengths, for: [short, Person()]).first?.title.meta.id == "first")
        let broader = [Person(likes: ["Horror"], avoids: ["Mystery"]), Person(minutes: 100, ceiling: .pg)]
        precondition(PickTogether.rank(fair, for: broader).isEmpty)
        precondition(PickTogether.rank(fair, for: broader, broaden: true).map(\.title.meta.id) == ["first", "other"])
        print("PASS equal votes, actual matched genres and length preferences, explicit broadening keeps vetoes")

        let constrained = [Person(minutes: 120, ceiling: .teen), Person(minutes: 90, ceiling: .pg)]
        func accepted(_ items: [CoreMeta], type: String = "movie") -> [String] {
            PickTogether.rank(pool(items, type: type), for: constrained).map(\.title.meta.id)
        }
        precondition(accepted([film, item("ok", runtime: ["1h 30m", "90 minutes"]),
                               item("late", runtime: ["91 min"]), item("old", rating: ["PG-13"])]) == ["first", "ok"])
        for field in [[], [" "], ["unrated"], ["G", "PG-13"], ["PG", "unknown"], ["PG-13?"], ["18+"], ["TV-MA"]] {
            precondition(accepted([item("rating", rating: field)]).isEmpty)
        }
        for field in [[], [""], ["0"], ["0m"], ["-2m"], ["89.5"], ["90 sec"], ["1h 70m"], ["45", "90"],
                      ["90 min", "bad"], ["15 to 40 min"], ["0000000090"], [String(repeating: "9", count: 200)]] {
            precondition(accepted([item("time", runtime: field)]).isEmpty)
        }
        precondition(accepted([item("no-episode", type: "series")], type: "series").isEmpty)
        precondition(accepted([film, item("first", rating: ["R"])]).isEmpty)
        precondition(accepted([film, item("first", runtime: ["110 min"])]).isEmpty)
        precondition(accepted([film, film]) == ["first"])
        precondition(pool([item("unknown", rating: [], runtime: [])]).count == 1)
        precondition(pool([item("unknown", rating: [], runtime: [])], filters: .init(ageRatings: ["G"])).isEmpty)
        precondition(pool([item("unknown", rating: [], runtime: [])], filters: .init(maxMinutes: 90)).isEmpty)
        precondition(pool([film], filters: .init(excludedGenres: ["Comedy"])).isEmpty)
        print("PASS strict minimum limits, conflicting, malformed or missing data, uncertain series and sparse previews")

        let direct = item("direct", [], rating: [], runtime: [],
                          fields: ["genres": ["Comedy"], "certification": "PG", "runtime": "1h 20m"])
        let conflict = item("conflict", fields: ["runtime": "98 min"])
        let conflictingRating = item("age", fields: ["ageRating": "PG-13"])
        let invalid = item("invalid", fields: ["contentRating": [1], "duration": -43])
        let privateTitles = ["adult", "isAdult", "sensitive", "nsfw", "hidden", "isHidden", "isSensitive", "isNSFW"]
            .enumerated().map { item("flag-\($0.offset)", fields: [$0.element: true]) }
        let directMatches = accepted([direct, conflict, conflictingRating, invalid] + privateTitles)
        guard directMatches == ["direct"] else {
            print("FAIL top-level preview fields. Expected only direct, got", directMatches)
            exit(1)
        }
        precondition(pool([direct]).first?.genres == ["Comedy"])
        precondition(pool([direct], filters: .init(excludedGenres: ["Comedy"])).isEmpty)
        precondition(pool([direct], filters: .init(maxMinutes: 60)).isEmpty)
        precondition(pool([direct], filters: .init(ageRatings: ["G"])).isEmpty)
        precondition(pool([item("stillPublic", fields: ["adult": false])]).count == 1)
        print("PASS direct and link facts agree, explicit sensitive markers, typed malformed data and active filters")

        let malformedRatings = [
            item("numeric-age", rating: [], fields: ["ageRating": 18]),
            item("numeric-cert", rating: [], fields: ["certification": 18]),
            item("mixed-rating", rating: ["G"], fields: ["contentRating": 18]),
            item("nested-rating", rating: [], fields: ["rated": ["value": 18]]),
            item("link-rating", fields: ["links": [["category": "certification", "name": 18]]])
        ]
        let unguarded = pool(malformedRatings)
        guard unguarded.isEmpty else {
            print("FAIL malformed supplied ratings survived without an age limit", unguarded.map(\.meta.id))
            exit(1)
        }
        print("PASS numeric ageRating and certification, malformed, conflicting and non-string link ratings")

        let guarded = item("base", rating: ["G"])
        let denied: [[String: Any]] = [
            ["regionBlocked": true], ["dismissed": true], ["isLive": true], ["availableInRegion": false],
            ["behaviorHints": ["adult": true]], ["behaviorHints": ["isLive": true]],
            ["behaviorHints": ["regionBlocked": true]], ["behaviorHints": ["hidden": true]],
            ["certification": "G", "rated": "R"], ["mpaaRating": "R"], ["runtimeMinutes": 180],
            ["durationMinutes": 92], ["runtimeMinutes": -1], ["runtimeMinutes": "invalid"],
            ["allowedRegions": ["ZZ"]], ["blockedRegions": ["GB"]]
        ]
        let mixed = denied.enumerated().map { item("row-\($0.offset)", rating: ["G"], fields: $0.element) }
        let valid = [guarded, item("known", rating: ["G"], runtime: [], fields: ["runtimeMinutes": 90])]
        let allowed = PickTogether.rank(pool(mixed + valid), for: [Person(minutes: 90, ceiling: .general), Person()])
        guard allowed.map(\.title.meta.id) == ["base", "known"] else {
            print("FAIL conflicting aliases, territory or visibility hints", allowed.map(\.title.meta.id))
            exit(1)
        }
        precondition(pool([item("local", fields: ["allowedRegions": ["gb"], "blockedRegions": ["US"]])]).count == 1)
        precondition(pool([item("abroad", fields: ["availableRegions": ["US"]])]).isEmpty)
        print("PASS alias conflict, duration bounds and explicit regional, dismissal and behavior hints")

        let blends = pool([item("adventure", ["Action & Adventure"]), item("space", ["Sci-Fi & Fantasy"]),
                           item("science", ["Science Fiction"]), item("separate", ["Sci-Fi"])])
        let veto = PickTogether.rank(blends, for: [Person(avoids: ["Action", "Fantasy"]), Person(avoids: ["Sci-Fi"])])
        let reverse = PickTogether.rank(blends, for: [Person(avoids: ["Science Fiction"]), Person()])
        let explicitTitles = ["NC-17", "X", "R18", "18"].enumerated().map {
            item("safety-\($0.offset)", rating: [$0.element])
        }
        let explicitRows = pool(explicitTitles + [item("hint", fields: ["links": [["category": "adult", "name": "true"]]]),
                                                 item("word", name: "Explicit Film"), item("word2", ["Explicit"])])
        guard veto.isEmpty, reverse.map(\.title.meta.id) == ["adventure"], explicitRows.isEmpty else {
            print("FAIL compound genre vetoes, rating exclusions", veto.map(\.title.meta.id), explicitRows.map(\.meta.id))
            exit(1)
        }
        print("PASS compound genre and synonym vetoes, explicit markers, genre, title and certifications")

        let visibility: [(String, Any)] = [("private", true), ("isPrivate", true), ("visible", false),
            ("available", false), ("regionAvailable", false), ("live", true), ("hasScheduledVideos", true),
            ("blockedRegions", ["GB"]), ("allowedRegions", ["US"])]
        for (key, value) in visibility {
            let fields = item("direct", fields: [key: value])
            let hint = item("nested", fields: ["behaviorHints": [key: value]])
            let link = item("linked", fields: ["links": [["category": key, "name": String(describing: value)]]])
            let exposed = pool([fields, hint, link])
            guard exposed.isEmpty else {
                print("FAIL exposed visibility marker", key, exposed.map(\.meta.id))
                exit(1)
            }
        }
        let publicHints: [String: Any] = ["available": true, "visible": true, "private": false,
            "regionAvailable": true, "live": false, "hasScheduledVideos": false, "allowedRegions": ["GB"]]
        precondition(pool([item("ordinary", fields: ["behaviorHints": publicHints])]).count == 1)
        print("PASS private, visibility, availability, live and territory markers in fields, hints and links")

        let unsafe = [item("dismissed"), item("x", ["Adult"]), item("x2", ["Hentai"]), item("s", name: "token=example"),
                      item("private", name: "https://example.invalid"), item("live", type: "tv"), item(" ")]
        precondition(pool(unsafe).isEmpty)
        precondition(PickTogether.titles(in: catalog([film], root: nil), filters: .empty) { _, _ in true }.isEmpty)
        precondition(PickTogether.safeCatalog("Popular") && !PickTogether.safeCatalog("My Watchlist"))
        precondition(!PickTogether.safeCatalog("For You") && !PickTogether.safeCatalog("XXX 18+"))
        guard ["My Movies", "Recently played", "adult_content", "Saved Films", "My Picks", "NSFW_Archive"]
            .allSatisfy({ !PickTogether.safeCatalog($0) }) else {
            print("FAIL private and sensitive rows")
            exit(1)
        }
        for base in ["https://guest@fixture.invalid/manifest.json", "https://fixture.invalid/manifest.json?key=example",
                     "https://fixture.invalid/private-token/manifest.json", "https://fixture.invalid/manifest.json#fragment",
                     "http://fixture.invalid/manifest.json", "invalid"] {
            guard PickTogether.titles(in: catalog([film], base: base), filters: .empty, allows: { _, _ in true }).isEmpty else {
                print("FAIL private or credential-bearing catalog supplied a pick")
                exit(1)
            }
        }
        let publicPath = catalog([film], base: "https://fixture.invalid/catalog/v2/manifest.json")
        precondition(PickTogether.titles(in: publicPath, filters: .empty) { _, _ in true }.count == 1)
        print("PASS group picks exclude configured or credential-bearing origins")
        let rows = Array(repeating: film, count: 100_000)
        var scanned = 0
        let start = Date()
        let bounded = PickTogether.titles(in: catalog(rows), filters: .empty) { _, _ in scanned += 1; return true }
        precondition(bounded.count == 1 && scanned > 0 && scanned <= PickTogether.limit && PickTogether.limit <= 240)
        print("PASS sensitive, dismissed and hidden inputs, 100000 previews, \(scanned) inspections in \(Date().timeIntervalSince(start))s")
    }
}

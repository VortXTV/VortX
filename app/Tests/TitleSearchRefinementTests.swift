import Foundation

@main
enum TitleSearchRefinementTests {
    typealias Search = TitleSearchRefinement

    static func card(_ id: String, _ name: String, type: String = "movie", provider: String = "one",
                     _ facts: [String: Any] = [:]) throws -> CoreMeta {
        var fields = facts
        fields["id"] = id
        fields["type"] = type
        fields["name"] = name
        var card = try JSONDecoder().decode(CoreMeta.self, from: JSONSerialization.data(withJSONObject: fields))
        card.listingProvider = provider
        card.listingCatalog = "visible"
        return card
    }

    static func saved(_ id: String, _ name: String, _ flags: [String: Bool] = [:]) throws -> CoreCWItem {
        var fields: [String: Any] = ["_id": id, "name": name, "type": "movie", "state": [:]]
        for (key, value) in flags { fields[key] = value }
        return try JSONDecoder().decode(CoreCWItem.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    @MainActor static func main() async throws {
        SearchAccessFixture.verify()
        var checks = 0
        func expect(_ ok: @autoclosure () -> Bool, _ message: String) {
            guard ok() else { print("FAIL  " + message); exit(1) }
            checks += 1
        }

        let beginning = try card("a", "Ferry")
        let coming = try card("s", "From", type: "series")
        let related = try card("m", "Spider-Man: Far From Home")
        let fixtureExact = try card("m", "Spider-Man: Far From Home", provider: "new")
        let excluded = try card("ad", "Forbidden", ["ageRestricted": true])
        let savedMovie = try saved("u", "Fólk")
        let removed = try saved("x", "Forbidden", ["removed": true])
        await SearchReadinessFixture.verify(first: coming, saved: savedMovie)
        var fixtureFirst = LiveTitleMatches(query: " f ")
        for item in [related, beginning, beginning, coming, excluded] { fixtureFirst.include(item) }
        for item in [savedMovie, removed] { fixtureFirst.includeSaved(item) }
        expect(fixtureFirst.items.map(\.id) == ["a", "s", "u"], "one letter shows distinct visible prefixes, including saved")
        var continued = LiveTitleMatches(query: "from")
        for item in [related, coming, beginning] { continued.include(item) }
        expect(continued.items.map(\.id) == ["s", "m"], "exact series wins over a partial movie")
        var fixtureSingle = LiveTitleMatches(query: "fol")
        fixtureSingle.includeSaved(savedMovie)
        expect(fixtureSingle.items.first?.name == "Fólk", "diacritic-insensitive local card")
        // The shape in which film catalogues send every show.
        let scheduled = try card("tt9335498", "Demon Slayer", type: "series",
                                 ["behaviorHints": ["defaultVideoId": NSNull(), "hasScheduledVideos": true] as [String: Any]])
        var typedShow = LiveTitleMatches(query: "demon")
        typedShow.include(scheduled)
        expect(typedShow.items.map(\.id) == ["tt9335498"], "a show appears while typing, not only films")
        var blank = LiveTitleMatches(query: " ")
        blank.include(beginning)
        expect(blank.items.isEmpty, "clearing never shows old titles")
        let ordered = LiveTitleMatches.ranked([beginning, related, coming], for: "FROM")
        expect(ordered.map(\.id) == ["s", "m", "a"], "server fuzzy hits retained after direct matches")
        expect(LiveTitleMatches.ranked([beginning, fixtureExact], for: "Spider-Man: Far From Home").first?.listingProvider == "new",
               "provider result remains authoritative")
        let mixedJSON = #"[{"type":"movie","id":"a","name":"Ferry"},{"id":"missing-name","type":"movie"},false,{"type":"series","id":"s","name":"From"}]"#
        let decoded = try JSONDecoder().decode([CoreSearchCard].self, from: Data(mixedJSON.utf8))
        expect(decoded.compactMap(\.card).map(\.id) == ["a","s"], "one malformed result cannot blank a provider")
        let movie = try card("same", "Lumière", ["year": 1986, "country": "FR", "edition": "Festival cut",
            "aliases": ["Light", "Night sky", "https://invalid.invalid"], "original_title": "Soleil",
            "cast": ["Mira Star", "Other Artist"]])
        let remake = try card("same", "Lumière", provider: "two", ["releaseInfo": "2018", "region": "GB",
            "cut": "Extended", "alternateTitles": [["title": "Another Light"]]])
        let series = try card("same", "Lumière", type: "series", ["releaseInfo": "2018–2020",
            "origin_country": ["GB", "IE"], "videos": [["id": "opaque:A", "season": 2, "episode": 8]],
            "links": [["category": "AKA", "name": "A different story"]]])
        let special = try card("same", "Lumière", type: "series", ["videos": [["id": "opaque:B", "season": 0, "episode": 1]]])
        let sparse = try card("other", "Lumière", ["year": ["oops"], "aliases": 7, "season": -1, "region": "???"])
        let collection = [movie, remake, series, special, sparse]
        let providers = ["one": Search.Provider(name: "First", types: ["movie", "series"]),
                         "two": Search.Provider(name: "Second", types: ["movie"])]
        func project(_ cards: [CoreMeta], query: String = "lumiere", library: [CoreCWItem] = []) -> Search {
            Search(query: query, results: cards, saved: library, providers: providers, hidden: ["missing"],
                   region: "GB", allows: { _, id in id != "excluded" && id != "imdb:tt1234567" })
        }
        let all = project(collection)
        expect(all.hits.count == 5 && Set(all.hits.map(\.id)).count == 5, "keep editions, providers, episode numbering and sparse rows")
        expect(all.hits.map(\.route) == ["same", "same", "same", "same", "other"], "do not rewrite or sort launch IDs")
        expect(all.hits.map(\.source) == ["First", "Second", "First", "First", "First"], "show catalogue provenance")
        expect(all.hits.first?.edition == "Festival cut", "distinguish named cuts")
        expect(all.years == ["2018", "1986"] && all.regions == ["FR", "GB", "IE"] && all.seasons == [0, 2], "facets use real metadata")
        var filter = Search.Filter()
        filter.kind = "series"
        filter.year = "2018"
        filter.season = 2
        filter.region = "IE"
        filter.title = "different story"
        expect(all.matches(filter).map(\.route) == ["same"] && all.matches(filter).first?.type == "series", "intersect type, year, explicit season, country and AKA")
        filter.season = 8
        expect(all.matches(filter).isEmpty, "a season never comes from episode or bare ID")
        filter = .init()
        expect(all.matches(filter).count == 5, "reset restores source order, including unknowns")
        for name in ["lumiere", "night SKY", "soleil", "Another light"] {
            filter.title = name
            expect(!all.matches(filter).isEmpty, "match title, alias, alternate and original names locally")
        }
        filter.title = "invalid.invalid"
        expect(all.matches(filter).isEmpty, "never render locator-like aliases")
        let paged = project(collection + [try card("late", "After", ["aliases": ["Another light"]])])
        filter.title = "another light"
        expect(paged.matches(filter).map(\.route) == ["same", "late"], "a later page respects existing choices")
        let library = try [saved("local", "Луна"), saved("log", "Luna", ["previouslyWatched": true]),
                           saved("removed", "Luna", ["removed": true]), saved("temp", "Luna", ["temp": true]),
                           saved("station", "Luna", ["isLive": true]), saved("excluded", "Luna"), saved("miss", "Mars")]
        let local = project([], query: "luna", library: library)
        expect(local.hits.map(\.route) == ["local"] && local.hits.first?.source == nil, "only matching visible saved titles survive transliteration")
        expect(local.hits.first?.year == nil && local.seasons.isEmpty, "saved rows never inherit catalogue facts")
        let denied = try [card("a", "Hidden", ["hidden": true]), card("b", "Adults", ["adult": true]),
                          card("c", "Blocked", ["blockedRegions": ["GB"]]), card("d", "Bad", ["ageRating": "NC-17"]),
                          card("e", "Removed", provider: "uninstalled"), card("f", "Toggle", type: "series", provider: "two"),
                          card("g", "Station", type: "tv"), card("tt1234567", "Hidden alias"), card("excluded", "Denied")]
        var hidden = movie
        hidden.listingCatalog = "missing"
        expect(project(denied + [hidden]).hits.isEmpty, "visibility, age, aliases, installation, catalogue, search toggle and live gates")
        let unusual = try [card("シリーズ:1", "Luna", type: "series",
                                 ["seasons": [["season_number": 2], ["number": 4]], "country": "GB, IE"]),
                           card("title:e\u{301}", "First"), card("title:é", "Second")]
        let exact = project(unusual)
        expect(exact.hits.map { Data($0.route.utf8) } == unusual.map { Data($0.id.utf8) },
               "Unicode composition and opaque launch IDs remain byte-exact")
        expect(exact.seasons == [2, 4] && exact.regions == ["GB", "IE"], "explicit season records and multiple countries")
        let forged = try JSONDecoder().decode(CoreMeta.self, from: Data(#"{"id":"same","name":"Test","type":"movie","listingCatalog":"visible","listingProvider":"one"}"#.utf8))
        expect(project([forged]).hits.isEmpty, "payloads cannot claim a trusted catalogue identity")
        let manyCredits = try (0..<5).map { group in
            try card("cast-\(group)", "Title", ["cast": (0..<32).map { "Credit \(group) \($0)" }])
        }
        expect(project([movie] + manyCredits, query: "Mria Star").suggestion == nil,
               "an incomplete candidate scan cannot claim a unique name")
        let spelling = project(collection, query: "Mria Star")
        expect(spelling.suggestion == "Mira Star", "one adjacent swap offers an explicit person refinement")
        filter = .init()
        filter.person = spelling.suggestion
        expect(spelling.matches(filter).map(\.edition) == ["Festival cut"], "select the person without changing the query or issuing another search")
        for input in ["Mra Star", "Mirra Star", "Mira Stor"] {
            expect(Search.nearby(input, in: ["Mira Star"]) == "Mira Star", "single insertion, deletion or substitution")
        }
        for input in ["Mira Star", "Mira", "M1ra Star", "Many Other", String(repeating: "x", count: 4096)] {
            expect(Search.nearby(input, in: ["Mira Star"]) == nil, "skip exact, short, invalid, distant and oversized names")
        }
        expect(Search.nearby("Mirx Star", in: ["Mira Star", "Miro Star"]) == nil, "ambiguous candidates never prompt")
        expect(Search.nearby("Mria Star", in: ["Mira Star", "Mria Star"]) == nil, "an exact name blocks other suggestions")
        expect(Search.nearbyPerson("Mria Star", in: [(81, "Mira Star"), (105, "Mira Sun")]) == 81,
               "select the exact visible person ID")
        expect(Search.nearbyPerson("Mria Star", in: [(81, "Mira Star"), (105, "Mira Star")]) == nil,
               "homonyms cannot auto-select one person route")
        expect(Search.nearbyPerson("Mria Star", in: [(-1, "Mira Star")]) == nil,
               "name-only cast rows never become person links")
        let aliasClaim = try card("tmdb:123", "Claim", ["behaviorHints": ["defaultVideoId": "tt1234567"]])
        let secondClaim = try card("tmdb:movie:123", "Claim")
        expect(project([aliasClaim, secondClaim]).hits.isEmpty, "a hidden verified movie alias masks every linked catalogue row")
        let directAlias = try card("tmdb:123", "Claim", ["defaultVideoId": "tt1234567"])
        expect(project([directAlias, secondClaim]).hits.isEmpty, "a direct default video honors the same verified movie mask")
        let hiddenNames = try card("n", "Example", ["aliases": [["title": "Omitted", "hidden": true],
            ["title": "Refused", "adult": true], ["title": "Visible", "iso_3166_1": "GB"]]])
        expect(project([hiddenNames]).hits.first?.names == ["Example", "Visible"], "nested hidden or adult names cannot become hints")
        var narrow = Search.Filter()
        narrow.kind = "movie"
        narrow.year = "1986"
        let single = all.matches(narrow)
        expect(single.count == 1 && !all.allowsDetails(for: single[0]), "filters cannot hide an incompatible edition to enable an ambiguous link")
        var repeated = movie
        repeated.listingProvider = "two"
        let ordinary = project([movie, repeated])
        expect(ordinary.hits.count == 2 && ordinary.hits.allSatisfy(ordinary.allowsDetails), "equivalent provider repeats preserve access")
        let cut = try card("same", "Lumière", provider: "two", ["year": 1986, "edition": "Theatrical"])
        let collided = project([movie, cut])
        expect(!collided.allowsDetails(for: collided.hits[0]), "different named cuts cannot share a generic detail link")
        let swapped = try card("same", "Lumière", type: "series", ["videos": [["id": "opaque:A", "season": 3, "episode": 1]]])
        let mismatch = project([series, swapped])
        expect(mismatch.hits.allSatisfy { !mismatch.allowsDetails(for: $0) }, "the same episode ID with different coordinates fails closed")
        let otherID = try card("same", "Lumière", type: "series", ["videos": [["id": "opaque:Other", "season": 2, "episode": 8]]])
        let different = project([series, otherID])
        expect(!different.allowsDetails(for: different.hits[0]), "different IDs with the same episode coordinates fail closed")
        let independent = project([movie, series])
        expect(independent.hits.allSatisfy(independent.allowsDetails), "the same raw ID across media types remains independent")
        let addon = VortxResourceAddon(id: "one", transportUrl: "https://fixture.invalid/manifest.json", manifest: nil)
        func page(_ text: String, at skip: Int, searching: Bool = true) throws -> VortxResourceSnapshot {
            var extra = searching ? [["search", "Sky"]] : []
            if skip > 0 { extra.append(["skip", String(skip)]) }
            let request = VortxResourceRequest(resource: .catalog, type: "movie", id: "all", extra: extra)
            let payload = try JSONDecoder().decode(VortxJSON.self, from: Data(text.utf8))
            let group = VortxResourceGroup(addonId: addon.id, status: .ready, content: .object(["metas": payload]), error: nil)
            return .init(ownerID: "fixture", requestID: "p\(skip)", generation: 1, request: request,
                         groups: [group], sourceURLs: [addon.id: addon.transportUrl])
        }
        let firstRows = #"[{"id":"m","type":"movie","name":"Sky","year":2020,"cut":"Festival"},{"id":"m","type":"movie","name":"Sky","year":2020,"cut":"Extended"}]"#
        let laterRows = #"[{"id":"m","type":"movie","name":"Sky","year":2020,"cut":"Extended"},{"id":"m","type":"movie","name":"Sky","year":2022}]"#
        let firstPage = try page(firstRows, at: 0)
        let lookupTitle = VortxJSON.object(["id":.string("m"), "type":.string("movie"), "name":.string("From")])
        for (name, denial) in [("hiddenFromSearch", VortxJSON.bool(true)), ("visible", .bool(false)),
                               ("permissions", .object(["private": .bool(true)]))] {
            let envelope = VortxResourceGroup(addonId: addon.id, status: .ready,
                content: .object(["metas": .array([lookupTitle]), name: denial]), error: nil)
            let response = try VortxResourceProjection.entry(envelope, request: firstPage.request, registry: [addon])
            let raw = response["content"]!["content"]!
            let fromHome = try raw.decode([CoreMeta].self)
            var typing = LiveTitleMatches(query: "F")
            fromHome.forEach { typing.include($0) }
            let direct = try raw.decode([CoreSearchCard].self).compactMap(\.card)
            expect(fromHome.count == 1 && typing.items.isEmpty && direct.isEmpty, "provider envelope preserves \(name) in both search paths")
            if name == "hiddenFromSearch" {
                expect(fromHome[0].liveAllowance.permitsSinglePlayback, "search-only refusal leaves playback alone")
            }
        }
        for flags: [String: Any] in [["permissions": ["visible": false]], ["hidden_from_search": true],
                                    ["withdrawn": true], ["behaviorHints": ["private": true]]] {
            let item = try card("deny", "From", flags)
            var typing = LiveTitleMatches(query: "F")
            typing.include(item)
            expect(typing.items.isEmpty, "local result honors explicit provider denial")
        }

        let fast = try VortxResourceProjection.entry(firstPage.groups[0], request: firstPage.request, registry: [addon])
        expect(fast["content"]?["content"]?.array?.count == 2, "first incremental response keeps separate cuts")
        let board = try VortxResourceProjection.board(pages: [firstPage, page(laterRows, at: 2), page(laterRows, at: 4)], registry: [addon])
        let pages = board["catalogs"]?.array?.first?.array ?? []
        expect(pages.map { $0["content"]?["content"]?.array?.count } == [2, 1, 0], "keep new editions, skip boundary overlaps and stop repeated pages")
        expect(pages.allSatisfy { $0["content"]?["sourceCount"]?.projectedUInt64 == 2 }, "provider offsets always use raw counts")
        func cards(_ board: VortxJSON) throws -> [CoreMeta] {
            try (board["catalogs"]?.array?.first?.array ?? []).flatMap {
                try $0["content"]!["content"]!.decode([CoreSearchCard].self).compactMap(\.card)
            }
        }
        let editions = try cards(board)
        expect(editions.count == 3 && editions.allSatisfy { !$0.liveAllowance.permitsSinglePlayback },
               "distinct years for one ID stay listed without authorizing ambiguous playback")
        let unplayable = try page(#"[{"id":"m","type":"movie","name":"Sky","canPlay":false}]"#, at: 2)
        let publicTitles = try cards(VortxResourceProjection.board(pages: [firstPage, unplayable], registry: [addon]))
        expect(!publicTitles.isEmpty && publicTitles.allSatisfy { !$0.liveAllowance.permitsSinglePlayback },
               "a playback denial alone cannot remove visible titles")
        let withheld = try page(#"[{"id":"m","type":"movie","name":"Sky","hiddenFromSearch":true}]"#, at: 4)
        let hiddenEditions = try cards(VortxResourceProjection.board(pages: [firstPage, unplayable, withheld], registry: [addon]))
        expect(hiddenEditions.isEmpty, "a later explicit listing veto applies to all pages")
        let plain = try page(firstRows, at: 0, searching: false)
        let browse = try VortxResourceProjection.entry(plain.groups[0], request: plain.request, registry: [addon])
        expect(browse["content"]?["content"]?.array?.count == 1, "ordinary browsing retains its own identity policy")
        let deniedPage = try VortxResourceProjection.entry(firstPage.groups[0], request: firstPage.request, registry: [addon], excluding: ["movie"])
        expect(deniedPage["content"]?["content"]?.array == [], "search exclusions also hide alternate editions")
        let numbered = try page(#"[{"id":"s","type":"series","name":"Sky","videos":[{"id":"eps","season":1,"episode":3}]},{"id":"s","type":"series","name":"Sky","videos":[{"id":"eps","season":2,"episode":2}]}]"#, at: 0)
        let episodes = try VortxResourceProjection.entry(numbered.groups[0], request: numbered.request, registry: [addon])
        expect(episodes["content"]?["content"]?.array?.count == 2, "same installation preserves incompatible episode numbering")
        let controlled = try card("controlled", "Sky", type: "series", [
            "cast": [["name": "Lori Stone", "hidden": true]], "links": [["category": "alias", "name": "Hidden link", "hidden": true]],
            "seasons": [["number": 4, "hidden": true]], "videos": [["id": "secret", "season": 2, "episode": 1, "hidden": true]]])
        let restricted = project([controlled], query: "Lori Stnoe")
        expect(restricted.hits.first?.names == ["Sky"] && restricted.suggestion == nil && restricted.seasons.isEmpty,
               "nested hidden links, cast, seasons and video labels are never surfaced")
        let pairs: [([String: Any], [String: Any])] = [
            (["edition": "Festival cut"], ["cut": "Extended"]),
            (["cutName": "Theatrical"], ["behaviorHints": ["version": "Festival"]]),
            (["editionName": "Long"], ["links": [["category": "version", "name": "Short"]]]),
            (["editionId": "A"], ["cutId": "B"]),
            (["version": "First"], ["version": "Second"]),
            (["version": ["id": "A", "name": "Same"]], ["version": ["id": "B", "name": "Same"]]),
            (["versionId": "A"], ["behaviorHints": ["versionId": "B"]]),
            (["edition": ["editionId": "A", "name": "One"]], ["cut": ["cutId": "B", "name": "One"]]),
            (["defaultVideoId": "A"], ["defaultVideoId": "B"]),
            (["defaultVideoId": "A"], ["behaviorHints": ["defaultVideoId": "B"]]),
            (["featuredVideoId": "A"], ["behaviorHints": ["featuredVideoId": "B"]]),
            (["behaviorHints": ["featuredVideoId": "A"]], ["behaviorHints": ["featuredVideoId": "B"]]),
            (["featuredVideoId": "A"], ["behaviorHints": ["defaultVideoId": "B"]]),
            (["defaultVideoId": "e\u{301}"], ["featuredVideoId": "é"]),
            (["behaviorHints": ["edition": "First"]], ["behaviorHints": ["edition": "Second"]]),
            (["behaviorHints": ["cut": "TV"]], ["behaviorHints": ["cut": "Cinema"]]),
            (["behaviorHints": ["editionId": "one"]], ["behaviorHints": ["editionId": "two"]]),
            (["behaviorHints": ["cutId": 1]], ["behaviorHints": ["cutId": 2]]),
            (["behaviorHints": ["year": 2001]], ["behaviorHints": ["year": 2011]]),
            (["links": [["category": "year", "name": "2001"]]], ["links": [["category": "year", "name": "2011"]]]),
            (["edition": ["name": "First"]], ["edition": ["name": "Second"]]),
            (["editionId": "one"], ["editionId": "two"]),
            (["cut": "First", "edition": "English"], ["cut": "Second", "edition": "English"]),
            (["behaviorHints": ["defaultVideoId": "first"]], ["behaviorHints": ["defaultVideoId": "second"]])
        ]
        for (left, right) in pairs {
            let variants = [left, right].map { values -> [String: Any] in
                var row = values
                row["id"] = "cross"
                row["name"] = "Sky"
                row["type"] = "movie"
                return row
            }
            let payload = String(decoding: try JSONSerialization.data(withJSONObject: variants), as: UTF8.self)
            let input = try page(payload, at: 0)
            let output = try VortxResourceProjection.entry(input.groups[0], request: input.request, registry: [addon])
            let wire = try output["content"]?["content"]?.decode([CoreMeta].self) ?? []
            let decks = project(wire.map { result in
                var item = result
                item.listingProvider = "one"
                item.listingCatalog = "visible"
                return item
            })
            expect(decks.hits.count == 2 && decks.hits.allSatisfy { !decks.allowsDetails(for: $0) },
                   "nested release, edition, cut or video conflicts survive the real projection and block ambiguous selection")
        }
        let labels = try [card("label", "Sky", ["behaviorHints": ["edition": "First", "cut": "Long"]]),
                          card("label", "Sky", ["behaviorHints": ["edition": "Second", "cut": "Short"]])]
        expect(project(labels).hits.compactMap(\.edition) == ["First · Long", "Second · Short"],
               "visible edition and cut labels distinguish matching routes")
        for flag in ["ageRestricted", "isAgeRestricted"] {
            let blocked = try [card("gate", "Sky", [flag: true]), card("gate2", "Sky", ["behaviorHints": [flag: true]])]
            expect(project(blocked).hits.isEmpty, "age restrictions on titles and behavior hints are enforced")
            let nested = try card("age", "Sky", ["cast": [["name": "Lori Stone", flag: true]],
                "links": [["name": "Refused", "category": "alias", flag: true]], "edition": ["name": "Hidden", flag: true]])
            let masked = project([nested], query: "Lori Stnoe")
            expect(masked.hits.first?.names == ["Sky"] && masked.suggestion == nil && masked.hits.first?.edition == nil,
                   "age-restricted nested links, editions and cast cannot appear")
        }
        for category in ["ageRestricted", "is_age_restricted", "age-restricted"] {
            let blocked = try ["true", "1", "unknown"].map { value in
                try card("gate", "Sky", ["links": [["category": category, "name": value]]])
            }
            let allowed = try card("ok", "Sky", ["links": [["category": category, "name": "false"]]])
            expect(project(blocked + [allowed]).hits.map(\.route) == ["ok"], "age restriction links require a clear false value")
        }
        let badSchedule = try card("live", "Sky", ["is_scheduled": "yes"])
        expect(project([badSchedule]).hits.isEmpty, "a malformed schedule flag cannot authorize a title")
        let conflictingNames = try [card("title", "Sky"), card("title", "Ocean")]
        let unrelated = project(conflictingNames)
        expect(unrelated.hits.count == 2 && unrelated.hits.allSatisfy { !unrelated.allowsDetails(for: $0) },
               "a shared raw ID does not identify unrelated titles")
        let consistent = try [card("known", "Sky", ["aliases": ["Ciel"], "edition": "English", "cut": "Long",
            "defaultVideoId": "main", "featuredVideoId": "preview"]),
            card("known", "Ciel", ["behaviorHints": ["edition": "English", "version": "Long",
                "defaultVideoId": "main", "featuredVideoId": "preview"]]), card("known", "Ciel")]
        let translated = project(consistent)
        expect(translated.hits.count == 3 && translated.hits.allSatisfy(translated.allowsDetails),
               "attested aliases and compatible mixed labels stay selectable, even with a sparse peer")
        let contradictory = try [card("shortcut", "Sky", ["defaultVideoId": "A", "behaviorHints": ["defaultVideoId": "B"]]),
            card("cut", "Sky", ["cut": "Short", "behaviorHints": ["cut": "Long"]]),
            card("season", "Sky", type: "series", ["season": 1, "seasonNumber": 2])]
        let unsafe = project(contradictory)
        expect(unsafe.hits.count == 3 && unsafe.hits.allSatisfy { !unsafe.allowsDetails(for: $0) } && unsafe.seasons.isEmpty,
               "a single card with contradictory shortcuts, cuts or season numbers cannot open a bare route")
        let seasonRows = try [card("seasons", "Sky", type: "series", ["seasonNumber": 1]),
            card("seasons", "Sky", type: "series", ["behaviorHints": ["seasonNumber": 2]])]
        let bySeason = project(seasonRows)
        expect(bySeason.seasons == [1, 2] && bySeason.hits.allSatisfy { !bySeason.allowsDetails(for: $0) },
               "a supplied season shortcut is distinct from a list of available seasons")
        let partial = try [card("episode", "Sky", type: "series", ["videos": [["id": "unit", "seasonNumber": 1]]]),
                           card("episode", "Sky", type: "series", ["videos": [["id": "unit", "season": 3]]])]
        let incomplete = project(partial)
        expect(incomplete.hits.count == 2 && incomplete.hits.allSatisfy { !incomplete.allowsDetails(for: $0) },
               "a missing episode number cannot erase incompatible season evidence for one video")
        let coordinates = try page(#"[{"id":"s","type":"series","name":"Sky","videos":[{"id":"unit","seasonNumber":1,"episodeNumber":2}]},{"id":"s","type":"series","name":"Sky","videos":[{"id":"unit","seasonNumber":3,"episodeNumber":2}]}]"#, at: 0)
        let numberedRows = try VortxResourceProjection.entry(coordinates.groups[0], request: coordinates.request, registry: [addon])
        let numberedWire = try numberedRows["content"]?["content"]?.decode([CoreMeta].self) ?? []
        let numberedIndex = project(numberedWire.map { result in
            var row = result
            row.listingProvider = "one"
            row.listingCatalog = "visible"
            return row
        })
        expect(numberedIndex.seasons == [1, 3] && numberedIndex.hits.allSatisfy { !numberedIndex.allowsDetails(for: $0) },
               "alternate coordinate keys survive projection and cannot redirect an episode")
        let decorative = try page(#"[{"id":"m","type":"movie","name":"Sky","year":2020,"cut":"Extended","poster":"new","cacheBuster":"123456"}]"#, at: 2)
        let overlap = try VortxResourceProjection.board(pages: [firstPage, decorative], registry: [addon])
        expect(overlap["catalogs"]?.array?.first?.array?.last?["content"]?["content"]?.array == [],
               "unrelated metadata churn cannot perpetuate a repeated page")
        let fence = CoreSearchPublicationFence()
        let first = fence.prepare("alpha").token
        _ = fence.prepare("bravo")
        let current = fence.prepare("alpha").token
        expect(!fence.accepts(first) && fence.capture(query: "alpha") == current, "an old query cannot publish after A to B to A")
        fence.invalidate()
        expect(!fence.accepts(current), "viewer retirement invalidates a retained selection")
        print("PASS  \(checks) Apple title search refinement checks")
    }
}

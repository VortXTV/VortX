// Compiled by scripts/test-discover-draws.sh with production declarations and in-memory storage.
@main @MainActor enum DiscoverDrawTests {
    static func main() throws {
        var count = 0
        func check(_ value: Bool, _ label: String) {
            precondition(value, label)
            count += 1
            print("PASS \(label)")
        }
        let now = try Date("2026-12-20T12:00:00Z", strategy: .iso8601)
        func item(_ fields: [String: Any] = [:]) -> CoreMeta {
            let data = try! JSONSerialization.data(withJSONObject: ["id": "one", "type": "movie", "name": "Café Luna"]
                .merging(fields) { _, new in new })
            return try! JSONDecoder().decode(CoreMeta.self, from: data)
        }
        let genre = ["category": "genre", "name": "Drama", "url": "https://example.invalid/secret"]
        let match = item(["description": "The last   train", "links": [genre], "vote_count": 300, "releaseInfo": "2020"])
        let typed = DiscoverTermInput(all: "  cafe , LAST train, café ", any: "crime,DRAMA", exclude: "horror, ice", votes: "300")
        let terms = typed.validated!
        check(terms == DiscoverTermInput(all: "Last train, café", any: "Drama,Crime", exclude: "ice,horror", votes: "300").validated,
              "order, duplicates, whitespace, case and accents give the same query")
        check(DiscoverTermInput(terms).validated == terms, "an edit restores the canonical terms")
        check(DiscoverTermInput(all: String(repeating: "x", count: 512)).validated == nil &&
              DiscoverTermInput(votes: "-1").validated == nil && DiscoverTermInput(votes: "2.5").validated == nil &&
              DiscoverTermInput(votes: "1e5").validated == nil && DiscoverTermInput(votes: "999999999999999999999").validated == nil,
              "overlong terms and invalid or unbounded votes never broaden a query")
        var query = DiscoverQuery(terms: terms)
        check(query.matches(match, now: now) && query.activeCount == 4 && !query.permitsAutomaticPaging,
              "all groups compose and a query cannot implicitly page")
        check(!query.matches(item(["voteCount": 300, "links": [genre]]), now: now) &&
              !query.matches(item(["voteCount": 300, "description": "last train"]), now: now) &&
              !query.matches(item(["voteCount": 300, "description": "last train drama horror"]), now: now),
              "every required phrase, one alternative and no excluded phrase")
        let secret = DiscoverQuery(terms: DiscoverTermInput(any: "secret,one").validated!)
        check(!secret.matches(match, now: now), "URLs and opaque identifiers are outside the text surface")
        let literal = DiscoverQuery(terms: DiscoverTermInput(all: "a.*b").validated!)
        check(!literal.matches(item(["name": "alphabet"]), now: now) && literal.matches(item(["name": "a.*b"]), now: now),
              "phrases match literally")
        query.filters.includedGenres = ["Drama"]
        query.filters.minYear = 2021
        check(!query.matches(match, now: now), "classic filters remain conjunctive")
        query.filters.minYear = 2020
        let votes = DiscoverQuery(terms: DiscoverTermInput(votes: "300").validated!)
        check(votes.matches(item(["voteCount": "300"]), now: now) &&
              votes.matches(item(["links": [["category": "Votes", "name": "310"]]]), now: now) &&
              !votes.matches(item(["votes": 299]), now: now) && !votes.matches(item(["imdbRating": "9.2"]), now: now),
              "minimum votes is inclusive and never inferred from ratings")
        check(!votes.matches(item(["votes": 300, "vote_count": 301]), now: now) &&
              !votes.matches(item(["votes": true]), now: now) &&
              !votes.matches(item(["voteCount": 900, "imdbVotes": 3]), now: now) &&
              votes.matches(item(["imdbVotes": "500"]), now: now) &&
              !votes.matches(item(["voteCount": [1], "votes": 301]), now: now),
              "malformed and conflicting metadata stays unknown without discarding its card")
        check(votes.matches(item(["imdb_votes": 301]), now: now) &&
              !votes.matches(item(["votes": 500, "imdb_votes": 1]), now: now) &&
              !votes.matches(item(["imdbVotes": 500, "imdb_votes": "bad"]), now: now),
              "snake-case IMDb votes are checked alongside every vote alias")
        let returning = DiscoverQuery(terms: DiscoverTermInput(status: .returning).validated!)
        let ended = DiscoverQuery(terms: DiscoverTermInput(status: .ended).validated!)
        check(returning.matches(item(["type": "series", "status": "Returning Series"]), now: now) &&
              ended.matches(item(["type": "series", "seriesStatus": "ended"]), now: now) &&
              !ended.matches(item(["status": "Ended"]), now: now) &&
              !ended.matches(item(["type": "series", "status": "Canceled"]), now: now) &&
              !ended.matches(item(["type": "series", "status": "Ended", "series_status": "Returning"]), now: now) &&
              !ended.matches(item(["type": "series", "releaseInfo": "2000-2020"]), now: now) &&
              !ended.matches(item(["type": "series", "status": "Ended", "seriesStatus": "Returning"]), now: now),
              "series status is exact, typed and unambiguous")
        let announced = DiscoverQuery(terms: DiscoverTermInput(stage: .announced).validated!)
        let cinema = DiscoverQuery(terms: DiscoverTermInput(stage: .theatrical).validated!)
        let home = DiscoverQuery(terms: DiscoverTermInput(stage: .home).validated!)
        let timeline = item(["theatricalReleaseDate": "2026-12-20T13:00:00+01:00", "digitalReleaseDate": "2027-02-01"])
        check(cinema.matches(timeline, now: now) && !cinema.matches(timeline, now: now.addingTimeInterval(-1)) &&
              !home.matches(timeline, now: now) && home.matches(timeline, now: now.addingTimeInterval(86400 * 60)),
              "exact offset, future digital release and later home release")
        check(announced.matches(item(["status": "Announced"]), now: now) &&
              cinema.matches(item(["release_stage": "Theatrical"]), now: now) &&
              home.matches(item(["releaseStage": "Home release"]), now: now) &&
              !cinema.matches(item(["releaseDate": "2026-12-01"]), now: now) &&
              !announced.matches(item(["releaseInfo": "2027"]), now: now) &&
              !home.matches(item(["status": "Released"]), now: now),
              "explicit labels only, no channel guesses from years or generic releases")
        check(!home.matches(item(["releaseStage": "Digital", "digitalReleaseDate": "2027-02-01"]), now: now) &&
              !cinema.matches(item(["theatricalReleaseDate": "2026-02-30"]), now: now) &&
              !cinema.matches(item(["theatricalReleaseDate": "2026-01-01T10:10:10"]), now: now) &&
              !cinema.matches(item(["releaseStage": "Theatrical", "release_stage": "Digital"]), now: now),
              "dates fail closed on contradictory, impossible and offset-free values")
        check(home.matches(item(["physical_release_date": "2026-02-01"]), now: now) &&
              !home.matches(item(["digitalReleaseDate": "2025-12-01", "digital_release_date": "2027-02-01"]), now: now) &&
              announced.matches(item(["theatrical_release_date": "2027-01-01"]), now: now),
              "known distribution dates are precise and disagreeing aliases are unknown")
        let future = item(["releaseStage": "Theatrical", "released": "2027-01-01"])
        check(!cinema.matches(future, now: now) &&
              !home.matches(item(["releaseStage": "Digital", "released": "2027-01-01"]), now: now) &&
              announced.matches(item(["digitalReleaseDate": "2027-02-01"]), now: now),
              "future releases cannot match a current channel, including digital premieres")
        check(!announced.matches(item(["status": "Announced", "release_date": "2020-01-01"]), now: now) &&
              !announced.matches(item(["releaseDate": "2027-03-01", "release_date": "2027-04-01"]), now: now) &&
              announced.matches(item(["release_date": "2027-03-01"]), now: now),
              "snake-case release dates cannot contradict the premiere or announced status")
        var short = DiscoverQuery(terms: DiscoverTermInput(all: "cafe").validated!)
        short.filters.maxMinutes = 29
        check(!short.matches(match, now: now) &&
              short.matches(item(["links": [["category": "duration", "name": "22 min"]]]), now: now) &&
              !short.matches(item(["links": [["category": "duration", "name": "30 min"]]]), now: now),
              "an active query requires evidence for runtime")
        check(!short.matches(item(["links": [["category": "duration", "name": "999999999999999999 hours"]]]), now: now),
              "extreme runtime cannot overflow the preview parser")
        short.filters = .empty
        short.filters.includedGenres = ["Drama"]
        short.filters.minYear = 2018
        check(!short.matches(item(["releaseInfo": "2026"]), now: now) && !short.matches(item(["links": [genre]]), now: now)
              && short.matches(match, now: now), "missing genre and year cannot satisfy a draw")
        var age = DiscoverQuery()
        age.filters.ageRatings = ["PG"]
        let safe = ["category": "certification", "name": "PG"]
        check(!age.matches(item(), now: now) && age.matches(item(["links": [safe]]), now: now) &&
              !age.matches(item(["links": [safe, ["category": "mpaa", "name": "R"]]]), now: now),
              "age selection requires a consistent, explicit certification")
        var upcoming = DiscoverQuery()
        upcoming.filters.upcomingOnly = true
        check(!upcoming.matches(item(["releaseInfo": "2026"]), now: now) &&
              !upcoming.matches(item(["released": "2026-12-20T12:00:00Z"]), now: now) &&
              upcoming.matches(item(["released": "2026-12-20T12:00:01Z"]), now: now) &&
              !upcoming.matches(item(["released": "2027-01-01", "releaseDate": "2025-01-01"]), now: now),
              "upcoming uses an exact future date or instant and rejects conflicting dates")
        let fun = DiscoverQuery(terms: DiscoverTermInput(taste: .init(kind: .movie, mood: .upbeat)).validated!)
        let funny = item(["genres": ["Comedy"], "year": 2021])
        check(fun.matches(funny, now: now) && !fun.matches(item(["genres": ["Black Comedy"]]), now: now)
              && !fun.matches(item(["type": "series", "genres": ["Comedy"]]), now: now)
              && !fun.matches(item(["name": "Comedy"]), now: now), "mood needs the right kind and exact genre evidence")
        check(!fun.permitsAutomaticPaging && fun.activeCount == 2 && DiscoverQuery().permitsAutomaticPaging,
              "taste is local and ordinary paging remains automatic")
        var input = DiscoverTermInput(all: "orbit", exclude: "Mars", stage: .home)
        input.apply(.finish)
        check(input.status == .ended && input.taste.kind == .series && input.stage == nil && input.all == "orbit",
              "offline shortcut edits chips without rewriting keyword fields")
        let finish = DiscoverQuery(terms: input.validated!)
        check(finish.matches(item(["type":"series", "keywords":["Orbit"], "status":"Ended"]), now: now)
              && !finish.matches(item(["type":"series", "keywords":["Orbit", "Mars"], "status":"Ended"]), now: now)
              && !finish.matches(item(["type":"series", "keywords":["Orbit"], "status":"Canceled"]), now: now),
              "completed uses explicit status and composes with keyword include and exclude")
        input.apply(.acclaimedFilm)
        check(input.taste.kind == .movie && input.status == nil && input.taste.acclaimed, "movie shortcut removes inconsistent series chips")
        let acclaimed = DiscoverQuery(terms: DiscoverTermInput(taste: .init(acclaimed: true)).validated!)
        let rated = item(["imdbRating": 7.5, "votes": 1000])
        check(acclaimed.matches(rated, now: now)
              && acclaimed.matches(item(["links": [["category":"imdb","name":"8.2"]], "imdbVotes":5000]), now: now)
              && !acclaimed.matches(item(["imdbRating": "7.49", "votes": 1000]), now: now)
              && !acclaimed.matches(item(["imdbRating": 8.8, "votes": 999]), now: now)
              && !acclaimed.matches(item(["imdbRating": 8.8, "votes": 1000, "imdb_rating":7.2]), now: now)
              && !acclaimed.matches(item(["imdbRating": "NaN", "votes": 1000]), now: now)
              && !acclaimed.matches(item(["imdbRating": "11", "votes": 1000]), now: now)
              && !acclaimed.matches(item(["imdbRating": 9.1]), now: now), "acclaim requires consistent rating at least 7.5 and 1000 votes")
        let tags = DiscoverQuery(terms: DiscoverTermInput(taste: .init(anime: .include, anthology: .exclude)).validated!)
        check(tags.matches(item(["genres":["Anime"]]), now: now)
              && !tags.matches(item(["genres":["Animation"], "description":"anime"]), now: now)
              && !tags.matches(item(["genres":["Anime"],"keywords":["Anthology"]]), now: now)
              && !tags.matches(item(["genres":["Anime"],"keywords":"bad"]), now: now),
              "anime and anthology are typed tags, never inferred from a synopsis or malformed facts")
        var interests = DiscoverTermInput()
        interests.taste.useInterests(genres: [.scifi, .drama], eras: [.eightiesNineties, .recent], anime: false)
        interests.taste.cycle(.horror)
        interests.taste.cycle(.horror)
        let personal = DiscoverQuery(terms: interests.validated!)
        check(personal.matches(item(["genres":["Science Fiction"], "year":1990]), now: now)
              && personal.matches(item(["links":[genre], "releaseInfo":"2023-"]), now: now)
              && !personal.matches(item(["genres":["Horror", "Drama"],"year":1992]), now: now)
              && !personal.matches(item(["genres":["Drama"], "releaseInfo":"2005"]), now: now)
              && !personal.matches(item(["genres":["Drama"], "year":1992, "releaseInfo":"2005"]), now: now)
              && !personal.matches(item(["genres":["Drama"], "releaseInfo":"Season 1990"]), now: now)
              && !personal.matches(item(["genres":["Drama"]]), now: now), "personal genre veto and disjoint eras require exact facts")
        check(DiscoverTermInput(personal.terms) == interests, "personal chips survive editing")
        check(fun.reason(for: funny, now: now) != nil && fun.reason(for: match, now: now) == nil
              && !((finish.reason(for: item(["type":"series","name":"Orbit", "status":"Ended"]), now: now) ?? "").contains("orbit")),
              "reason uses matched evidence and never echoes keywords")
        let legacy = try JSONDecoder().decode(DiscoverTerms.self, from: Data(#"{"all":[],"any":[],"exclude":[]}"#.utf8))
        check(legacy == DiscoverTerms(), "existing saved terms decode without an active taste")
        let classicRuntime = DiscoverQuery(filters: DiscoverFilters(maxMinutes: 90))
        check(classicRuntime.matches(item(), now: now) && classicRuntime.reason(for: item(), now: now) == nil,
              "a sparse ordinary result remains visible without an unsupported reason")
        let annual = DiscoverResultPage()
        let calendar = Calendar(identifier: .gregorian)
        let nextYear = calendar.dateInterval(of: .year, for: now)!.end
        let aging = item(["genres":["Drama"], "year":2022])
        check(annual.matches([aging], generation: "annual", query: personal, now: now).count == 1 &&
              annual.expires == nextYear &&
              annual.matches([aging], generation: "annual", query: personal, now: nextYear).isEmpty,
              "recent titles roll over at civil New Year even when the page does not change")
        let futureYear = DiscoverQuery(filters: DiscoverFilters(minYear: 2030), restored: true)
        check(futureYear.reason(for: item(["releaseInfo":"2031"]), now: now) == String(localized: "Release year \(String(2031))"),
              "a future year cannot be described as an already released title")
        let animeOnly = DiscoverQuery(terms: DiscoverTermInput(taste: .init(anime: .include)).validated!)
        check(animeOnly.matches(item(["type":"anime"]), now: now) && !animeOnly.matches(item(["type":"live","genres":["Anime"]]), now: now),
              "a typed anime catalogue remains discoverable without admitting Live")
        var projects = 0
        func source() -> [CoreMeta] { projects += 1; return [timeline] }
        let projection = DiscoverResultPage()
        let before = now.addingTimeInterval(-1)
        let firstPage = projection.matches(source(), generation: "first", query: cinema, now: before)
        check(firstPage.isEmpty && projection.expires == now, "empty grid knows the exact next release")
        for _ in 0..<1_000 {
            _ = projection.matches(source(), generation: "first", query: cinema, now: before)
        }
        check(projects == 1, "1000 unrelated updates never rescan loaded metadata")
        check(projection.matches(source(), generation: "first", query: cinema, now: now).count == 1 &&
              projects == 2, "recompute at the exact release boundary")
        _ = projection.matches(source(), generation: "second", query: cinema, now: now)
        _ = projection.matches(source(), generation: "second", query: home, now: now)
        check(projects == 4, "page or criteria changes retire the previous projection")
        let defaults = Values(suiteName: nil)!
        let profiles = ProfileStore.shared, core = CoreBridge.shared, sync = VortXSyncManager.shared
        let a = UUID(), b = UUID(), account = UUID()
        profiles.profiles = [UserProfile(id: a), UserProfile(id: b)]
        let feedback = RecommendationFeedback(defaults: defaults)
        let saved = DiscoverDraws(feedback: feedback, defaults: defaults)
        func install(_ profile: UUID, account id: UUID, slot: String = "first") {
            profiles.activeID = profile
            sync.account = .init(id: id.uuidString.lowercased())
            defaults.set(sync.account!.id, forKey: DevicePlaybackMemory.ownerKey)
            core.current = .native(.init(profileID: profile, credential: .init(scope: .account(id))))
            feedback.install(target: core.current, binding: slot)
        }
        install(a, account: account)
        let owner = feedback.viewer!
        check(saved.save("Friday", query: query, for: owner, replacing: []), "explicit local save")
        let snapshots = saved.read(for: owner)
        let restoredClassic = DiscoverDraws.Saved(id: UUID(), name: "Shortlist", query: age).restored
        check(!restoredClassic.permitsAutomaticPaging && restoredClassic.filters == age.filters,
              "restoring a classic set never sends a new request")
        check(snapshots.count == 1 && snapshots.first?.query == query &&
              DiscoverDraws(feedback: feedback, defaults: defaults).read(for: owner) == snapshots,
              "restore a named set including genres, years and canonical terms")
        check(!saved.save("Stale", query: query, for: owner, replacing: []) &&
              !saved.save("https://example.invalid", query: query, for: owner, replacing: snapshots),
              "reject a stale editor and unsafe labels")
        check(!saved.save("Unsafe", query: DiscoverQuery(terms: DiscoverTermInput(any: "token=value").validated!),
                          for: owner, replacing: snapshots), "private locators cannot be persisted")
        check(saved.save("Light", query: fun, home: true, for: owner, replacing: snapshots), "create named Home shelf")
        let oneShelf = saved.read(for: owner)
        check(saved.save("Classic", query: personal, home: true, for: owner, replacing: oneShelf),
              "two independent taste presets")
        let twoShelves = saved.read(for: owner)
        check(!saved.moveHome(oneShelf[0], by: -1, for: owner, replacing: oneShelf)
              && !saved.moveHome(twoShelves[0], by: -1, for: owner, replacing: twoShelves)
              && saved.moveHome(twoShelves[0], by: 1, for: owner, replacing: twoShelves),
              "move respects boundaries and stale edits")
        let moved = saved.read(for: owner)
        check(moved.filter(\.onHome).map(\.name) == ["Light","Classic"] && moved.last == snapshots.first, "moves persist among opted-in shelves")
        func project(_ cards: [CoreMeta], more: [CoreMeta] = [], hidden: Set<String> = []) -> DiscoverHomePage {
            let rows = [cards, more].enumerated().map { index, items in
                CoreBoardRow(pageGeneration: "fixture-\(index)", id: "source-\(index)", title: "Catalog", type: "movie", items: items, engineIndex:index)
            }
            return DiscoverHomePage(saved: moved, rows: rows, region: "GB", now: now) { _, id in !hidden.contains(id) }
        }
        func film(_ id: String, _ info: [String: Any] = [:]) -> CoreMeta {
            item(["id":id, "name":"Fixture", "genres":["Comedy", "Drama"], "year":1996].merging(info) { _, value in value })
        }
        let aa = film("tt1234567"), bb = film("tt1234568"), cc = film("opaque")
        check(DiscoverHomePage(saved: moved, rows: [
            .init(pageGeneration: "p", pageIncomplete: true, id: "row", title: "Public", type: "movie",
                  items: [aa], engineIndex: 0)
        ], region: nil, now: now, allows: { _,_ in true }).rows.isEmpty, "unsettled pages cannot lend custom rows")
        let initial = project([bb, aa], more:[cc, aa])
        check(initial.rows.map(\.name) == ["Light","Classic"] && initial.rows[0].cards.map(\.id) == [bb.id,aa.id,cc.id],
              "source order, repeated page IDs and shelf order")
        let refreshed = project([cc, aa])
        check(refreshed.rows[0].cards.map(\.id) == [cc.id, aa.id]
              && initial.rows[0].rail == refreshed.rows[0].rail && initial.rows[0].rail != initial.rows[1].rail
              && initial.rows[0].cards[1].focusID == refreshed.rows[0].cards[1].focusID,
              "refresh replaces removed cards and retains stable, per-shelf keyboard focus")
        let oldTargets = initial.rows[0].targets
        let newTargets = refreshed.rows[0].targets
        check(oldTargets.ids == [initial.rows[0].reviewID] + initial.rows[0].cards.map(\.focusID)
              && newTargets.restoring(oldTargets.ids[2], from: oldTargets) == newTargets.ids[2]
              && newTargets.restoring(oldTargets.ids[1], from: oldTargets) == newTargets.ids[1]
              && refreshed.rows[1].targets.restoring(oldTargets.ids[2], from: oldTargets) == nil,
              "keyboard targets follow visible order, preserve a retained item and replace a removed one only in its own row")
        check(project([aa], more:[film("imdb:tt1234567", ["hidden":true])]).rows.isEmpty
              && project([aa], hidden:["imdb:tt1234567"]).rows.isEmpty
              && project([film("tt1234567",["private":true]), film("tt1234568",["adult":true]),
                          film("tt1234569",["availableRegions":["US"]]),film("live",["isLive":true])]).rows.isEmpty,
              "hidden aliases and private, restricted, adult, or live cards cannot enter a shelf")
        check(initial.rows[0].publicIDs == ["movie:tt1234568","movie:tt1234567"] &&
              project([film("tt0000000"),film("tmdb:42"),film("tt1234567:1:2"),cc]).rows.allSatisfy { $0.publicIDs.isEmpty },
              "share preview includes only exact public typed title IDs")
        for facts: [String: Any] in [["keywords":["hentai"]], ["links":[["category":"Keyword","name":"adult"]]],
                                          ["keywords":["sensitive"]], ["keywords":"broken"]] {
            check(project([aa], more:[film("tt1234567",facts)]).rows.isEmpty,
                  "an unsafe keyword vetoes the whole Home title before sharing")
        }
        check(project([film("tt1234567",["is_scheduled":true])]).rows.isEmpty,
              "a snake case schedule flag never enters a saved shelf")
        check(saved.setHome(moved[0], enabled: false, for: owner, replacing: moved), "unpin without deleting filters")
        let unpinned = saved.read(for: owner)
        check(unpinned.filter(\.onHome).map(\.name) == ["Classic"] && unpinned.count == 3 &&
              saved.setHome(unpinned[0], enabled: true, for: owner, replacing: unpinned), "Home editor restores saved shelf")
        check(!saved.update(moved[0], name: "Friday", query: personal, for: owner, replacing: moved)
              && saved.update(moved[0], name: "Fresh", query: personal, for: owner, replacing: moved),
              "editing checks unique names and persists a new rule")
        let updated = saved.read(for: owner)
        check(updated[0].onHome && updated[0].id == moved[0].id && updated[0].query == personal &&
              !saved.update(moved[0], name: "Stale", query: fun, for: owner, replacing: moved),
              "editing retains shelf order and focus identity and rejects stale writes")
        check(project([aa], more:[film("tt1234567", ["genres":["Comedy", "Horror"]])]).rows.isEmpty,
              "a conflicting duplicate disqualifies every alias")
        let many = (100...129).map { film("tt1234" + String($0)) }
        let bounded = project(many, more:[film("tt1234100", ["regionBlocked":true])])
        check(bounded.rows.first?.cards.count == 24 && bounded.rows.first?.cards.first?.id == "tt1234101",
              "display cap is applied after the last page can veto a result")
        check(bounded.rows.first?.shareText == bounded.rows.first?.publicIDs.joined(separator: "\n")
              && project([cc]).rows.first?.shareText == nil, "empty and opaque rows have no share action")
        for card in updated.prefix(2) {
            let current = saved.read(for: owner)
            check(saved.remove(card, for: owner, replacing: current), "removing a saved preset removes its Home row")
        }
        check(saved.read(for: owner) == snapshots, "unrelated preset survives Home edits")
        let hidden = MetaPreview(id: "hide", type: "movie", name: "Hidden")
        _ = feedback.hide(hidden, for: owner)
        let second = item(["id": "two"])
        let pool = [match, item(["id": "hide"]), item(["id": "live", "type": "tv"]), second, second,
                    item(["id": "schedule", "hasScheduledVideos": true]),
                    item(["id": "event", "behaviorHints": ["hasScheduledVideos": true]])]
        func draw(_ items: [CoreMeta], _ current: DiscoverQuery = DiscoverQuery(), allowed: Bool = true,
                  base: String = "https://fixture.invalid/manifest.json") -> [RandomPickPolicy.Record] {
            let request = CoreResourceRequest(base: base, path: .init(resource: "catalog", type: "movie", id: "top"))
            let pages = [Array(items.prefix(1)), Array(items.dropFirst())].enumerated().map {
                CoreCatalogPage(pageGeneration: String($0.offset), request: request, content: .ready($0.element))
            }
            let discover = CoreDiscover(selectable: .init(types: [], catalogs: [], extra: [], nextPage: nil),
                                        catalog: pages, retryRequest: nil)
            return DiscoverPicks.records(DiscoverPicks.titles(in: discover, query: current,
                                        mask: allowed ? feedback.mask : nil, region: "GB", now: now))
        }
        let tagVetoes: [(String, [String: Any])] = [
            ("private keyword link", ["links": [["category": "Keyword", "name": "Sailing", "private": true]]]),
            ("hidden genre link", ["links": [["category": "Genre", "name": "Comedy", "hidden": true]]]),
            ("nested restricted link", ["links": [["category": "Keyword", "name": "Sailing", "behaviorHints": ["isPrivate": true]]]]),
            ("malformed visibility flag", ["links": [["category": "Keyword", "name": "Sailing", "visible": "yes"]]]),
            ("restricted certificate", ["ageRating": "18A"]),
            ("restricted certificate link", ["links": [["category": "Rated", "name": "18A"]]]),
            ("age restriction", ["ageRestricted": true]),
            ("snake-case age restriction", ["is_age_restricted": true]),
            ("nested age restriction", ["behaviorHints": ["ageRestricted": true]]),
            ("age restriction link", ["links": [["category": "ageRestricted", "name": "true"]]]),
            ("encoded title", ["name": "Adu&#108;t"]),
            ("encoded contact", ["name": "From viewer&commat;example&#46;invalid"]),
            ("encoded genre", ["genre": "Adu&#108;t"]),
            ("encoded keyword", ["keyword": "Adu&#108;t"]),
            ("encoded spoiler", ["behaviorHints": ["keywords": ["Spoil&amp;#101;r"]]]),
            ("encoded certificate", ["links": [["category": "Rated", "name": "R&#49;8"]]]),
            ("blank visible title", ["name": "&nbsp;"]),
            ("nested keyword list", ["behaviorHints": ["keywords": ["Adult"]]]),
            ("nested genre list", ["behaviorHints": ["genres": ["Hentai"]]]),
            ("singular keyword", ["keyword": "Adult"]),
            ("singular genre", ["genre": "NSFW"]),
            ("nested singular keyword", ["behaviorHints": ["keyword": "Spoiler"]]),
            ("nested singular genre", ["behaviorHints": ["genre": "Adult"]]),
            ("malformed genre list", ["behaviorHints": ["genres": [false]]]),
            ("malformed keyword", ["keyword": ["unrecognised": true]])
        ]
        for (label, fields) in tagVetoes {
            let alias = film("imdb:tt1234567", fields)
            check(project([aa], more: [alias]).rows.isEmpty && draw([aa, alias]).isEmpty &&
                  project([alias]).rows.isEmpty && draw([alias]).isEmpty,
                  "a \(label) vetoes a title and its earlier alias on Home and Discover")
        }
        let topic = DiscoverQuery(terms: DiscoverTermInput(all: "sailing").validated!)
        for allowed in [false, true] {
            let link: [String: Any] = ["category": "Keyword", "name": "Sailing", "behaviorHints": ["ageRestricted": !allowed]]
            let entry = film("tt1234567", ["links": [link]])
            check(topic.matches(entry, now: now) == allowed && draw([entry], topic).isEmpty != allowed,
                  "only eligible linked keywords can satisfy a Discover query")
        }
        let encoded = film("tt1234567", ["name": "مشهد &amp; Film", "ageRestricted": false])
        let card = project([encoded]).rows.first?.cards.first
        check(card?.name == encoded.name && card?.id == encoded.id && draw([encoded]).first?.title == encoded.name &&
              card?.name.addonDisplayText.withoutDisplayIsolates == "مشهد & Film",
              "safe encoded titles keep their raw names and identities for Home and review")
        check(!PickTogether.safeCatalog("Watchl&#105;st") && PickTogether.safeCatalog("Movies &amp; TV"),
              "private catalogue labels are also checked after presentation")
        let permitted = film("tt1234567", ["genre": "Comedy", "keyword": "City",
            "behaviorHints": ["genre": "Comedy", "genres": ["Drama"], "keyword": "Night", "keywords": ["Train"]]])
        check(project([aa], more: [permitted]).rows.first?.shareText == "movie:tt1234567" &&
              draw([aa, permitted]).count == 1, "valid tag aliases preserve a public title")
        let withTags = DiscoverQuery(terms: DiscoverTermInput(all: "city, night, train", taste: .init(mood: .upbeat)).validated!)
        check(withTags.matches(permitted, now: now) && !withTags.matches(aa, now: now) &&
              !personal.matches(film("tt1234567", ["behaviorHints": ["genre": "Horror"]]), now: now),
              "tag aliases also participate in keyword matching and genre exclusions")
        let records = draw(pool)
        check(records.map(\.identity.id) == ["one", "two"] &&
              draw(pool, base: "https://fixture.invalid/private/token/manifest.json").isEmpty &&
              draw(pool, allowed: false).isEmpty,
              "draw uses visible typed records once and excludes hidden rows, titles and Live")
        check(draw([aa, film("tt1234567", ["keywords":["hentai"]])]).isEmpty &&
              draw([film("tt1234567", ["links":[["category":"Keywords","name":"nsfw"]]])]).isEmpty,
              "Discover review also rejects restricted keywords and later aliases")
        for key in ["explicit", "isExplicit", "is_explicit", "spoiler", "isSpoiler", "is_spoiler"] {
            let flags: [[String:Any]] = [[key:true], ["behaviorHints":[key:true]], ["links":[["category":key,"name":"true"]]],
                ["links":[["category":"Keyword", "name":"Comedy",key:true]]],
                ["links":[["category":"Keyword", "name":"Comedy", "behaviorHints":[key:true]]]]]
            check(flags.allSatisfy { draw([film("tt1234567", $0)]).isEmpty && project([film("tt1234567",$0)]).rows.isEmpty } &&
                  draw([film("tt1234567", [key:false, "behaviorHints":[key:false]])]).count == 1,
                  "shelf and review honor \(key) across title, hints and links")
        }
        check(["https://127.0.0.1/manifest.json", "https://box.local/manifest.json",
               "https://[::1]/manifest.json", "https://private.lan/manifest.json", "https://films/manifest.json"]
                .allSatisfy { draw([aa], base: $0).isEmpty }, "private origin metadata never feeds shared IDs")
        check(draw([film("tt1234567", ["keywords":["History"]])]).count == 1 &&
              draw([film("tt1234567", ["links":[["category":"Keyword","name":"History"]]])]).count == 1,
              "a history keyword is a topic, not a private history catalogue")
        let liveFlags = [item(["isLive": true]), item(["live": true]), item(["is_live": true]),
                         item(["behaviorHints": ["isLive": true]]), item(["behaviorHints": ["live": true]]),
                         item(["isLive": false, "behaviorHints": ["is_live": true]])]
        check(liveFlags.allSatisfy { draw([$0]).isEmpty }
              && draw([item(["live": false])]).count == 1,
              "movie-typed Live cards stay out of picks even when nested and direct flags disagree")
        let restricted: [[String: Any]] = [
            ["_id": "other"], ["hidden": true], ["private": true], ["restricted": true], ["blocked": true],
            ["allowedRegions": ["FR"]], ["is_live": true], ["behaviorHints": ["isPrivate": true]],
            ["links": [["category": "Geo blocked", "name": "yes"]]]
        ]
        check(restricted.allSatisfy { draw([item(), item($0)]).isEmpty && draw([item($0)]).isEmpty }
              && draw([item(["allowedRegions": ["GB"]])]).count == 1, "every raw page and restriction is checked before filtering")
        let words = DiscoverQuery(terms: DiscoverTermInput(all: "Café").validated!)
        check(draw([item(["name": "Else"])], words).isEmpty &&
              draw([item(), item(["name": "Else", "hidden": true])], words).isEmpty &&
              draw([item(["id": "tmdb:movie:42"]), item(["id": "tmdb:42", "regionBlocked": true])]).isEmpty &&
              draw([item(["votes": 200]), item(["votes": 400])]).isEmpty,
              "current custom terms, filtered-out peer, alias and conflict vetoes")
        for (key, value) in [("upcoming", true), ("unreleased", true), ("isReleased", false)] {
            let hints: [[String: Any]] = [[key: value], ["behaviorHints": [key: value]],
                ["links": [["category": key, "name": String(value)]]]]
            check(hints.allSatisfy { raw in
                let future = item(raw.merging(["released": "2040-08-02"]) { a, _ in a })
                return draw([future], upcoming).count == 1 && draw([item(raw)]).isEmpty
            }, "positive future evidence consistently requires a future filter for \(key)")
            check(draw([item(["released": "2040-08-02", "behaviorHints": [key: "bad"]])], upcoming).isEmpty
                && draw([item(["released": "2040-08-02", "links": [["category": key, "name": "?"]]])], upcoming).isEmpty,
                "invalid future evidence cannot opt a card into \(key)")
        }
        let later = item(["released": "2040-08-02"])
        check(draw([later], upcoming).count == 1 && draw([later]).isEmpty,
              "upcoming is explicit and never bypasses restrictions")
        var session = RandomPickPolicy.Session(), random = SystemRandomNumberGenerator()
        let pick = session.select(records, profileID: a, scope: "slice", using: &random)!
        let again = session.select(records, profileID: a, scope: "slice", using: &random)!
        check(pick.record != again.record && !session.accepts(pick, profileID: a, scope: "slice", ownerIsCurrent: true, currentRecord: pick.record) &&
              !session.accepts(again, profileID: a, scope: "changed", ownerIsCurrent: true, currentRecord: again.record),
              "reroll avoids repetition and rejects an old ticket or page")
        session.clear()
        check(!session.accepts(again, profileID: a, scope: "slice", ownerIsCurrent: true, currentRecord: again.record),
              "cancellation revokes Open")
        install(b, account: account)
        check(saved.read(for: owner).isEmpty && saved.read(for: feedback.viewer!).isEmpty &&
              !saved.remove(snapshots[0], for: owner, replacing: snapshots), "viewer switch rejects delayed actions")
        install(a, account: account)
        let restored = feedback.viewer!
        check(restored != owner && saved.read(for: restored) == snapshots &&
              !saved.save("Old", query: query, for: owner, replacing: snapshots), "round trip retains sets but retires gestures")
        profiles.profiles[0].isKids = true
        check(feedback.viewer == nil && saved.read(for: restored).isEmpty, "Kids cannot see a saved adult draw")
        profiles.profiles[0].isKids = false
        install(a, account: UUID())
        check(saved.read(for: feedback.viewer!).isEmpty, "same profile ID on another account has no inherited draws")
        install(a, account: account, slot: "replacement")
        check(saved.read(for: feedback.viewer!).isEmpty, "a replacement account binding cannot inherit earlier draws")
        let last = feedback.viewer!
        check(saved.save("Summer", query: query, for: last, replacing: []), "replaced viewer owns a new empty slot")
        defaults.writable = false
        let current = saved.read(for: last)
        check(!saved.remove(current[0], for: last, replacing: current), "failed writes are reported")
        defaults.writable = true
        check(saved.remove(current[0], for: last, replacing: current) && saved.read(for: last).isEmpty,
              "explicit delete clears the local set")
        print("PASS \(count) Discover draw checks")
    }
}

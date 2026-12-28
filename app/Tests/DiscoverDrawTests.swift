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
        let records = draw(pool)
        check(records.map(\.identity.id) == ["one", "two"] &&
              draw(pool, base: "https://fixture.invalid/private/token/manifest.json").isEmpty &&
              draw(pool, allowed: false).isEmpty,
              "draw uses visible typed records once and excludes hidden rows, titles and Live")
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

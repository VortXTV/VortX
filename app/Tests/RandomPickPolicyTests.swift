import Foundation

@main
enum RandomPickPolicyTests {
    struct Generator: RandomNumberGenerator {
        var calls = 0
        mutating func next() -> UInt64 { calls += 1; return UInt64.max / 2 }
    }

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }

    static func video(_ id: String, _ season: Int? = 1, _ episode: Int? = 1,
                      released: String? = nil, title: String? = nil) -> CoreVideo {
        CoreVideo(id: id, title: title, released: released, overview: nil,
                  thumbnail: nil, season: season, episode: episode)
    }

    static func main() {
        RandomPickPlayPolicyTests.run()
        PlaybackPreparationStateTests.run()
        VortxMetaLoadingProjectionTests.run()
        RandomPickNavigationOwnerTests.run()
        let now = ISO8601DateFormatter().date(from: "2026-10-24T12:00:00Z")!
        let episodes = [video("special", 0, 0), video("unknown"), video("malformed", released: "not-a-date"),
                        video("past", released: "2026-10-23"), video("today", released: "2026-10-24"),
                        video("future-day", released: "2026-10-25"),
                        video("future-time", released: "2026-10-24T12:00:01Z"),
                        video("future-fractional", released: "2026-10-24T12:00:00.100Z"),
                        video("padded-future", released: "  2026-10-25T00:00:00Z \n"),
                        video("padded-future-day", released: " 2026-10-25 "),
                        video("exact-now", released: "2026-10-24T12:00:00Z"),
                        video("invalid-day", released: "2026-02-30"),
                        video("unavailable"), video("missing-season", nil), video("missing-episode", 1, nil),
                        video("negative", -1), video("", 1, 1), video(" \n ", 1, 1),
                        video("duplicate"), video("duplicate", title: "Alternate title"),
                        video("duplicate-date", released: "2026-10-25"), video("duplicate-date", released: "2026-10-23"),
                        video("ambiguous", 1, 1), video("ambiguous", 1, 2)]
        let eligible = RandomPickPolicy.eligibleEpisodes(episodes, now: now, knownUnavailableIDs: ["unavailable"])
        expect(Set(eligible.map(\.id)) == Set(["special", "unknown", "malformed", "past", "today",
                                               "exact-now", "invalid-day", "duplicate", "duplicate-date"]), "episode eligibility")
        expect(eligible.filter { $0.id == "duplicate" }.count == 1, "exact duplicate collapses")
        expect(eligible.first { $0.id == "duplicate" }?.title == nil, "same coordinates retain first eligible descriptive metadata")
        expect(RandomPickPolicy.releaseDate(video("leap", released: "2024-02-29")) != nil, "leap date")
        expect(RandomPickPolicy.releaseDate(video("bad", released: "2025-02-29")) == nil, "strict date")
        expect(RandomPickPolicy.eligibleEpisodes([], now: now).isEmpty, "empty metadata")

        let regular = [video("one", 1, 1), video("two", 1, 2), video("three", 1, 3), video("four", 2, 1)]
        let rows = regular + [video("special", 0, 1), video("zero", 1, 0), video("later", 1, 4, released: "2999-12-24"),
                              video("hidden", 1, 5), video("ambiguous", 1, 6), video("ambiguous", 2, 8),
                              video("broken", 1, 7, released: "2026-02-30"), video("no-season", nil, 8)]
        let season = RandomPickPolicy.Shuffle(season: 1, avoidRepeats: true)
        let series = RandomPickPolicy.Shuffle(season: nil, avoidRepeats: false)
        func candidates(_ pick: RandomPickPolicy.Shuffle, _ watched: Set<String>?) -> [CoreVideo] {
            pick.episodes(rows, watched: watched, excluded: ["hidden"], now: now)
        }
        expect(candidates(season, ["two"]) == [regular[0], regular[2]], "season, specials, watched, hidden, ambiguity, dates")
        expect(candidates(series, ["two"]) == regular, "the whole series can include completed episodes")
        expect(candidates(season, nil).isEmpty, "missing viewer history never proves unwatched")
        expect(candidates(season, ["one", "two", "three"]).isEmpty, "do not silently fall back to repeats")
        expect(candidates(.init(season: 0, avoidRepeats: false), []).isEmpty, "specials cannot be targeted")
        var shuffle = RandomPickPolicy.Session()
        var random = Generator()
        let viewer = UUID()
        func draw(_ items: [CoreVideo], viewerID: UUID? = nil, current: String? = nil) -> String? {
            shuffle.selectEpisode(items, type: "series", options: season, currentID: current,
                                  profileID: viewerID ?? viewer, scope: "title", using: &random)?.record.identity.id
        }
        let cycle = (0..<3).compactMap { _ in draw(candidates(season, [])) }
        expect(Set(cycle) == ["one", "two", "three"], "a bag cycles only after every eligible ID")
        expect(draw(candidates(season, [])) != cycle.last, "the bag boundary cannot repeat immediately")
        shuffle.clear()
        expect(draw([regular[0], regular[1]], current: "two") == "one", "prefer a different episode to resume")
        expect(draw([regular[0]], viewerID: UUID()) == "one", "other viewers cannot inherit exclusions")
        expect(draw([]) == nil && shuffle.ticket == nil, "no eligible rows clears the old ticket")
        let state = CoreLibState(timeOffset: 99, duration: 100, videoId: "old", timesWatched: 2)
        let saved = CoreCWItem(id: "same", type: "movie", name: "Saved", poster: nil, state: state)
        let otherType = CoreCWItem(id: "same", type: "series", name: "Series", poster: nil, state: state)
        var removed = saved; removed.removed = true
        var temporary = saved; temporary.temp = true
        var historyOnly = saved; historyOnly.previouslyWatched = true
        let live = CoreCWItem(id: "channel", type: "tv", name: "Live", poster: nil, state: state)
        let blankID = CoreCWItem(id: " \n ", type: "movie", name: "Title", poster: nil, state: state)
        let blankName = CoreCWItem(id: "blank", type: "series", name: " \t ", poster: nil, state: state)
        let library = RandomPickPolicy.eligibleLibraryItems([saved, saved, otherType, removed, temporary, historyOnly, live, blankID, blankName])
        expect(library.count == 2, "library identity includes type and excludes unsaved bookkeeping")
        expect(saved.state.timeOffset == 99 && saved.state.timesWatched == 2, "pick preserves saved state")

        func home(_ id: String, _ type: String = "movie", title: String = "Title", release: String? = nil) -> RandomPickPolicy.HomeRecord {
            .init(record: .init(identity: .init(type: type, id: id), title: title, subtitle: type, metadata: []), releaseInfo: release)
        }
        let suggested = home("suggested")
        expect(RandomPickPolicy.homeRecords(recommendations: [suggested, suggested], catalogs: [home("fallback")],
            watchedIDs: [], now: now).map(\.identity.id) == ["suggested"], "Home prefers deduplicated recommendations")
        let homeFallback = RandomPickPolicy.homeRecords(recommendations: [home("watched"), home("future", release: "2027")],
            catalogs: [home("movie"), home("movie"), home("movie", "series"), home("live", "tv"), home(" "),
                       home("blank", title: "  "), home("dated", release: "2026-10-25"), home("range", release: "2027–")],
            watchedIDs: ["watched"], now: now)
        expect(homeFallback.map(\.identity) == [.init(type: "movie", id: "movie"), .init(type: "series", id: "movie")],
               "Home falls back to current valid unwatched VOD, preserving type identity and rejecting known future releases")
        expect(RandomPickPolicy.homeRecords(recommendations: [], catalogs: [], watchedIDs: [], now: now).isEmpty, "Home empty remains empty")
        expect(RandomPickPolicy.homeRecords(recommendations: [], catalogs: [home("unknown-release", release: "2027maybe")],
            watchedIDs: [], now: now).count == 1, "Malformed release text remains unknown rather than an invented future date")

        let profileA = UUID(), profileB = UUID()
        var session = RandomPickPolicy.Session()
        var generator = Generator()
        let record = RandomPickPolicy.episodeRecord(video("ep", 0, 0), type: "series")
        let first = session.select([record], profileID: profileA, scope: "detail:series", using: &generator)!
        expect(session.accepts(first, profileID: profileA, scope: "detail:series", ownerIsCurrent: true,
                               currentRecord: record), "current owner accepts exact record")
        expect(!session.accepts(first, profileID: profileB, scope: "detail:series", ownerIsCurrent: true,
                                currentRecord: record), "profile changed")
        expect(!session.accepts(first, profileID: profileA, scope: "other", ownerIsCurrent: true,
                                currentRecord: record), "title/filter/segment scope changed")
        expect(!session.accepts(first, profileID: profileA, scope: "detail:series", ownerIsCurrent: false,
                                currentRecord: record), "native owner epoch changed, including A-B-A")
        expect(!session.accepts(first, profileID: profileA, scope: "detail:series", ownerIsCurrent: true,
                                currentRecord: nil), "record disappeared")
        let changedCoordinates = RandomPickPolicy.episodeRecord(video("ep", 0, 1), type: "series")
        expect(!session.accepts(first, profileID: profileA, scope: "detail:series", ownerIsCurrent: true,
                                currentRecord: changedCoordinates), "same opaque ID changed coordinates")
        let changedMetadata = RandomPickPolicy.episodeRecord(video("ep", 0, 0, title: "Replaced"), type: "series")
        expect(!session.accepts(first, profileID: profileA, scope: "detail:series", ownerIsCurrent: true,
                                currentRecord: changedMetadata), "same coordinates changed metadata")
        let otherTypeRecord = RandomPickPolicy.episodeRecord(video("ep", 0, 0), type: "movie")
        expect(!session.accepts(first, profileID: profileA, scope: "detail:series", ownerIsCurrent: true,
                                currentRecord: otherTypeRecord), "same ID wrong type")
        let second = session.select([record], profileID: profileA, scope: "detail:series", using: &generator)!
        expect(first.id != second.id, "Pick again creates a unique generation even for the same result")
        expect(!session.accepts(first, profileID: profileA, scope: "detail:series", ownerIsCurrent: true,
                                currentRecord: record), "old Open/Play/Pick-again callbacks cannot borrow new ticket")
        let alternative = RandomPickPolicy.episodeRecord(video("other", 0, 1), type: "series")
        let third = session.select([record, alternative], profileID: profileA, scope: "detail:series", using: &generator)!
        expect(third.record == alternative, "Pick again avoids previous typed identity when alternatives exist")
        let fourth = session.select([record, alternative], profileID: profileA, scope: "detail:series", using: &generator)!
        expect(fourth.record == record, "two-record Pick again alternates eligible identities")
        let singleton = session.select([record], profileID: profileA, scope: "detail:series", using: &generator)!
        expect(singleton.record == record && singleton.id != fourth.id, "singleton remains selectable with fresh authority")
        session.clear()
        expect(!session.accepts(second, profileID: profileA, scope: "detail:series", ownerIsCurrent: true,
                                currentRecord: record), "A-B-A, dismissal and route-pop revocation")
        let calls = generator.calls
        expect(session.select([], profileID: profileA, scope: "empty", using: &generator) == nil, "empty pool")
        expect(calls == generator.calls, "empty pool does not sample RNG")

        let source = RandomPickPolicy.EpisodeSource(identity: .init(type: "series", id: "show"), name: "Show",
                                                    poster: nil, background: nil, videos: [video("ep", 0, 0)])
        let changedSource = RandomPickPolicy.EpisodeSource(identity: source.identity, name: source.name,
            poster: nil, background: nil, videos: [video("ep", 0, 1)])
        expect(source != changedSource, "metadata-source receipt includes exact records")
        print("RandomPickPolicyTests PASS (actual policy and extracted production model declarations)")
    }
}

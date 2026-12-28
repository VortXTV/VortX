import Foundation

@main enum CinemaIntroTests {
    typealias Options = CinemaIntro.Preferences
    typealias Entry = CinemaIntro.Entry

    static func main() throws {
        var count = 0
        func check(_ ok: Bool, _ label: String) {
            count += 1
            if !ok { print("Cinema intro regression: \(label)"); exit(1) }
        }
        func movie(_ fields: [String: Any]) throws -> CoreMetaItem {
            let row = ["id": "movie-a", "type": "movie", "name": "Hidden fixture title"] as [String: Any]
            return try JSONDecoder().decode(CoreMetaItem.self,
                from: JSONSerialization.data(withJSONObject: row.merging(fields) { _, new in new }))
        }

        let settings = Options(enabled: true)
        let normal = Entry(titleID: "movie-a")
        let title = try movie([
            "releaseInfo": "1998", "runtime": "1h 47m",
            "links": [["category": "Certification", "name": "PG-13"], ["category": "imdb", "name": "7.2"]],
            "contentAdvisories": [["category": "language", "severity": "moderate"],
                                    ["category": "violence", "severity": "severe", "spoiler": true]],
            "trailerStreams": [["ytId": "abcdEFGH123"]]
        ])
        func make(_ item: CoreMetaItem, _ options: Options = Options(enabled: true),
                  _ entry: Entry = Entry(titleID: "movie-a"), guide: ContentAdvisory? = nil,
                  rating: Double? = nil, trailers: Bool = true) -> CinemaIntro? {
            CinemaIntro(preferences: options, entry: entry, item: item, guide: guide,
                        enrichedIMDb: rating, trailersAllowed: trailers)
        }

        check(make(title, Options()) == nil, "default off")
        check(Options.read(nil) == Options(), "absent preferences")
        for bytes in [Data(), Data("true".utf8), Data(#"{"enabled":true}"#.utf8), Data(repeating: 65, count: 1024)] {
            check(Options.read(bytes) == Options(), "malformed preferences fail closed")
        }
        let stored = try JSONEncoder().encode(settings)
        check(Options.read(stored) == settings, "settings round trip")
        let profile = UUID()
        let key = Options.key(profile: profile, stamp: "owner-a")
        check(key != Options.key(profile: UUID(), stamp: "owner-a"), "viewer isolation")
        check(key != Options.key(profile: profile, stamp: "owner-b"), "account isolation")
        check(!SettingsBackup.isSyncable(key), "no account export or import")
        let domain = SettingsBackup.fileDomain([key: stored, "vortx.spoilerBlur": true], badgeOwnerPrefix: nil)
        check(domain[key] == nil && domain.count == 1, "no backup export, unrelated key preserved")

        for path in [\Entry.resume, \.episode, \.automatic, \.linked, \.party, \.queued, \.playerOverride, \.otherPlayback] {
            var blocked = normal
            blocked[keyPath: path] = true
            check(make(title, settings, blocked) == nil, "bypass ineligible entry")
        }
        for offset in [0.1, 3, 60, -1, .nan, .infinity] as [Double] {
            check(make(title, settings, .init(titleID: "movie-a", offset: offset)) == nil, "only a zero offset starts the intro")
        }
        check(make(title, settings, .init(titleID: "movie-b")) == nil, "stale title")
        check(make(try movie(["type": "series", "runtime": "121 min"])) == nil, "series")
        check(make(try movie(["hasScheduledVideos": true, "releaseInfo": "1987"])) == nil, "live")
        check(make(try movie(["releaseInfo": "1987", "videos": [["id": "a"], ["id": "b"]]])) == nil, "collection")
        for row in [["id": "ep", "season": 1, "episode": 1], ["id": "part", "season": 0], ["id": "extra", "episode": 0]] as [[String: Any]] {
            check(make(try movie(["releaseInfo": "1998", "videos": [row]])) == nil, "single episodic row")
        }
        check(make(try movie([:])) == nil, "no empty interstitial")
        check(make(try movie(["runtime": "75 min, read more", "releaseInfo": "2002 Visit this site",
                              "description": "Mild language", "links": [["category": "rated", "name": "R. Tap now"],
                                                                       ["category": "imdb", "name": "7.0 followed by copy"]]])) == nil,
              "provider prose is never displayed")
        let invalid = try movie(["runtime": "50000h", "releaseInfo": "0000",
                                 "links": [["category": "rated", "name": "G"], ["category": "age rating", "name": "R"],
                                           ["category": "imdb", "name": "NaN"]]])
        check(make(invalid, rating: .infinity) == nil, "conflicts and unreasonable numbers")
        var show = make(title)!
        check(show.cards == [.ratings(certificate: "PG-13", imdbTenths: 72, advisory: nil),
                             .facts(year: 1998, minutes: 107)], "constrained title facts")
        check(show.trailer == nil && show.duration(voiceOver: false) == 5, "no default trailer and five second cards")
        check(show.duration(voiceOver: true) > 5 && show.duration(voiceOver: true) <= 15, "bounded reading time")
        check(make(title, rating: 8.4)?.cards.first == .ratings(certificate: "PG-13", imdbTenths: 84,
                                                                 advisory: nil), "resident ratings preferred")
        var guide = ContentAdvisory()
        guide.enabled = true
        guard case let .ratings(_, _, report)? = make(title, guide: guide)?.cards.first else { fatalError() }
        check(report?.rows.map(\.category) == [.language] && report?.hidden == true, "advisory consent and spoiler fence")
        guide.duration = .detailOnly
        check(make(title, guide: guide)?.cards == show.cards, "respect detail-only advisories")

        var choices = settings
        choices.ratings = false
        check(make(title, choices)?.cards == [.facts(year: 1998, minutes: 107)], "facts only")
        choices.facts = false
        check(make(title, choices) == nil, "empty configuration")
        choices.trailer = true
        check(make(title, choices, trailers: false) == nil, "trailer switch")
        check(make(try movie(["trailerStreams": [["url": "https://localhost/clip.mp4"]]]), choices) == nil, "invalid trailer")
        check(make(try movie(["trailerStreams": [["url": "https://fixture.invalid/clip.mp4", "infoHash": "test"]]]),
                   choices) == nil, "no provider fallback")
        var preview = make(title, choices)!
        check(preview.cards == [.preview] && preview.trailer?.youTubeID == "abcdEFGH123", "explicit trailer offer")
        check(preview.send(.elapsed(.card(0))) == .play && preview.send(.trailer) == .none, "a trailer is never automatic")
        check(show.send(.trailer) == .none && show.stage == .card(0), "hidden trailer cannot run")
        check(show.send(.elapsed(.card(0))) == .none && show.stage == .card(1), "first card advances")
        check(show.send(.elapsed(.card(0))) == .none && show.stage == .card(1), "old timeout ignored")
        check(show.send(.elapsed(.card(1))) == .play && show.send(.skip) == .none, "timer and skip share one claim")
        let initial = make(title, choices)!
        preview = initial
        check(preview.send(.trailer) == .resolve && preview.stage == .loading, "trailer requires action")
        check(preview.send(.trailer) == .none && preview.send(.elapsed(.card(0))) == .none, "repeated presses and old card")
        check(preview.send(.ready) == .none && preview.stage == .playing, "trailer starts after admission")
        check(preview.send(.elapsed(.loading)) == .none && preview.stage == .playing, "stale load timeout")
        check(preview.send(.ended) == .play && preview.send(.ended) == .none, "end once")
        for exit in [CinemaIntro.Event.skip, .back] {
            for events in [[], [.trailer], [.trailer, .ready], [.trailer, .failed]] as [[CinemaIntro.Event]] {
                preview = initial
                for event in events { _ = preview.send(event) }
                let stage = preview.stage
                check(preview.send(exit) == (exit == .skip ? .play : .cancel), "skip or back from every stage")
                check(preview.send(.ready) == .none && preview.send(.elapsed(stage)) == .none && preview.send(.skip) == .none,
                      "no callbacks after dismissal")
            }
        }
        preview = initial
        check(preview.send(.trailer) == .resolve && preview.send(.elapsed(.loading)) == .none &&
              preview.stage == .unavailable && preview.send(.ready) == .none, "failed or late trailer")
        check(preview.send(.elapsed(.unavailable)) == .play, "failure continues once")
        preview = initial
        _ = preview.send(.trailer)
        _ = preview.send(.ready)
        check(preview.duration(voiceOver: false) <= 20 && preview.send(.elapsed(.playing)) == .play, "bounded preview")
        try CinemaIntroSessionFixture.run(title, check)
        print("PASS \(count) Apple cinema intro checks")
    }
}

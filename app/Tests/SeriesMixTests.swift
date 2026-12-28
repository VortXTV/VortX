import Foundation

@main
enum SeriesMixTests {
    struct Generator: RandomNumberGenerator {
        var value: UInt64 = .max / 2
        mutating func next() -> UInt64 { value &+= 71; return value }
    }

    /// No application or test-profile defaults are touched.
    final class Memory: UserDefaults, @unchecked Sendable {
        var store: [String: Data] = [:]
        override func data(forKey key: String) -> Data? { store[key] }
        override func set(_ value: Any?, forKey key: String) { store[key] = value as? Data }
        override func removeObject(forKey key: String) { store[key] = nil }
    }

    static func video(_ id: String, _ season: Int? = 1, _ episode: Int? = 1,
                      _ released: String? = nil) -> CoreVideo {
        CoreVideo(id: id, title: "Spoiler", released: released, overview: nil,
                  thumbnail: "private-thumbnail", season: season, episode: episode)
    }

    static func item(_ id: String, _ type: String = "series", name: String = "Sample") -> CoreCWItem {
        .init(id: id, type: type, name: name, poster: nil,
              state: .init(timeOffset: 100, duration: 200, videoId: "previous"))
    }

    @MainActor static func main() {
        let a = "tt1234567", b = "tmdb:tv:456", c = "kitsu:34"
        var temp = item("temp"), deleted = item("deleted"), history = item("history")
        temp.temp = true; deleted.removed = true; history.previouslyWatched = true
        let library = SeriesMix.library([item(a), item(a), item(b), item(c), item("film", "movie"),
            item("station", "tv"), temp, deleted, history, item("../x"), item("https://private.invalid/"),
            item("u?token=value"), item("empty", name: "  "), item("bidi", name: "\u{202E}Hidden")])
        precondition(library.map(\.id) == [a, b, c], "Only real saved shows, in library order")
        let available = Set(library.map(\.id))
        var mix = SeriesMix(name: "Friday night")
        precondition(mix.add(a) && !mix.add(a) && !mix.isValid)
        precondition(mix.add(b) && mix.add(c) && mix.isValid)
        precondition(!mix.move(a, by: -1) && !mix.move(a, by: Int.max))
        precondition(mix.move(b, by: 1) && mix.shows.map(\.id) == [a, c, b])
        precondition(mix.move(b, by: -1) && mix.shows.map(\.id) == [a, b, c])
        mix.shows[1].mode = .shuffle
        mix.shows[2].mode = .unwatched
        let original = mix
        precondition(mix.rotation(available: [a]).isEmpty)
        precondition(mix.rotation(available: [a, c]).map(\.id) == [a, c])
        precondition(mix.rotation(available: available, after: a).map(\.id) == [b, c, a])
        let now = ISO8601DateFormatter().date(from: "2026-12-28T10:00:00Z")!
        let episodes = [video("second", 1, 2), video("third", 2, 1), video("first", 1, 1, "2026-10-01")]
        let bad = [video("future", 1, 5, "2027-01-01"), video("special", 0, 1),
                   video("missing", nil, nil), video("zero", 1, 0), video("bad-date", 1, 7, "invalid"),
                   video("conflict", 1, 3), video("conflict", 1, 4), video("https://private.invalid/", 1, 9),
                   video("duplicate-a", 1, 8), video("duplicate-b", 1, 8)]
        var rng = Generator()
        func draw(_ show: SeriesMix.Show, _ watched: Set<String> = [], _ videos: [CoreVideo]? = nil) -> CoreVideo? {
            show.pick(videos: videos ?? (bad + episodes), watched: watched, now: now, using: &rng)
        }
        precondition(draw(mix.shows[0], [], bad) == nil, "Skip conflicting, ambiguous, unsafe, special and unaired rows")
        precondition(draw(mix.shows[0], [], Array(repeating: episodes[0], count: 20_001)) == nil)
        for duplicate in [video("first", 1, 1, "2027-01-01"), video("other", 1, 1, "2027-01-01"), episodes[2]] {
            precondition(draw(mix.shows[0], [], [episodes[2], duplicate]) == nil,
                         "Duplicate raw identities or positions cannot become unambiguous by filtering one entry")
        }
        precondition(draw(mix.shows[0], [], [video("tt7654321:1:1")]) == nil, "Never route another known title")
        precondition(draw(mix.shows[0], [], [video("tt1234567:2:1")]) == nil, "Conflicting episode suffix")
        precondition(draw(mix.shows[0], [], [video(a)]) == nil, "A title ID is not an episode")
        precondition(draw(mix.shows[1], [], [video("tmdb:tv:555:1:1")]) == nil, "Reject another TMDB show")
        precondition(draw(mix.shows[1], [], [video("tt1234567:1:1")]) != nil, "Accept a TMDB series with IMDb videos")
        precondition(draw(mix.shows[0], ["first"])?.id == "first", "In order includes rewatches")
        precondition(draw(mix.shows[2], ["first"])?.id == "second")
        precondition(draw(mix.shows[2], ["first", "second", "third"]) == nil)
        precondition(original == mix, "Preview and redraw leave the cursor unchanged")
        let path = CoreResourcePath(resource: "meta", type: "series", id: a)
        let episodePath = CoreResourcePath(resource: "stream", type: "series", id: "first")
        let itemData = try! JSONSerialization.data(withJSONObject: [
            "id": a, "type": "series", "name": "Show",
            "videos": [["id": "first", "season": 1, "episode": 1, "released": "2026-10-01"]]
        ])
        let item = try! JSONDecoder().decode(CoreMetaItem.self, from: itemData)
        let target = item.videos!.first!
        func frame(stream: CoreResourcePath? = episodePath, pending: Bool = false,
                   retained: Bool = false, live: String? = nil) -> CoreMetaDetails {
            let request = CoreResourceRequest(base: "source", path: path)
            var entries = [CoreMetaEntry(request: request, content: retained ? .loading : .ready(item),
                                         retainedWhileLoading: retained ? .ready(item) : nil)]
            if pending { entries.append(.init(request: request, content: .loading, retainedWhileLoading: nil)) }
            return .init(selected: .init(metaPath: path, liveProvider: live, streamPath: stream),
                         metaItems: entries, streams: [], metaStreams: nil, libraryItem: nil, watchedVideoIds: nil)
        }
        precondition(frame().seriesMixPlayReady(showID: a, video: target))
        precondition(!frame().seriesMixPlayReady(showID: b, video: target))
        precondition(!frame().seriesMixPlayReady(showID: a, video: video("first", 1, 8)))
        for wrong in [frame(stream: nil), frame(pending: true), frame(retained: true), frame(live: "channel"),
                      frame(stream: .init(resource: "meta", type: "series", id: "first")),
                      frame(stream: .init(resource: "stream", type: "series", id: "wrong")),
                      frame(stream: .init(resource: "stream", type: "movie", id: "first"))] {
            precondition(!wrong.seriesMixPlayReady(showID: a, video: target), "Wait for terminal exact episode metadata")
        }
        let ticket = UUID()
        var advances = 0
        func start() -> SeriesMixStart {
            SeriesMixStart(ticketID: ticket, showID: a, video: episodes[2]) { advances += 1 }
        }
        func meta(_ id: String = "first", _ series: String = a, type: String = "series",
                  season: Int = 1, episode: Int = 1) -> PlaybackMeta {
            .init(libraryId: series, videoId: id, type: type, name: "", poster: nil, season: season, episode: episode)
        }
        let cancelled = start()
        let departed = cancelled.handoff(ticketID: ticket, meta: meta())!
        cancelled.revoke()
        departed.accept(meta())
        let inactive = start()
        inactive.cancelUnlessPresented()
        precondition(inactive.handoff(ticketID: ticket, meta: meta()) == nil)
        let privateSession = start()
        precondition(privateSession.handoff(ticketID: ticket, meta: nil) == nil)
        precondition(privateSession.handoff(ticketID: ticket, meta: meta()) == nil)
        for different in [meta("second"), meta("first", b), meta(type: "movie"), meta(season: 2), meta(episode: 2)] {
            let mismatched = start()
            precondition(mismatched.handoff(ticketID: ticket, meta: different) == nil)
            let issued = start()
            let request = issued.handoff(ticketID: ticket, meta: meta())!
            request.accept(different)
            request.accept(meta())
        }
        precondition(advances == 0, "Cancelled, private, departed or mismatched launches cannot advance")
        let confirmed = start()
        precondition(confirmed.handoff(ticketID: UUID(), meta: meta()) == nil, "Unrelated same-title play")
        precondition(confirmed.handoff(ticketID: nil, meta: meta()) == nil)
        precondition(confirmed.isPrepared(ticketID: ticket, showID: a, video: episodes[2]))
        precondition(!confirmed.isPrepared(ticketID: UUID(), showID: a, video: episodes[2]))
        precondition(!confirmed.isPrepared(ticketID: ticket, showID: b, video: episodes[2]))
        precondition(!confirmed.isPrepared(ticketID: ticket, showID: a, video: episodes[0]))
        let launch = confirmed.handoff(ticketID: ticket, meta: meta())!
        precondition(!confirmed.isPrepared(ticketID: ticket, showID: a, video: episodes[2]))
        precondition(advances == 0, "Even a resolved player request still needs an accepted start")
        confirmed.cancelUnlessPresented()
        launch.accept(meta())
        launch.accept(meta())
        precondition(advances == 1 && confirmed.handoff(ticketID: ticket, meta: meta()) == nil, "Only once")
        precondition(mix.accept(show: original.shows[0], video: episodes[2]))
        precondition(!mix.accept(show: original.shows[0], video: episodes[2]), "A stale preview cannot commit twice")
        precondition(mix.rotation(available: available).map(\.id) == [b, c, a])
        precondition(draw(mix.shows[0])?.id == "second")
        precondition(mix.accept(show: mix.shows[0], video: episodes[0]))
        precondition(draw(mix.shows[0])?.id == "third", "Cross-season order")
        precondition(mix.accept(show: mix.shows[0], video: episodes[1]))
        precondition(draw(mix.shows[0])?.id == "first", "Wrap")
        let shuffled = draw(mix.shows[1])!
        precondition(mix.accept(show: mix.shows[1], video: shuffled))
        precondition(draw(mix.shows[1])?.id != shuffled.id)
        precondition(draw(mix.shows[1], [], [shuffled]) == shuffled)
        precondition(mix.accept(show: mix.shows[2], video: episodes[0]))
        precondition(draw(mix.shows[2])?.id == "third", "Unwatched advances even before history refresh")
        precondition(draw(mix.shows[2], ["second", "third"])?.id == "first", "Unwatched wraps to outstanding rows")
        precondition(mix.move(c, by: -1) && mix.rotation(available: available).first?.id == b)
        mix.remove(c)
        precondition(mix.isValid && mix.rotation(available: available).first?.id == a)
        mix.resetProgress()
        precondition(draw(mix.shows[0])?.id == "first" && mix.shows[1].mode == .shuffle)
        for name in ["", "  ", "A\nB", "\u{202E}X", "https://example.invalid/", String(repeating: "a", count: 61)] {
            var invalid = mix
            invalid.name = name
            precondition(!invalid.isValid)
        }
        var large = mix
        for i in 2..<20 { precondition(large.add("show\(i)")) }
        precondition(!large.add("show20") && large.isValid)
        var partial = SeriesMixBook()
        precondition(partial.save(original, available: available))
        precondition(!partial.advance(original, show: original.shows[2], video: episodes[2], available: [a, b]))
        precondition(!partial.advance(original, show: original.shows[0], video: episodes[2], available: [a]))
        precondition(partial.advance(original, show: original.shows[0], video: episodes[2], available: [a, b]),
                     "An unavailable third show must not block the other two")
        precondition(!partial.advance(original, show: original.shows[1], video: episodes[2], available: available))
        var queue = PlaybackTitleQueuePolicy()
        let first = original.shows[0].candidate(title: "First", video: episodes[2])!
        let second = original.shows[1].candidate(title: "Second", video: episodes[0])!
        precondition(first.videoIDHint == "first" && first.episodeLabel == "S1 · E1")
        precondition(original.shows[0].candidate(title: "First", video: video("https://url.invalid")) == nil)
        let pair = [first, second]
        precondition(original.admitsRound(pair, available: [a, b], emptyQueue: true))
        precondition(!original.admitsRound(pair, available: [a, b], emptyQueue: false))
        precondition(!original.admitsRound([first], available: available, emptyQueue: true))
        precondition(!original.admitsRound([first, first], available: available, emptyQueue: true))
        precondition(!original.admitsRound([second, first], available: available, emptyQueue: true))
        precondition(!original.admitsRound(pair, available: [b, c], emptyQueue: true))
        precondition(queue.appendCandidates(pair) && queue.upcoming.map(\.candidate) == pair)
        let exact = DetailEpisodeTargetPolicy.preferred(orderedIDs: ["first", "second"], initialVideoID: first.videoIDHint,
            initialResumeSeconds: nil, newerPlaybackID: nil, localWatched: ["first"], watched: ["first"], initialIsExact: true)
        precondition(exact?.videoID == "first", "Rewatch keeps the queued hint")
        let normal = DetailEpisodeTargetPolicy.preferred(orderedIDs: ["first", "second"], initialVideoID: first.videoIDHint,
            initialResumeSeconds: nil, newerPlaybackID: nil, localWatched: ["first"], watched: ["first"])
        precondition(normal?.videoID == "second", "Ordinary Continue Watching still advances")
        let defaults = Memory(), viewer = "viewer-A", other = "viewer-B"
        let empty = SeriesMixBook()
        var book = empty
        precondition(!book.save(mix, available: [a]))
        precondition(book.save(mix, available: available))
        precondition(!book.persist(replacing: empty, viewer: viewer, defaults: defaults, current: { false }))
        precondition(defaults.store.isEmpty)
        precondition(book.persist(replacing: empty, viewer: viewer, defaults: defaults, current: { true }))
        precondition(SeriesMixBook.load(viewer: other, defaults: defaults) == empty)
        precondition(SeriesMixBook.load(viewer: viewer, defaults: defaults) == book)
        let payload = String(decoding: defaults.store.values.first!, as: UTF8.self)
        precondition(!payload.contains("Spoiler") && !payload.contains("private-thumbnail") && !payload.contains("previous"))
        var edited = book
        mix.name = "Renamed"
        precondition(edited.save(mix, available: available) && edited.mixes.count == 1)
        precondition(edited.persist(replacing: book, viewer: viewer, defaults: defaults, current: { true }))
        precondition(!empty.persist(replacing: book, viewer: viewer, defaults: defaults, current: { true }),
                     "A second window with an obsolete document cannot overwrite a rename")
        var removed = edited
        removed.remove(mix.id)
        precondition(removed == empty && removed.persist(replacing: edited, viewer: viewer, defaults: defaults, current: { true }))
        precondition(defaults.store.isEmpty)
        for i in 0..<20 {
            var next = SeriesMix(name: "Show mix \(i)")
            next.shows = large.shows
            precondition(removed.save(next, available: Set(large.shows.map(\.id))))
        }
        precondition(!removed.save(mix, available: available))
        precondition(removed.persist(replacing: empty, viewer: viewer, defaults: defaults, current: { true }))
        let key = SeriesMixBook.prefix + viewer
        defaults.store[key] = Data(repeating: 0, count: 256_000)
        precondition(SeriesMixBook.load(viewer: viewer, defaults: defaults) == nil)
        precondition(!book.persist(replacing: empty, viewer: viewer, defaults: defaults, current: { true }))
        SeriesMixBook.purge(viewer: viewer, defaults: defaults)
        precondition(defaults.store.isEmpty)
        print("PASS Series Mixes — saved membership, cursor, redraw, modes, edits, bounds, privacy and cold restore")
    }
}

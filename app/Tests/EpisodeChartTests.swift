import Foundation

@main enum EpisodeChartTests {
    static func main() async throws {
        let now = Date(timeIntervalSince1970: 1_735_689_600)
        func item(_ id: String, _ season: Int?, _ episode: Int?, _ date: String? = "2024-12-01") -> CoreVideo {
            CoreVideo(id: id, title: "A spoiler", released: date, overview: "The ending",
                      thumbnail: "private-art", season: season, episode: episode)
        }
        let scope = EpisodeChart.Scope(title: "show", viewer: "one")
        var book = EpisodeChart.Scores()
        book.record([0: EpisodeScores(imdb: 8.75)], season: 0, scope: scope)
        book.record([2: EpisodeScores(tmdb: 91), 5: EpisodeScores(trakt: 82),
                     7: EpisodeScores(imdb: .infinity), 8: EpisodeScores(imdb: 9.5),
                     9: EpisodeScores(imdb: 9), 10: EpisodeScores(imdb: 0),
                     11: EpisodeScores(imdb: 11)], season: 1, scope: scope)
        precondition(book.values(in: .init(title: "another", viewer: "one")).isEmpty)
        precondition(book.values(in: .init(title: "show", viewer: "two")).isEmpty)
        let listed = [item("bonus", 0, 0), item("opaque/ep2", 1, 2), item("s1.5", 1, 5, nil),
                      item("s1.7", 1, 7), item("s1.8", 1, 8, "2025-01-01T00:00:01Z"),
                      item("s1.9", 1, 9, "2025-02-29"), item("s1.10", 1, 10),
                      item("s1.11", 1, 11), item("s4.2", 4, 2, "2025-01-01T00:00:00.000Z")]
        func chart(_ rows: [CoreVideo], safe: Bool = true,
                   watched: Set<String>? = ["bonus", "opaque/ep2", "s1.8", "s1.9", "elsewhere"]) throws -> [EpisodeChart.Season] {
            try EpisodeChart.rows(.init(title: "show", videos: rows, watched: watched,
                                        spoilerSafe: safe, ratings: book.values(in: scope)), now: now)
        }
        let seasons = try chart(listed.reversed())
        precondition(seasons.map(\.id) == [0, 1, 4])
        precondition(seasons[0].cells.first?.detail == .score(8.75) && seasons[0].watchedCount == 1)
        let first = seasons[1]
        precondition(first.cells.map(\.number) == [2, 5, 7, 8, 9, 10, 11])
        precondition(first.watchedCount == 1 && first.listedCount == 5)
        precondition(first.cells.map(\.detail) == [.score(9.1), .hidden, .hidden, .upcoming,
                                                  .unavailable, .hidden, .hidden])
        precondition(first.cells[1].undated && first.cells[1].watched == false)
        precondition(first.cells[3].target == nil && first.cells[4].target == nil)
        precondition(seasons[2].cells.first?.target != nil && seasons[2].watchedCount == 0)
        let visible = try chart(listed, safe: false)
        precondition(visible[1].cells.map(\.detail) == [.score(9.1), .score(8.2), .unrated,
                                                       .upcoming, .unavailable, .unrated, .unrated])
        precondition(visible[2].cells.first?.detail == .unrated, "never borrow a score from another season")
        let unknown = try chart(listed, watched: nil)
        precondition(unknown[1].watchedCount == nil && unknown[1].cells[0].watched == nil)
        precondition(unknown[1].cells[0].detail == .hidden)
        precondition(!String(describing: seasons).contains("A spoiler") && !String(describing: seasons).contains("private-art"))
        let target = first.cells[0].target!
        precondition(target.videoID == "opaque/ep2" && target.season == 1 && target.episode == 2)
        precondition(target.isCurrent(title: "show", videos: listed, now: now))
        precondition(!target.isCurrent(title: "different", videos: listed, now: now))
        precondition(!target.isCurrent(title: "show", videos: [item(target.videoID, 1, 3)], now: now))
        precondition(!target.isCurrent(title: "show", videos: listed + [item("duplicate", 1, 2)], now: now))
        precondition(!target.isCurrent(title: "show", videos: listed + [item(target.videoID, 2, 1)], now: now))
        precondition(!target.isCurrent(title: "show", videos: [item(target.videoID, 1, 2, "2099-12-12")], now: now))
        let bad = [item("dup", 1, 1), item("dup", 4, 3), item("same", 1, 2), item("other", 1, 2),
                   item(" ", 1, 3), item("show", 1, 4), item("id", nil, 2), item("id2", 5, nil),
                   item("negative", -1, 2), item("negative", 2, -1), item("x", 1, 6), item("x", nil, nil),
                   item("repeat", 1, 7), item("repeat", 1, 7)]
        let rejected = try chart(bad, safe: false, watched: Set(bad.map(\.id)))
        precondition(rejected.map(\.id) == [1, 4] && rejected[0].cells.map(\.number) == [1, 2, 3, 4, 6, 7])
        precondition(rejected.allSatisfy { $0.listedCount == 0 && $0.watchedCount == 0 })
        precondition(rejected.flatMap(\.cells).allSatisfy { $0.detail == .unavailable && $0.target == nil })
        let empty = try chart([item("unknown", nil, nil)])
        precondition(empty.isEmpty)
        // A watched ID with contradictory metadata must not unhide another episode's score.
        let identities: [(String, String, Int, Int, Bool)] = [
            ("tt1234567", "tt1234567:1:1", 1, 2, false),
            ("tt1234567", "tt7654321:1:3", 1, 3, false),
            ("tt1234567", "tt1234567:2:3", 1, 3, false),
            ("tt1234567", "tt1234567:0:0", 0, 0, true),
            ("tt1234567", "tt1234567:1", 1, 1, false),
            ("tt1234567", "tt1234567:1:2:3", 1, 2, false),
            ("tt1234567", "tt1234567:1:+2", 1, 2, false),
            ("tt1234567", "imdb:tt1234567:1:1", 1, 2, false),
            ("imdb:tt1234567", "tt1234567:1:2", 1, 2, true),
            ("imdb:tt1234567", "tt7654321:1:2", 1, 2, false),
            ("tt1234567", "imdb:tt1234567:0:0", 0, 0, true),
            ("tmdb:series:123", "tmdb:show:123:1:2", 1, 2, true),
            ("tmdb:show:123", "tmdb:series:124:1:2", 1, 2, false),
            ("anilist:42", "anilist:43:1:2", 1, 2, false),
            ("mal:42", "mal:42:1:2", 1, 2, true),
            ("anidb:42", "anidb:43:1:2", 1, 2, false),
            ("series", "anilist:123:1:4", 1, 2, false),
            ("tmdb:series:123", "tmdb:123:1:2", 1, 2, true),
            ("tmdb:123", "tmdb:tv:123:0:4", 0, 4, true),
            ("tmdb:series:123", "tmdb:series:123:1:7", 1, 8, false),
            ("tmdb:123", "tmdb:tv:124:0:4", 0, 4, false),
            ("tmdb:123", "tmdb:movie:123:0:4", 0, 4, false),
            ("tmdb:123", "tt1234567:1:2", 1, 2, true),
            ("tmdb:123", "tt1234567:1:2", 1, 3, false),
            ("kitsu:460", "kitsu:460:5", 2, 5, true),
            ("kitsu:460", "kitsu:460:6", 2, 5, false),
            ("kitsu:460", "kitsu:461:5", 2, 5, false),
            ("kitsu:460", "kitsu:460:0:0", 0, 0, true),
            ("tvdb:901", "tvdb:902:1:2", 1, 2, false),
            ("series:alpha", "series:alpha:0:2", 0, 3, false),
            ("series:alpha", "other:1:2", 0, 3, true),
            ("tt1234567", "opaque:episode/4", 1, 4, true)
        ]
        for (title, id, season, episode, admitted) in identities {
            let videos = [item(id, season, episode)]
            let input = EpisodeChart.Input(title: title, videos: videos, watched: [id],
                                           spoilerSafe: true, ratings: [season: [episode: 8.2]])
            let result = try EpisodeChart.rows(input, now: now)[0]
            let cell = result.cells[0]
            let requested = EpisodeChart.Target(title: title, videoID: id, season: season, episode: episode)
            guard result.listedCount == (admitted ? 1 : 0), result.watchedCount == (admitted ? 1 : 0),
                  cell.detail == (admitted ? .score(8.2) : .unavailable),
                  cell.watched == (admitted ? true : nil), cell.target == (admitted ? requested : nil),
                  requested.isCurrent(title: title, videos: videos, now: now) == admitted else {
                print("FAIL chart identity", title, id, season, episode, cell.detail)
                exit(1)
            }
        }
        print("PASS chart identities", identities.count, "canonical, opaque, cross-catalogue and special cases")
        let large = (1...2_003).map { item("long.\($0)", 7, $0 * 3, nil) } + [item("last", 7, .max)]
        let row = try chart(large.reversed(), safe: false, watched: ["last"])[0]
        precondition(row.listedCount == large.count && row.watchedCount == 1 && row.pageCount > 100)
        precondition(row.page(-1).isEmpty && row.page(.max).isEmpty)
        precondition(row.page(row.pageCount - 1).last?.target?.videoID == "last")
        precondition((0..<row.pageCount).flatMap { row.page($0).map(\.number) } == large.compactMap(\.episode))
        precondition(row.page(3).count == EpisodeChart.Season.pageSize)
        book.record([:], season: 1, scope: scope)
        precondition(book.values(in: scope)[1] == nil && book.values(in: scope)[0] != nil)
        book.record([1: EpisodeScores(imdb: 7)], season: 7, scope: .init(title: "new", viewer: "two"))
        precondition(book.values(in: scope).isEmpty)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try EpisodeChart.rows(.init(title: "show", videos: large, watched: [],
                                               spoilerSafe: true, ratings: [:]), now: now)
        }
        do { _ = try await cancelled.value; preconditionFailure("cancelled projection escaped") }
        catch is CancellationError {}
        print("PASS chart • scoped scores, real watched counts, hidden metadata, sparse seasons, dates, malformed routes, page jumps, cancellation")
    }
}

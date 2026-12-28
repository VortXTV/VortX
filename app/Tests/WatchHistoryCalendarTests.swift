import Foundation

@main enum WatchHistoryCalendarTests {
    static let leapDay: UInt64 = 1_709_164_800
    static let newYear: UInt64 = 1_735_689_600

    static func row(_ id: String, _ video: String?, _ time: UInt64, marked: Bool = true,
                    name: String = "Northern Lights", type: String = "series") -> VortxJSON {
        .object(["metaId": .string(id), "type": .string(type), "name": .string(name),
                 "videoId": video.map(VortxJSON.string) ?? .null, "updatedAt": .unsigned(time),
                 "watched": .bool(marked), "offsetMs": .integer(marked ? 0 : 250),
                 "timesWatched": .unsigned(100), "durationMs": .integer(2_400_000)])
    }

    static func source(_ rows: [VortxJSON], _ current: [VortxJSON] = [],
                       points: [String: VortxJSON] = [:]) -> VortxJSON {
        .object(["history": .array(rows), "continueWatching": .array(current), "resumeById": .object(points),
                 "watchedTitles": .object(["unproven": .integer(900)]),
                 "watchedVideoIdsByTitle": .object(["show": .array([.string("show:9:99")])])])
    }

    static func main() async throws {
        typealias History = WatchHistoryCalendar
        let marks = [row("show", "show:2:1", leapDay), row("show", "show:2:1", newYear),
                     row("show", "show:2:2", newYear - 1), row("show", "show:2:3", leapDay + 1),
                     row("show", nil, leapDay), row("show", nil, leapDay, type: "movie"),
                     row("live", "live", leapDay, type: "channel"),
                     row("vortx:private", nil, leapDay, type: "movie"),
                     row("unsafe", nil, leapDay, name: "https://example.invalid/a"),
                     row("bad", nil, .max), row("unknown", nil, 0), row("future", nil, newYear + 1),
                     row("false", nil, newYear, marked: false)]
        let current = [row("show", "show:2:1", newYear, marked: false),
                       row("show", "show:2:3", newYear - 2, marked: false),
                       row("other", "other:0:1", leapDay, marked: false, name: "Été")]
        let history = try History(playback: source(marks, current), library: .object([:]), now: newYear)
        let reverse = try History(playback: source(marks.reversed(), current.reversed()), library: .object([:]), now: newYear)
        precondition(history.rows == reverse.rows && history.rows.count == 6)
        precondition(history.rows[0].marked && history.rows[0].season == 2 && history.rows[0].episode == 1)
        precondition(!history.rows[2].marked && history.rows[2].episode == 3)
        precondition(history.overall.movies == 1 && history.overall.series == 2 && history.overall.episodes == 4)
        precondition(history.overall.marks == 4 && history.overall.progress == 2 && history.years == [2025, 2024])
        precondition(history.annual[2024]?.episodes == 3 && history.annual[2025]?.episodes == 1)
        let first = Int(newYear / 86_400), feb = Int(leapDay / 86_400)
        precondition(history.range(on: first) == 0..<1 && history.range(on: first - 1) == 1..<3)
        precondition(history.range(on: feb).count == 3 && history.range(on: feb + 1).isEmpty)
        precondition(history.breakdown(on: first - 1).marks == 1 && history.breakdown(on: first - 1).progress == 1)
        precondition(history.breakdown(on: feb).marks == 2 && history.breakdown(on: feb).progress == 1)
        precondition(history.breakdown(on: feb + 1).progress == 0)
        let month = History.Month(day: feb)
        precondition(month.days.count == 29 && month.days.last == feb)
        precondition(month.offset(1).days.first == feb + 1 && History.Month(day: first).offset(-1).year == 2024)
        precondition(month.offset(12).days.count == 28 && month.leadingSpaces(firstWeekday: 2) == 3)
        let hits = try history.search("northern s2 e3")
        let special = try history.search("ete S0E1")
        let series = try history.search("", title: history.rows[0].title)
        precondition(hits == [2] && special.count == 1 && series.count == 4)
        precondition(history.rows[special[0]].season == 0 && !history.rows[special[0]].marked)
        let log: VortxJSON = .object([
            "resumeVault": .object(["aliases": .object(["tt8": .string("tmdb:tv:33")])]),
            "watchLog": .object(["tmdb:33:1:2": .object(["reset_at": .unsigned(newYear)]),
                                 "gone": .object(["removed_at": .unsigned(leapDay)]),
                                 "x:2:1": .object(["resume_at": .unsigned(newYear), "resume_ms": .integer(20)]),
                                 "x:2:2": .object(["resume_at": .unsigned(newYear), "resume_ms": .integer(400)])]),
            "watchContexts": .object(["x:2:1": .object(["metaId": .string("x"), "type": .string("series"),
                                                       "videoId": .string("x:2:1"), "name": .string("Exact")]),
                                      "x:2:2": .object(["metaId": .string("x"), "type": .string("series"),
                                                       "videoId": .string("x:2:2"), "name": .string("Other")])])])
        let archived = source([row("tt8", "tt8:1:2", newYear), row("tt8", "tt8:1:1", leapDay),
                               row("tmdb:33", "tmdb:33:1:1", newYear), row("gone", "gone:2:1", leapDay)],
                              points: ["x:2:1": .object(["offsetMs": .integer(20)]),
                                       "x:2:2": .object(["offsetMs": .integer(20)]),
                                       "unknown": .object(["offsetMs": .integer(20), "updatedAt": .unsigned(newYear)])])
        let projected = try History(playback: archived, library: log, now: newYear)
        precondition(projected.rows.count == 2 && projected.overall.marks == 1 && projected.overall.progress == 1)
        precondition(projected.rows.contains { !$0.marked && $0.name == "Exact" })
        let empty = try History(playback: source([]), library: .object([:]), now: newYear)
        precondition(empty.rows.isEmpty && empty.years.isEmpty)
        do {
            _ = try History(playback: .object([:]), library: .object([:]), now: newYear)
            preconditionFailure("Missing playback must not look like successful empty history")
        } catch {}
        try linkedEpisodes()
        try linkedParentRetirements()
        try retainedPositions()
        try coordinates()
        try normalizedGenres()
        try uniqueRanking()
        try await scale()
        print("PASS calendar • UTC, latest records, marks, progress, activity, aliases, resets, exact positions, search and cancellation")
    }

    static func linkedEpisodes() throws {
        let first = row("kitsu:1", "kitsu:1:2", newYear, name: "Alternative")
        let second = row("tt123", "tt123:1:1", newYear, name: "Original")
        let aliases: VortxJSON = .object(["resumeVault": .object([
            "aliases": .object(["kitsu:1:2": .string("tt123:1:1")])])])
        let opaque = [row("other", "v1", newYear), row("another", "v1", newYear)]
        for rows in [[first, second], [second, first]] {
            let index = try WatchHistoryCalendar(playback: source(rows + opaque), library: aliases, now: newYear)
            guard index.rows.count == 3, index.overall.episodes == 1,
                  index.rows.contains(where: { $0.name == "Original" && $0.episode == 1 }) else {
                print("FAIL explicit episode alias across unlinked parents or unrelated opaque IDs")
                exit(1)
            }
        }
    }

    static func linkedParentRetirements() throws {
        let rows = [row("kitsu:1", "kitsu:1:2", leapDay, name: "Alternative"),
                    row("tt123", "tt123:1:1", leapDay, name: "Original"),
                    row("kitsu:1", "kitsu:1:3", leapDay, name: "A sibling"),
                    row("tt123", "tt123:1:2", leapDay, name: "B sibling")]
        let aliases: VortxJSON = .object(["aliases": .object(["kitsu:1:2": .string("tt123:1:1")])])
        for field in ["removed_at", "reset_at"] {
            for (parent, sibling) in [("kitsu:1", "B sibling"), ("tt123", "A sibling")] {
                let file: VortxJSON = .object(["resumeVault": aliases,
                    "watchLog": .object([parent: .object([field: .unsigned(newYear)])])])
                for data in [rows, Array(rows.reversed())] {
                    let index = try WatchHistoryCalendar(playback: source(data), library: file, now: newYear)
                    guard index.rows.map(\.name) == [sibling], index.overall.episodes == 1 else {
                        print("FAIL linked parent retirement revived an episode", parent, field, index.rows.map(\.name))
                        exit(1)
                    }
                    let newer = row("tt123", "tt123:1:1", newYear + 1, name: "New viewing")
                    let after = try WatchHistoryCalendar(playback: source([newer] + data), library: file, now: newYear + 1)
                    guard after.rows.map(\.name) == ["New viewing", sibling] else {
                        print("FAIL linked parent retirement hid later viewing or unrelated episodes")
                        exit(1)
                    }
                }
            }
        }
        let clock: VortxJSON = .object(["removed_at": .unsigned(newYear)])
        let context: VortxJSON = .object(["metaId": .string("kitsu:1"), "type": .string("series"),
                                           "videoId": .string("kitsu:1:2")])
        let file: VortxJSON = .object(["resumeVault": aliases, "watchLog": .object(["kitsu:1": clock]),
                                     "watchContexts": .object(["kitsu:1:2": context])])
        let viaContext = try WatchHistoryCalendar(playback: source([rows[1]]), library: file, now: newYear)
        let plain: VortxJSON = .object(["resumeVault": aliases, "watchLog": .object(["kitsu:1": clock])])
        let rail = row("kitsu:1", "kitsu:1:2", leapDay, marked: false)
        let viaRail = try WatchHistoryCalendar(playback: source([rows[1]], [rail]), library: plain, now: newYear)
        let noOwner = try WatchHistoryCalendar(playback: source([rows[1]]), library: plain, now: newYear)
        let numeric: VortxJSON = .object(["resumeVault": aliases, "watchLog": .object(["tt123:1": clock])])
        let absolute = try WatchHistoryCalendar(playback: source(rows), library: numeric, now: newYear)
        guard viaContext.rows.isEmpty, viaRail.rows.isEmpty, noOwner.rows.count == 1,
              absolute.overall.episodes == 3 else {
            print("FAIL only explicitly bound series parents can retire linked episodes")
            exit(1)
        }
        print("PASS either linked parent retired, unrelated siblings and new viewing preserved in either order")
    }

    static func retainedPositions() throws {
        let context: VortxJSON = .object(["metaId": .string("show"), "videoId": .string("show:1:1")])
        let item: VortxJSON = .object(["kind": .string("standard"), "type": .string("series"), "id": .string("show"),
                                       "name": .string("Example"), "genres": .array([.string("Drama"), .string("Drama")])])
        let library: VortxJSON = .object(["items": .array([item]), "watchContexts": .object(["show:1:1": context])])
        let point: VortxJSON = .object(["offsetMs": .integer(200), "updatedAt": .unsigned(newYear)])
        let current = [row("reset", "reset:1:1", newYear, marked: false)]
        let data = source([row("show", "show:1:3", leapDay),
                           row("show", "show:1:2", newYear, marked: false)], current,
                          points: ["show:1:1": point, "reset:1:1": .null])
        let index = try WatchHistoryCalendar(playback: data, library: library, now: newYear)
        guard index.rows.count == 3, index.overall.series == 1, index.overall.marks == 1,
              index.overall.progress == 2, index.overall.genreCoverage == 1,
              index.overall.genres.first?.count == 1, index.rows.contains(where: { $0.name == "Example" }),
              index.annual[2025]?.episodes == 2, index.annual[2024]?.episodes == 1 else {
            print("FAIL projected progress, retained per-episode positions, reset veto and typed genres",
                  index.rows.count, index.overall.series, index.overall.progress)
            exit(1)
        }
    }

    static func coordinates() throws {
        let marks = [row("kitsu:123", "kitsu:123:4", newYear),
                     row("tt8", "tt8:4", newYear), row("tmdb:33", "tmdb:33:6", leapDay),
                     row("tt8", "tt8:1:1", newYear), row("tt8", "tt8:1:10", newYear),
                     row("tt8", "tt8:10:1", newYear), row("show", "opaque", newYear)]
        let file: VortxJSON = .object([
            "resumeVault": .object(["aliases": .object(["tt8": .string("tmdb:tv:33")])]),
            "watchLog": .object(["tmdb:33:4": .object(["removed_at": .unsigned(newYear)]),
                                 "tt8:6": .object(["reset_at": .unsigned(leapDay)])])])
        let index = try WatchHistoryCalendar(playback: source(marks), library: file, now: newYear)
        let episode = try index.search("E4"), season = try index.search("S1")
        let one = try index.search("S1E1"), padded = try index.search("S01 E01")
        guard index.rows.count == 5, index.overall.episodes == 4,
              episode.count == 1, index.rows[episode[0]].season == nil, index.rows[episode[0]].episode == 4,
              season.count == 2, one.count == 1, one == padded, index.rows[one[0]].episode == 1 else {
            print("FAIL absolute episodes, aliased removals or exact S1E1 matching", index.rows.count,
                  index.overall.episodes, episode.count, season.count, one.count, padded.count)
            exit(1)
        }
        print("PASS absolute episode labels, parent aliases in both directions and exact S1E1 matching")
    }

    static func normalizedGenres() throws {
        func item(_ id: String, _ genres: [String]) -> VortxJSON {
            .object(["kind": .string("standard"), "type": .string("series"), "id": .string(id),
                     "genres": .array(genres.map(VortxJSON.string))])
        }
        let rows = [row("show", "show:1:1", newYear), row("show", "show:1:2", newYear),
                    row("other", "other:1:1", newYear), row("blank", "blank:1:1", newYear)]
        let variants = [" Drama ", "DRAMA", "drama", "  ", "Sci-Fi"]
        for reverse in [false, true] {
            let items = [item("show", reverse ? variants.reversed() : variants),
                         item("other", ["dRaMa\n"]), item("blank", ["\n "])]
            let data = source(reverse ? rows.reversed() : rows)
            let saved: VortxJSON = .object(["items": .array(reverse ? items.reversed() : items)])
            let index = try WatchHistoryCalendar(playback: data, library: saved, now: newYear)
            for summary in [index.overall, index.annual[2025]!] {
                guard summary.genreCoverage == 2, summary.genres.map(\.name) == ["Drama", "Sci-Fi"],
                      summary.genres.map(\.count) == [2, 1] else {
                    print("FAIL case and whitespace variants must count once per title", summary.genres)
                    exit(1)
                }
            }
        }
        print("PASS genre case and whitespace variants count once per title in either order")
    }

    static func uniqueRanking() throws {
        let rows = [row("show", "show:01:0099", leapDay), row("show", "show:1:99", newYear),
                    row("show", "show:2:70", newYear), row("show", "show:1:204", newYear),
                    row("show", nil, newYear, type: "movie"), row("star", "star:1:10", leapDay, name: "星"),
                    row("lost", "lost:1:5", leapDay), row("other", "other:02", leapDay),
                    row("other", "other:2", newYear), row("other", "other:1:2", newYear)]
        let saved: VortxJSON = .object(["watchLog": .object([
            "lost:01:05": .object(["removed_at": .unsigned(newYear)])])])
        let a = try WatchHistoryCalendar(playback: source(rows), library: saved, now: newYear)
        let b = try WatchHistoryCalendar(playback: source(rows.reversed()), library: saved, now: newYear)
        let ranking = a.overall.mostRecorded
        guard a.rows == b.rows, a.rows.count == 7, a.overall.episodes == 6, a.overall.titles == 4,
              a.overall.movies == 1, a.overall.genres.isEmpty, a.annual[2024]?.episodes == 1,
              ranking.map(\.count) == [3, 2, 1, 1],
              Set(ranking.map { a.rows[$0.row].title }).count == 4 else {
            print("FAIL duplicate episode spellings, padded removal, Unicode names or one row per typed title",
                  a.rows.count, a.overall.episodes, ranking.map(\.count))
            exit(1)
        }
        let paired = [row("other", "other:01:04", leapDay), row("show", "show:1:7", newYear)]
        for mapping in [["other:1:4": "show:1:7"], ["other:01:04": "show:01:07"]] {
            let file: VortxJSON = .object(["resumeVault": .object([
                "aliases": .object(mapping.mapValues(VortxJSON.string))])])
            let joined = try WatchHistoryCalendar(playback: source(paired), library: file, now: newYear)
            guard joined.overall.episodes == 1, joined.overall.titles == 1, joined.rows.first?.title.id == "show"
            else { print("FAIL episode alias with padded source or destination counted twice"); exit(1) }
            let removed: VortxJSON = .object(["resumeVault": file["resumeVault"]!,
                "watchLog": .object(["show:1:7": .object(["removed_at": .unsigned(newYear)])])])
            let after = try WatchHistoryCalendar(playback: source(paired), library: removed, now: newYear)
            guard after.rows.isEmpty else { print("FAIL padded episode alias revived a deletion"); exit(1) }
        }
        print("PASS typed title ranking, padded episodes and deletion clocks, Unicode names and imported counters")
    }

    static func scale() async throws {
        let rows = (0..<100_000).map { row("series", "series:1:\($0 + 1)", newYear - UInt64($0)) }
        let input = source(rows)
        let clock = ContinuousClock()
        let start = clock.now
        let history = try WatchHistoryCalendar(playback: input, library: .object([:]), now: newYear)
        precondition(history.rows.count == 100_000 && history.overall.episodes == 100_000)
        let matches = try history.search("S1E100000")
        precondition(matches == [99_999])
        print("100k rows, index and search", clock.now - start)
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try WatchHistoryCalendar(playback: input, library: .object([:]), now: newYear)
        }
        do { try await task.value; preconditionFailure("Cancelled projection completed") }
        catch is CancellationError {}
    }
}

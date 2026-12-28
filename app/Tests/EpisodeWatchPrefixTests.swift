import Foundation

@main enum EpisodeWatchPrefixTests {
    static func main() async throws {
        let now = Date(timeIntervalSince1970: 1_735_689_600)
        func row(_ id: String, _ s: Int?, _ e: Int?, _ released: String? = "2024-01-01") -> CoreVideo {
            .init(id: id, title: nil, released: released, overview: nil, thumbnail: nil, season: s, episode: e)
        }
        let empty: VortxJSON = .object(["watchedVideoIdsByTitle": .object([:]), "watchedTitles": .object([:]),
            "resumeById": .object([:]), "history": .array([]), "continueWatching": .array([])])
        @Sendable func metadata(_ row: CoreVideo) -> VortxJSON {
            .object(["id": .string(row.id), "season": row.season.map { .integer(Int64($0)) } ?? .null,
                     "episode": row.episode.map { .integer(Int64($0)) } ?? .null,
                     "released": row.released.map(VortxJSON.string) ?? .null])
        }
        let anchor = row("show:3:2", 3, 2, "2025-01-01T00:00:00.000Z")
        func plan(_ rows: [CoreVideo], through: CoreVideo? = nil, playback: VortxJSON? = nil,
                  library: VortxJSON = .object([:])) throws -> EpisodeWatchPrefix? {
            try EpisodeWatchPrefix.review(title: "show", through: through ?? anchor, videos: rows,
                                          inventory: rows.map(metadata), playback: playback ?? empty, library: library, now: now)
        }
        let shuffled = [anchor, row("after", 3, 3), row("two", 2, 1), row("one", 1, 1),
                        row("old", 1, 7), row("future", 1, 4, "2025-01-01T00:00:01Z"),
                        row("undated", 1, 2, nil), row("invalid", 1, 3, "2024-02-30"),
                        row("bonus", 0, 10), row("zero", 1, 0), row("part", nil, 1),
                        row("late", 4, 1), row("blank", 2, 2, "")]
        let first = try plan(shuffled)
        precondition(first?.ids == ["one", "old", "two", anchor.id])
        precondition(first?.hasGaps == true)
        let reverse = try plan(shuffled.reversed())
        precondition(first == reverse)
        let contiguous = try plan([shuffled[3], shuffled[2]], through: shuffled[2])
        precondition(contiguous?.hasGaps == false)
        let ambiguous = [row("dup", 1, 1), row("dup", 8, 4), row("x", 1, 2), row("x", nil, nil),
                         row("a", 1, 3), row("b", 1, 3), row("show", 1, 4), row(" ", 1, 5),
                         row("show:1:2", 1, 6), row("show:1:7:part:2", 1, 7),
                         row("tmdb:tv:7:2:4", 1, 8), row("ordinary", 1, 9), anchor]
        let resolved = try plan(ambiguous)
        precondition(resolved?.ids == ["ordinary", anchor.id])
        for invalid in [[], [row("other", 3, 2)], [row(anchor.id, 2, 1)], [anchor, anchor],
                        [anchor, row("other", 3, 2)], [anchor, row(anchor.id, nil, 7)],
                        [row(anchor.id, 3, 2, nil)], [row(anchor.id, 3, 2, "2040-01-01")]] {
            let invalidPlan = try plan(invalid)
            precondition(invalidPlan == nil)
        }
        let rows = (1...12).map { (n: Int) in row("e\(n)", 1, n) } + [anchor]
        let history: VortxJSON = .object([
            "watchedVideoIdsByTitle": .object(["show": .array([.string("e1")]), "other": .array([.string("e2")])]),
            "watchedTitles": .object(["e3": .integer(1)]),
            "resumeById": .object(["e4": .object(["offsetMs": .integer(20)]), "e5": .null]),
            "continueWatching": .array([.object(["metaId": .string("show"), "videoId": .string("e6")])]),
            "history": .array([.object(["metaId": .string("other"), "videoId": .string("e7")])])
        ])
        let library: VortxJSON = .object([
            "watchLog": .object(["e8": .object(["reset_at": .unsigned(100)]),
                                 "e9": .object(["removed_at": .unsigned(101)]),
                                 "e10": .object(["resume_at": .unsigned(100)])]),
            "watchContexts": .object(["e11": .object(["metaId": .string("another")])])
        ])
        let filtered = try plan(rows, playback: history, library: library)
        precondition(filtered?.ids == ["e12", anchor.id] && filtered?.preserved == 11)
        let changed = try plan(rows, playback: history)
        precondition(changed != filtered)
        let already = try plan([anchor], library: .object(["watchLog": .object([anchor.id: .object(["reset_at": .unsigned(99)])])]))
        precondition(already?.ids.isEmpty == true)
        let missing = try plan(rows, playback: .object([:]))
        precondition(missing == nil)
        let sparse = row("distant", Int.max, Int.max)
        let gap = try plan([sparse, row("begin", 1, 1)], through: sparse)
        precondition(gap?.hasGaps == true && gap?.ids == ["begin", "distant"])
        let large = (1...4000).map { (n: Int) in row("v\(n)", 1, n) }
        let bulk = try plan(large.reversed(), through: large[3999])
        precondition(bulk?.ids == large.map(\.id))
        let raw: VortxJSON = .object(["id": .string(anchor.id), "season": .integer(3),
                                      "episode": .integer(2), "released": .string(anchor.released!)])
        precondition(EpisodeWatchPrefix.matches([anchor], inventory: [raw]))
        precondition(!EpisodeWatchPrefix.matches([anchor], inventory: []))
        precondition(!EpisodeWatchPrefix.matches([row(anchor.id, 3, 1)], inventory: [raw]))
        precondition(!EpisodeWatchPrefix.matches([row(anchor.id, 3, 2, "2099-01-01")], inventory: [raw]))
        var titlePoint: VortxJSON = empty
        if case .object(var state) = empty {
            state["resumeById"] = .object(["show": .object(["offsetMs": .integer(150)])])
            titlePoint = .object(state)
        }
        let titleResume = try plan(rows, playback: titlePoint)
        let titleReset = try plan(rows, library: .object(["watchLog": .object(["show": .object(["reset_at": .integer(82)])])]))
        let titleRemoved = try plan(rows, library: .object(["watchLog": .object(["show": .object(["removed_at": .integer(40)])])]))
        let related = try plan([anchor], library: .object(["watchContexts": .object([
            "other": .object(["metaId": .string("another"), "videoId": .string(anchor.id)])
        ])]))
        var violations: [String] = []
        for (label, result) in [("title resume", titleResume), ("title reset", titleReset),
                                ("title removal", titleRemoved), ("linked context", related)] {
            if result?.ids.isEmpty == false { violations.append(label) }
        }
        if !violations.isEmpty {
            print("FAIL preserved decisions:", violations)
            exit(1)
        }
        let linkedRows = [row("incoming", 1, 1), anchor, row("outgoing", 9, 1)]
        let sharedUnit: VortxJSON = .object(["resumeVault": .object([
            "aliases": .object(["incoming": .string("unit"), "outgoing": .string("unit")])
        ])])
        let unique = try plan(linkedRows, library: sharedUnit)
        guard unique?.ids == [anchor.id] && unique?.hasGaps == true else {
            print("FAIL duplicate alias outside prefix")
            exit(1)
        }
        func provider(_ name: String, state: String = "Ready", video: VortxJSON, title: String = "show") -> VortxJSON {
            .object(["request": .object(["base": .string(name), "path": .object([
                "id": .string(title), "resource": .string("meta"), "type": .string("series")])]),
                "content": .object(["type": .string(state), "content": .object([
                    "id": .string("show"), "type": .string("series"), "videos": .array([video])])])])
        }
        let blocked: VortxJSON = .object(["id": .string(anchor.id), "isScheduled": .bool(true)])
        let slow = provider("second", video: blocked)
        let preferred = provider("first", video: raw)
        precondition(EpisodeWatchPrefix.inventory([preferred, slow], title: "show", provider: "second") == [blocked])
        precondition(EpisodeWatchPrefix.inventory([preferred, slow], title: "show", provider: "first") == [raw])
        for rows in [[preferred, preferred], [slow], [provider("first", state: "Loading", video: raw)],
                     [provider("first", video: raw, title: "other")]] {
            precondition(EpisodeWatchPrefix.inventory(rows, title: "show", provider: "first") == nil)
        }
        let allowed = try JSONDecoder().decode(CoreVideo.self, from: Data(#"{"id":"one","seriesId":"show","isLive":false}"#.utf8))
        precondition(allowed.labelScope.allows("show") && !allowed.labelScope.allows("other"))
        let live = row("live", 1, 1)
        guard case .object(let fields) = metadata(live) else { preconditionFailure() }
        for flag: [String: VortxJSON] in [["live": .bool(true)], ["isLive": .bool(true)],
            ["behaviorHints": .object(["hasScheduledVideos": .bool(true)])],
            ["hasScheduledVideos": .bool(true)], ["behaviorHints": .object(["isLive": .bool(true)])],
            ["type": .string("movie")], ["type": .string("trailer")], ["metaId": .string("elsewhere")],
            ["seriesId": .string("other")], ["isSpecial": .bool(true)], ["isScheduled": .bool(true)],
            ["scheduled": .bool(true)], ["behaviorHints": .object(["scheduled": .bool(true)])],
            ["behaviorHints": .object(["isScheduled": .bool(true)])], ["isReleased": .bool(false)],
            ["isTrailer": .bool(true)], ["parentId": .string("another")], ["videoId": .string("conflict")]] {
            let rawLive = VortxJSON.object(fields.merging(flag) { _, right in right })
            let parsed = try JSONDecoder().decode(CoreVideo.self, from: JSONEncoder().encode(rawLive))
            precondition(!parsed.labelScope.allows("show"))
            let limited = try EpisodeWatchPrefix.review(title: "show", through: anchor, videos: [anchor, live],
                inventory: [raw, rawLive], playback: empty, library: .object([:]), now: now)
            guard limited?.ids == [anchor.id] && limited?.hasGaps == true else {
                print("FAIL ineligible raw episode metadata", flag)
                exit(1)
            }
            let denied = try EpisodeWatchPrefix.review(title: "show", through: live, videos: [live],
                inventory: [rawLive], playback: empty, library: .object([:]), now: now)
            precondition(denied == nil)
        }
        let addressed = [row("tt9:1:1", 1, 1), row("tt9:1:2", 1, 2), row("tt9:1:3", 1, 3),
                         row("opaque", 1, 4), row("tt9:1:5", 1, 5), row("tt9:1:6", 1, 6)]
        let aliases: VortxJSON = .object([
            "resumeVault": .object(["aliases": .object(["tt9": .string("tmdb:tv:44"), "opaque": .string("alias")]),
                "entries": .object(["tmdb:44:1:3": .object(["offsetMs": .unsigned(300)])])]),
            "watchLog": .object(["tmdb:series:44:1:2": .object(["removed_at": .integer(32)]),
                                 "alias": .object(["reset_at": .integer(100)])])])
        guard case .object(var state) = empty else { preconditionFailure() }
        state["resumeById"] = .object(["imdb:tt9:1:1": .object(["offsetMs": .integer(99)])])
        state["watchedVideoIdsByTitle"] = .object(["show": .array([.string("tmdb:show:44:1:5")])])
        let protected = try EpisodeWatchPrefix.review(title: "tt9", through: addressed.last!, videos: addressed,
            inventory: addressed.map(metadata), playback: .object(state), library: aliases, now: now)
        guard protected?.ids == ["tt9:1:6"] else {
            print("FAIL comparison-only alias protection", protected?.ids ?? [])
            exit(1)
        }
        for id in ["https://example.invalid/episode", "file:///synthetic", "magnet:synthetic",
                   "data:synthetic", "null", "undefined", "opaque-part2", "part1", "slice.pt-3", "show:1:1:part:2"] {
            let unsafe = row(id, 1, 1)
            let limited = try plan([unsafe, anchor])
            let invalidTitle = try EpisodeWatchPrefix.review(title: id, through: anchor, videos: [anchor],
                inventory: [raw], playback: empty, library: .object([:]), now: now)
            guard limited?.ids == [anchor.id], invalidTitle == nil else {
                print("FAIL placeholder, address or part admitted")
                exit(1)
            }
        }
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try EpisodeWatchPrefix.review(title: "show", through: anchor, videos: shuffled,
                                               inventory: shuffled.map(metadata), playback: empty, library: .object([:]), now: now)
        }
        do { try await task.value; preconditionFailure("Cancelled review should fail") }
        catch is CancellationError {}
        print("PASS prefix review: complete inventory, chronology, eligibility, gaps, stale/duplicate IDs, existing decisions, 4000 rows and cancellation")
    }
}

import Foundation

extension CoreStream {
    var playableURL: URL? { url.flatMap(URL.init(string:)) }
    var isYouTubeTrailer: Bool { url == nil && infoHash == nil && ytId != nil }
}
struct RankingAudioSnapshot { let audioLanguages: [String] }
enum TrackPreferences {
    @TaskLocal static var audioLanguagesOverride: [String]?
    static var current: RankingAudioSnapshot { .init(audioLanguages: audioLanguagesOverride ?? []) }
}
enum ProfileStore {
    static func activeIsKids() -> Bool { false }
}

@main enum SourceShortlistTests {
    typealias List = SourceShortlist
    typealias Tier = List.Tier
    typealias Policy = SourceQuickFilterPolicy
    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        guard value() else { print("FAIL", message); exit(1) }
        print("PASS", message)
    }
    static func stream(_ name: String, _ url: String? = "https://video.example/film.mkv",
                       size: Int64? = nil, file: String? = nil, extra: [String: Any] = [:]) -> CoreStream {
        var record = extra
        record["name"] = name
        record["url"] = url
        var hints = [String: Any]()
        hints["videoSize"] = size
        hints["filename"] = file
        record["behaviorHints"] = hints
        return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: record))
    }
    static func groups(_ rows: [CoreStream], second: [CoreStream] = []) -> [Policy.Group] {
        var sources = [CoreStreamSourceGroup(id: "https://one.example/secret", addon: "Example", streams: rows)]
        if !second.isEmpty { sources.append(.init(id: "https://two.example/secret", addon: "Example", streams: second)) }
        return Policy.Index(groups: sources, includeReportedTags: false, reportedTags: { _ in [] }).groups
    }

    static func main() async throws {
        let first = stream("Film 2026 1080p English HEVC", size: 6_000_000_000, file: "Film.1080p.mkv")
        let cheap = stream("Film 2026 1080p English HEVC", "https://video.example/other.mkv",
                           size: 2_000_000_000, file: "Film.1080p.mkv")
        let high = stream("Film 2026 2160p HDR10 English HEVC", size: 9_000_000_000)
        let low = stream("Film 2026 720p English")
        let hd = Tier(height: 1080), uhd = Tier(height: 2160)
        let fallback = Tier(height: 1080, requirement: .hevc)
        var preferences = List.Preferences()
        check(preferences.tiers.isEmpty, "assistance is off initially")
        preferences.append(uhd)
        preferences.append(uhd)
        preferences.append(hd)
        preferences.append(fallback)
        preferences.append(Tier(height: 720))
        check(preferences.tiers == [uhd, hd, fallback], "three distinct priorities, including same-height format preferences")
        preferences.moveUp(1)
        check(preferences.tiers == [hd, uhd, fallback], "priority can be deliberately reordered")
        let visit = SourceBadgeVisit(viewer: .init(profile: UUID().uuidString, prefix: "owner.", epoch: 5), selection: 2)
        let other = SourceBadgeVisit(viewer: .init(profile: visit.viewer.profile, prefix: "owner.", epoch: 5), selection: 3)
        let profile = SourceBadgeVisit(viewer: .init(profile: UUID().uuidString, prefix: "owner.", epoch: 5), selection: 3)
        let account = SourceBadgeVisit(viewer: .init(profile: visit.viewer.profile, prefix: "second.", epoch: 6), selection: 2)
        let suite = "shortlist-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        check(!preferences.save(for: visit, current: other, defaults: defaults), "old visit cannot write after a switch back")
        check(preferences.save(for: visit, current: visit, defaults: defaults), "save the active profile settings")
        check(List.Preferences.read(visit, defaults: defaults) == preferences &&
              List.Preferences.read(account, defaults: defaults) == .init() &&
              List.Preferences.read(profile, defaults: defaults) == .init(), "no cross-account or profile carry")
        defaults.set(Data(#"{"tiers":[{"height":17,"requirement":"any"}],"format":"compact","leastData":false}"#.utf8),
                     forKey: List.Preferences.key(visit))
        check(List.Preferences.read(visit, defaults: defaults) == .init(), "invalid saved tier fails closed")
        check(List.stage(preferences, available: [hd], settled: false, expired: false) == .matches(hd),
              "an arriving first tier is visible immediately")
        preferences.moveUp(1)
        check(List.stage(preferences, available: [hd], settled: false, expired: false) == .waiting &&
              List.stage(preferences, available: [hd], settled: false, expired: true) == .offerFallback(hd) &&
              List.stage(preferences, available: [hd], settled: true, expired: false) == .offerFallback(hd) &&
              List.stage(preferences, available: [], settled: true, expired: false) == .missing &&
              List.wait == .seconds(5), "wait is bounded and completion offers a fallback without selecting it")
        let chosen = groups([first, cheap, low, high], second: [cheap])
        var basis = List.Basis(best: first, bestGroup: chosen[0].id, duration: 7_200, audio: ["en"])
        let projection = List.project(chosen, basis: basis)!
        check(Set(projection.offers.map(\.addon)).count == 2 &&
              projection.offers.allSatisfy { !$0.addon.contains("secret") && !$0.addon.contains("://") },
              "identically named add-ons are distinguishable without exposing installation URLs")
        check(projection.heights == [2160, 1080] && projection.choices.contains(fallback),
              "only admitted heights and positive badge facts at or above the winner")
        check(projection.rows(hd, leastData: false).map(\.id) ==
                [chosen[0].rows[0].id, chosen[0].rows[1].id, chosen[1].rows[0].id],
              "normal winner, add-on and stable occurrences lead")
        check(projection.rows(hd, leastData: true).first?.id == chosen[0].rows[0].id,
              "cheaper rows cannot displace the chosen release")
        basis.best = low
        let ordered = List.project(chosen, basis: basis)!
        let small = ordered.rows(hd, leastData: true)[0]
        check(small.id == chosen[0].rows[1].id && small.hourlyGB == 1, "smaller files sort within an equivalent tier and add-on")
        check(small.detail(.compact) != small.detail(.full) && !small.detail(.full).contains("secret"),
              "live compact format uses the same safe row facts")
        check(List.current(small, in: chosen)?.groupID == chosen[0].id &&
              List.current(small, in: Array(chosen.dropFirst())) == nil &&
              List.current(small, in: [chosen[0], chosen[0]]) == nil, "no provider substitution after removal or ambiguity")
        basis.manualOnly = [chosen[0].id]
        check(List.project(chosen, basis: basis)?.offers.map(\.id) == [chosen[1].rows[0].id],
              "manual-only rows remain outside assisted selection")
        basis.manualOnly = []
        basis.filter = chosen[1].id
        check(List.project(chosen, basis: basis)?.offers.map(\.id) == [chosen[1].rows[0].id],
              "respect the exact add-on filter even for identical names")
        basis.filter = nil
        basis.explicitAudio = true
        let bad = [
            stream("Film English"), stream("Film 1080p French"), stream("Film 1080p Subs English"),
            stream("Film 1080p English CAM"), stream("Film 1080p English Uncached"),
            stream("Film 1080p English", "http://127.0.0.1/source"),
            stream("Film 1080p English", "https://user:key@video.example/film.mkv"),
            stream("Film 1080p English", "file:///film.mkv"),
            stream("Film 1080p English", nil, extra: ["ytId": "123"]),
            stream("Film 1080p English ⚡", nil, extra: ["infoHash": String(repeating: "a", count: 40), "fileIdx": 1]),
            stream("Film 1080p English", extra: ["infoHash": String(repeating: "b", count: 40)]),
            stream("Film 1080p English", nil, extra: ["nzbUrl": "https://index.example/file.nzb"]),
            stream("Film 2160p English", file: "Film.720p.mkv"),
            stream("Film 2160p 720p English"), stream("Film 1080p English", extra: ["externalUrl": "https://else.example/"])
        ]
        for (i, row) in bad.enumerated() {
            check(List.project(groups([row]), basis: basis)?.offers.isEmpty == true, "reject unsafe or conflicting input \(i)")
        }
        for path in ["file.torrent", "movie.zip", "descriptor.nzb", "download", "a.mkv.exe", "Film.S01E02.mkv"] {
            let file = stream("Film 1080p English", "https://media.example/" + path)
            check(List.project(groups([file]), basis: basis)?.offers.isEmpty == true,
                  "no descriptor, archive, extensionless endpoint or episode-as-movie \(path)")
        }
        for name in ["Season Pack", "Complete Series", "Multi Cut", "2 files", "S01E01-E04", "Part 1 of 2"] {
            let file = stream("Film 1080p English " + name, size: 6_000_000_000)
            check(List.project(groups([file]), basis: basis)?.offers.first?.hourlyGB == nil,
                  "no data estimate for ambiguous file \(name)")
        }
        basis.episode = (2, 3)
        let ep = stream("Series S02E03 1080p English", size: 3_000_000_000)
        let wrong = stream("Series S02E03 1080p English", file: "Series.S02E04.mkv")
        check(List.project(groups([ep, wrong]), basis: basis)?.offers.map(\.row.stream) == [ep],
              "an explicit conflicting episode vetoes the full row")
        basis.episode = nil
        let grade = basis.best
        basis.best = stream("Film 1080p English Remux")
        check(List.project(groups([first, cheap, high]), basis: basis)?.offers.allSatisfy { $0.height > 1080 } == true,
              "same-height offer cannot drop a protected release grade")
        basis.best = grade
        check(List.project(groups([stream("Film 1080p English", "https://video.example/Film.480p.mkv")]), basis: basis)?.offers.isEmpty == true,
              "decoded leaf can veto a conflicting advertised height")
        let marked = "Movie 1080p HEVC HDR10 English"
        for tag in ["AV1.SDR", "AV1", "H.264", "HEVC.SDR", "CAM", "WORKPRINT"] {
            let name = "Movie.1080p.\(tag).mkv"
            let rows = [stream(marked, file: name), stream(marked, "https://video.example/" + name)]
            check(List.project(groups(rows), basis: basis)?.offers.isEmpty == true,
                  "file and URL contradictions both veto \(tag)")
        }
        let link = "https://video.example/AV1.SDR/Movie.1080p.x265.HDR10.cached.mkv?note=CAM"
        let matched = List.project(groups([stream(marked, link)]), basis: basis)
        check(matched?.choices.contains(fallback) == true, "matching leaf ignores parent and query")
        let bare = List.project(groups([stream("Movie 1080p English", link)]), basis: basis)
        check(bare?.choices == [hd], "leaf cannot supply a format or cache badge")
        for name in ["CD1", "Part 2", "S01-S04", "3 cuts", "Disc.2", "S01"] {
            let file = stream("Film 1080p English " + name, size: 6_000_000_000)
            check(List.project(groups([file]), basis: basis)?.offers.first?.hourlyGB == nil, "reject split or multi-edition \(name)")
        }
        let tiny = stream("Film 2160p English", size: 200_000_000)
        let conflict = stream("Film 1080p English 5 GB", size: 200_000_000)
        let episodeSize = stream("Film 2160p English", size: 700 * 1_048_576)
        let movieSize = stream("Film 2160p English", size: 1800 * 1_048_576)
        let measured = groups([tiny, conflict, episodeSize, movieSize])
        check(List.project(measured, basis: basis)?.offers.map(\.row.stream) == [movieSize],
              "positive byte counts independently enforce feature quality even when a text size disagrees")
        basis.episode = (1, 1)
        check(List.project(measured, basis: basis)?.offers.map(\.row.stream) == [conflict, episodeSize, movieSize],
              "the exact episode uses the established lower episode floor")
        basis.episode = nil
        let packed = stream("Film 1080p English 5 GB", "https://video.example/list.m3u8",
                            size: 5_000_000_000, file: "Film.mkv")
        let loose = stream("Film 1080p English 5 GB")
        let summary = List.project(groups([packed, loose]), basis: basis)!
        check(summary.offers.count == 2 && summary.offers.allSatisfy { $0.hourlyGB == nil },
              "no estimate for adaptive playback or rounded prose sizes")
        check(List.rate(bytes: -1, seconds: 60) == nil && List.rate(bytes: 123, seconds: .infinity) == nil &&
              List.rate(bytes: 1_000_000_000, seconds: 0) == nil && List.rate(bytes: .max, seconds: 60) == nil,
              "reject invalid or overflowing measurements")
        check(List.duration(milliseconds: 3_600_000, movieRuntime: nil, episode: true, exactVideo: false) == nil &&
              List.duration(milliseconds: nil, movieRuntime: "90 min", episode: true, exactVideo: true) == nil &&
              List.duration(milliseconds: nil, movieRuntime: "1h 30m", episode: false, exactVideo: true) == 5400 &&
              List.duration(milliseconds: nil, movieRuntime: "90", episode: false, exactVideo: true) == nil &&
              List.duration(milliseconds: nil, movieRuntime: "90 min 30 min", episode: false, exactVideo: true) == nil,
              "duration has units, belongs to the movie or exact episode, and is unambiguous")
        let jelly = try JSONDecoder().decode([MediaStream].self, from: Data(#"[{"Type":"Audio","IsExternal":false,"Language":"eng"},{"Type":"Subtitle","IsExternal":true,"Language":"fra"},{"Type":"Subtitle","Language":"spa"},{"Type":"Subtitle","Language":"jpn","IsExternal":false},{"Type":"Audio","Language":15,"IsExternal":false}]"#.utf8))
        let plex = try JSONDecoder().decode([Track].self, from: Data(#"[{"streamType":2,"index":2,"languageCode":"deu"},{"streamType":3,"key":"sidecar","index":1,"languageCode":"por"},{"streamType":3,"languageCode":"spa"},{"streamType":3,"index":3,"languageCode":"eng"}]"#.utf8))
        let a = ServerEmbeddedTracks(jelly.compactMap(\.embedded))
        let b = ServerEmbeddedTracks(plex.compactMap(\.embedded))
        check(a.audio == ["eng"] && a.captions == ["jpn"] && b.audio == ["deu"] && b.captions == ["eng"],
              "only positively embedded, structured tracks survive provider decoding")
        let indexURL = "https://index.example/file.nzb"
        let cached = stream("Film 1080p English", nil, extra: ["nzbUrl": indexURL])
        var proves = basis
        proves.cachedUsenet = [indexURL]
        check(List.project(groups([cached]), basis: proves)?.offers.first?.requirements.contains(.cached) == true,
              "a single corroborated Usenet release can be requested")
        proves.blocked = { _ in true }
        check(List.project(groups([cached]), basis: proves)?.offers.isEmpty == true, "blocked indexers stay blocked")
        let serverID = UUID()
        var server = stream("Film 1080p HEVC", "vortx-media://x/y", size: 6_000_000_000,
                            extra: ["vortxProvider": UUID().uuidString])
        server.mediaServerSelectionID = serverID
        server.mediaServerPlaybackURL = URL(string: "https://video.example/Film.mkv")
        check(List.project(groups([server]), basis: basis)?.offers.isEmpty == true,
              "an uncorroborated server identifier never suffices")
        basis.servers[serverID] = .init(height: 1080, bytes: 6_000_000_000, seconds: 3600, tracks: a)
        let verified = List.project(groups([server]), basis: basis)?.offers.first
        check(verified?.audio == ["en"] && verified?.captions == ["ja"] && verified?.hourlyGB == 6 &&
              verified?.requirements.contains(.captions) == true, "confirmed original has its own duration and embedded languages")
        basis.servers[serverID] = .init(height: 1080, bytes: 6_000_000_000, seconds: nil, tracks: a)
        let unmeasured = List.project(groups([server]), basis: basis)?.offers.first
        check(unmeasured?.captions == ["ja"] && unmeasured?.hourlyGB == nil,
              "missing edition duration suppresses the rate without hiding verified tracks")
        basis.servers[serverID] = .init(height: 1080, bytes: 6_000_000_000, seconds: 3600, tracks: b)
        check(List.project(groups([server]), basis: basis)?.offers.isEmpty == true,
              "embedded tracks veto an incompatible session language")
        let (events, progress) = AsyncStream.makeStream(of: Int.self)
        let large = groups(Array(repeating: first, count: 130))
        let last = List.project(large, basis: basis) { batch in
            if !batch.complete { progress.yield(batch.offers.count) }
        }
        progress.finish()
        var batches = [Int]()
        for await count in events { batches.append(count) }
        check(last?.complete == true && last?.offers.count == 130 && batches.first == 1 &&
              batches.count < 6 && batches == batches.sorted(), "first match is immediate, intermediate work is bounded")
        let cancelled = Task.detached { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return List.project(chosen, basis: basis) == nil
        }
        let stopped = await cancelled.value; check(stopped, "cancelled scans cannot publish")
    }
}

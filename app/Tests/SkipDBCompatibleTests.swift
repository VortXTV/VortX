import Foundation
import os

// Test-only substitutions keep the complete provider composition offline and its real disk cache isolated.
// Capture even explicitly public interpolations so the tests can check the actual values.
struct Logger {
    static let messages = OSAllocatedUnfairLock(initialState: [String]())
    enum Privacy { case `public` }
    init(subsystem: String, category: String) {}
    func info(_ message: String) { Self.messages.withLock { $0.append(message) } }
}

extension DefaultStringInterpolation {
    mutating func appendInterpolation<T>(_ value: T, privacy: Logger.Privacy) {
        appendInterpolation(value)
    }
}

struct FileManager {
    static let `default` = FileManager()
    func urls(for directory: Foundation.FileManager.SearchPathDirectory,
              in domain: Foundation.FileManager.SearchPathDomainMask) -> [URL] {
        precondition(directory == .cachesDirectory && domain == .userDomainMask)
        return [URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)]
    }
}

enum ApiKeys {
    static let mirror = OSAllocatedUnfairLock<String?>(initialState: nil)
    static func customSkipURL() -> String? { mirror.withLock { $0 } }
    static func skipDBKey() -> String? { nil }
    static func customSkipKey() -> String? { nil }
}

enum VortXEdgeAuth {
    static func sign(_ request: inout URLRequest) {}
}

actor URLSession {
    static let shared = URLSession()
    var directRequests: [URL] = []
    var freshReads = Set<String>()
    var reads: [URL] = []
    var mappings: String?
    func prepareAnime(_ value: String?) {
        mappings = value
        reads = []
    }
    var status = 200
    var body = ""
    var proxy: String?

    func prepare(_ body: String, status: Int, proxy: String?) {
        self.body = body
        self.status = status
        self.proxy = proxy
        directRequests = []
    }

    struct Failure: Error, CustomStringConvertible {
        let description = "private-transport-marker"
    }

    private var pendingEdit: String?
    func editDuringRead(_ key: String) { pendingEdit = key }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        reads.append(url)
        if request.cachePolicy == .reloadIgnoringLocalCacheData, let host = url.host {
            freshReads.insert(host)
        }
        let payload: String
        let code: Int
        if url.path.hasSuffix("/api/segments") {
            directRequests.append(url)
            if let pendingEdit {
                self.pendingEdit = nil
                await SkipTimestampStore.shared.invalidate(for: pendingEdit)
            }
            payload = body
            code = status
        } else if url.host == "api.theintrodb.org", let mappings {
            payload = mappings
            code = 200
        } else if url.host == "kitsu.io", let mappings {
            payload = mappings
            code = 200
        } else if url.host == "api.aniskip.com" {
            payload = mappings == nil ? "private-response-marker" :
                #"{"found":true,"results":[{"skipType":"op","interval":{"startTime":15,"endTime":105}}]}"#
            code = 200
        } else if url.path == "/skip", let proxy {
            payload = proxy
            code = 200
        } else {
            throw Failure()
        }
        if code == 0 { throw Failure() }
        return (Data(payload.utf8), HTTPURLResponse(url: url, statusCode: code,
                                                   httpVersion: nil, headerFields: nil)!)
    }
}

@main @MainActor
enum SkipDBCompatibleTests {
    static var checks = 0
    static var failures = 0

    static func expect(_ pass: Bool, _ name: String) {
        checks += 1
        if !pass {
            failures += 1
            print("FAIL \(name)")
        }
    }

    static func read(_ body: String, _ seconds: Double, season: Int? = 1, episode: Int? = 2,
                     custom: String? = nil, status: Int = 200, proxy: String? = nil,
                     requests: Int = 1) async -> [SegmentCandidate] {
        ApiKeys.mirror.withLock { $0 = custom }
        UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(
            [SkipTimestampService.providerKey: custom == nil ? "skipdb" : "theintrodb"],
            forName: UserDefaults.argumentDomain)
        await URLSession.shared.prepare(body, status: status, proxy: proxy)
        let rows = await SkipTimestampService.candidates(imdbId: "tt1234567", season: season,
                                                        episode: episode, durationSeconds: seconds)
        let urls = await URLSession.shared.directRequests
        expect(urls.count == requests, "direct requests at \(seconds), expected \(requests)")
        if let url = urls.first {
            let sent = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let duration = sent.first { $0.name == "duration" }?.value
            let whole = Int32(exactly: seconds.rounded(.towardZero))
            expect(duration == (seconds > 0 ? whole.map(String.init) : nil), "duration query at \(seconds)")
        }
        return rows
    }

    static func mountedOwners() {
        typealias Owner = SkipLookupRequestOwner<Int>
        func owner(_ title: String, _ video: String, _ season: Int?, _ number: Int?,
                   type: String = "series", saved: Bool = false, source: Int = 1, token: Int = 7) -> Owner? {
            Owner(libraryId: title, videoId: video, type: type, saved: saved, season: season, episode: number,
                  durationSeconds: 1440, sourceGeneration: source, loadToken: token)
        }
        let first = owner("kitsu:720", "kitsu:720:1:2", 1, 2)
        expect(first?.metaId == "kitsu:720" && first?.episode == 2, "current episode")
        expect(owner("kitsu:720:1:2", "kitsu:720:1:2", 1, 2)?.metaId == "kitsu:720", "strip proven qualifier")
        expect(owner("kitsu:720", "kitsu:720:2", nil, 2, saved: true)?.season == nil &&
               owner("kitsu:720", "kitsu:720:2", nil, 2, saved: true)?.episode == 2, "anime can omit season")
        expect(owner("mal:42", "mal:42:1:2", 1, 2, saved: true)?.metaId == "mal:42", "saved anime episode")
        expect(owner("tmdb:101", "tmdb:101", nil, nil, type: "movie")?.metaId == "tmdb:101", "TMDb movie")
        expect(owner("tmdb:movie:101", "tmdb:movie:101", nil, nil, type: "movie")?.metaId == "tmdb:101",
               "typed TMDb film retains its domain")
        expect(owner("tmdb:tv:101", "tmdb:101:3:4", 3, 4)?.metaId == "tmdb:101", "typed TMDb series")
        expect(owner("tvdb:702", "tvdb:702:0:3", 0, 3)?.season == 0, "TVDb numbered special")
        expect(owner("tt1234567", "local-video", 1, 2) != nil, "catalogue episode with an opaque video ID")
        for bad in [
            owner("mal:42", "mal:42:2:2", 2, 2), owner("kitsu:720", "kitsu:720:0:2", 0, 2),
            owner("mal:42", "opaque", nil, 2),
            owner("mal:42", "mal:42:1:2", 1, nil), owner("kitsu:720", "kitsu:720:1:2", 1, 3),
            owner("kitsu:720", "kitsu:720:1:3", 2, 3), owner("kitsu:720", "kitsu:721:1:2", 1, 2),
            owner("mal:42", "opaque", 1, 2, saved: true), owner("anilist:42", "anilist:42:1:2", 1, 2),
            owner("tvdb:702", "tvdb:702", nil, nil), owner("tt1234567", "tt1234567", nil, nil),
            owner("tvdb:702", "tvdb:702:0:3", nil, 3), owner("tvdb:702", "tvdb:702:0:0", 0, nil),
            owner("tmdb:tv:101", "tmdb:tv:101", nil, nil, type: "movie"),
            owner("tmdb:movie:101", "tmdb:101:3:4", 3, 4),
            owner("tmdb:10000001", "tmdb:10000001", nil, nil, type: "movie"),
            owner("tvdb:100000001", "tvdb:100000001:1:2", 1, 2),
            owner("tmdb:101", "tmdb:101:1:2", nil, nil, type: "movie"),
            owner("tmdb:101", "tmdb:101", nil, nil, type: "tv")
        ] { expect(bad == nil, "decline unverified title and episode") }
        let otherVideo = owner("kitsu:720", "another-video", 1, 2)
        expect(otherVideo != nil && first?.canPublish(current: otherVideo, isCancelled: false) == false,
               "distinct video id with identical display coordinates retires the first reply")
        for changed in [
            owner("kitsu:720", "kitsu:720:1:3", 1, 3),
            owner("kitsu:720", "kitsu:720:1:2", 1, 2, source: 2),
            owner("kitsu:720", "kitsu:720:1:2", 1, 2, token: 8)
        ] { expect(first?.canPublish(current: changed, isCancelled: false) == false, "discard late reply") }
    }

    static func catalogueRequests() async {
        let film = #"{"tvdb_id":702,"type":"movie","intro":[{"start_ms":0,"end_ms":12000}]}"#
        let special = #"{"tvdb_id":702,"type":"tv","credits":[{"start_ms":1340000,"end_ms":1380000}],"post_credit":[{"start_ms":1380000,"end_ms":1440000}]}"#
        for (id, season, episode, payload, expected) in [
            ("tmdb:101", nil, nil, film, "tmdb_id=101&duration_ms=1440000"),
            ("tvdb:702", 0, 3, special, "tvdb_id=702&season=0&episode=3&duration_ms=1440000")
        ] as [(String, Int?, Int?, String, String)] {
            await URLSession.shared.prepareAnime(payload)
            UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            UserDefaults.standard.setVolatileDomain([SkipTimestampService.providerKey: "both"],
                                                    forName: UserDefaults.argumentDomain)
            let segments = await SkipTimestampService.candidates(imdbId: id, season: season, episode: episode,
                                                                  durationSeconds: 1440)
            let reads = await URLSession.shared.reads
            expect(reads.map(\.absoluteString) == ["https://api.theintrodb.org/v4/media?" + expected],
                   "non-IMDb title stays with the chosen v4 provider")
            expect(segments.count == (season == nil ? 1 : 2) && segments.first?.end == (season == nil ? 12 : 1380),
                   "the post-credit scene stays outside the supplied credits boundary")
        }
        UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain([SkipTimestampService.providerKey: "skipdb"],
                                                forName: UserDefaults.argumentDomain)
        await URLSession.shared.prepareAnime(film)
        _ = await SkipTimestampService.candidates(imdbId: "tmdb:101", season: nil, episode: nil, durationSeconds: 1499)
        expect(await URLSession.shared.reads.isEmpty, "do not switch providers to resolve an unsupported key")
        await URLSession.shared.prepareAnime(nil)
    }

    static func mountedAnime() async {
        for id in ["anidb:3", "anilist:33", "mal:", "mal:0", "mal:-1", "mal:+1", "mal:2147483648",
                   "kitsu:..", "kitsu:٣", "kitsu:0", "kitsu:1?ep=2", "kitsu:1:", "mal:1:bogus"] {
            expect(!SkipTimestampService.supports(metaId: id), "unmapped or malformed id \(id)")
        }
        let mapping = #"{"attributes":{"externalSite":"myanimelist/anime","externalId":"42"}}"#
        func readEpisode(_ id: String, _ episode: Int?, _ rows: String) async -> ([SegmentCandidate], [URL]) {
            await URLSession.shared.prepareAnime("{\"data\":[\(rows)]}")
            let spans = await SkipTimestampService.candidates(imdbId: id, season: 1, episode: episode,
                                                              durationSeconds: 1440)
            return (spans, await URLSession.shared.reads)
        }
        let direct = await readEpisode("mal:42", 2, "")
        expect(direct.1.map(\.path) == ["/v2/skip-times/42/2"], "direct MAL, no mapping or unrelated requests")
        let kitsu = await readEpisode("kitsu:720:1:2", 2, mapping)
        expect(kitsu.1.map(\.path) == ["/api/edge/anime/720/mappings", "/v2/skip-times/42/2"],
               "mapping is for the title, timestamps for this episode")
        expect(kitsu.0 == direct.0 && direct.0.first?.end == 105, "same opening after mapping")
        for season in [0, 2] {
            await URLSession.shared.prepareAnime("{\"data\":[\(mapping)]}")
            let spans = await SkipTimestampService.candidates(imdbId: "kitsu:720", season: season, episode: 2,
                                                              durationSeconds: 1440)
            let reads = await URLSession.shared.reads
            expect(spans.isEmpty && reads.isEmpty, "season-local numbering must not reuse the first opening")
        }
        let other = mapping.replacingOccurrences(of: "42", with: "84")
        for bad in ["", mapping + "," + other, mapping.replacingOccurrences(of: "42", with: "-42"),
                    mapping.replacingOccurrences(of: "42", with: "0"),
                    mapping.replacingOccurrences(of: #""42""#, with: "42"),
                    mapping.replacingOccurrences(of: "myanimelist/anime", with: "myanimelist/manga")] {
            let miss = await readEpisode("kitsu:720", 2, bad)
            expect(miss.0.isEmpty && miss.1.map(\.path) == ["/api/edge/anime/720/mappings"],
                   "missing, unrelated or ambiguous mapping ends lookup")
        }
        for (id, number) in [("mal:42", nil), ("kitsu:720", 0), ("mal:42", 10001),
                             ("kitsu:720:1:3", 2), ("mal:42:1:3", 2)] {
            let bad = await readEpisode(id, number, mapping)
            expect(bad.1.isEmpty && bad.0.isEmpty, "missing or mismatched anime episode \(id)")
        }
        await URLSession.shared.prepareAnime(nil)
    }

    static func lookupPrivacy() async {
        Logger.messages.withLock { $0.removeAll() }
        let mirror = "https://private-lookup.example/private-path"
        let marked = #"{"segments":{"intro":{"start_ms":1000,"end_ms":12000}},"marker":"private-response-marker"}"#
        let intro = TheIntroDBV4.lookup(metaId: "tt1234567", season: 1, episode: 2, durationSeconds: 5200)!
        await SkipTimestampStore.shared.store(.miss(), for: intro.cacheKey)
        expect(await read(marked, 5200, custom: mirror, proxy: marked).count == 2, "marked cold providers")
        expect(await read("", 5200, custom: mirror, requests: 0).count == 2, "marked cached providers")
        expect(await read("", 5210, custom: mirror, status: 0).isEmpty, "failed mirror and primary")
        expect(await AniSkipService.candidates(metaId: "mal:7654321", episode: 843, durationSeconds: 5200).isEmpty,
               "malformed anime response")
        let messages = Logger.messages.withLock { $0 }
        expect(messages.contains { $0.contains("cache hit") }, "captured cache diagnostics")
        expect(messages.contains { $0.contains("failure") }, "captured failure diagnostics")
        expect(messages.contains { $0.lowercased().contains("aniskip") }, "captured anime diagnostics")
        for marker in ["tt1234567", "7654321", "843", "imdb_id", "duration=", "private-lookup.example",
                       "private-path", "private-response-marker", "private-transport-marker", "start_ms",
                       "DecodingError", "dataCorrupted"] {
            expect(!messages.contains { $0.contains(marker) }, "private lookup detail omitted: \(marker)")
        }
    }

    static func largeCache() async throws {
        let fm = Foundation.FileManager.default
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("skip-timestamps.json")
        let parts = file.appendingPathExtension("parts")
        let pending = file.appendingPathExtension("pending")
        defer {
            try? fm.removeItem(at: parts)
            try? fm.removeItem(at: pending)
            try? fm.removeItem(at: file)
        }
        func key(_ index: Int) -> String { "skipdb:v3:tt\(1_000_000 + index):1:1:100:100000" }
        let now = Date()
        let scene = StoredSpan(kind: "post_credit", startMs: 88_521, endMs: nil, confidence: 0.6, releaseMatched: true)
        let hit = SkipTimestampStore.Entry(fetchedAt: now, spans: [scene], introEstimateMs: 13_000)
        var rows = Dictionary(uniqueKeysWithValues: (0..<10_000).map { (key($0), hit) })
        rows[key(1)] = .init(fetchedAt: now, spans: [], storyAware: nil)
        rows[key(2)] = .init(fetchedAt: now, spans: [])
        let legacy = try JSONEncoder().encode(rows)
        try legacy.write(to: file, options: .atomic)
        // A process killed before publishing a migration must leave the original readable.
        try fm.createDirectory(at: pending, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: pending.appendingPathComponent("0.json"))
        let first = SkipTimestampStore()
        expect(await first.entry(for: key(0)) == hit, "old file survives an interrupted split")
        func pages() throws -> [URL] {
            if fm.fileExists(atPath: file.path) { return [file] }
            return try fm.contentsOfDirectory(at: parts, includingPropertiesForKeys: nil)
        }
        let files = try pages()
        let baseline = Date(timeIntervalSince1970: 1_000_000_000)
        func mark() throws {
            for url in files { try fm.setAttributes([.modificationDate: baseline], ofItemAtPath: url.path) }
        }
        func measured(_ name: String) throws {
            let changed = try pages().filter { url in
                let attrs = try fm.attributesOfItem(atPath: url.path)
                return (attrs[.modificationDate] as? Date) != baseline
            }
            let bytes = try changed.map { try Data(contentsOf: $0).count }.reduce(0, +)
            print("Apple skip cache \(name) 10000 rows, \(changed.count) files, \(bytes) bytes, legacy \(legacy.count)")
            expect(changed.count == 1 && bytes > 0 && bytes < legacy.count / 16, "\(name) writes one small page")
        }
        var count = 0
        for url in files {
            count += try JSONDecoder().decode([String: SkipTimestampStore.Entry].self, from: Data(contentsOf: url)).count
        }
        expect(count == 10_000 && files.count <= 64, "all live rows migrated intact")
        try mark()
        let replacement = SkipTimestampStore.Entry(fetchedAt: now, spans: [scene], introEstimateMs: 99_999)
        await first.store(replacement, for: key(8_125))
        try measured("update")
        let second = SkipTimestampStore()
        expect(await second.entry(for: key(8_125)) == replacement, "updated scene and release evidence reopen")
        expect(await second.entry(for: key(1))?.storyAware == nil, "old scene coverage stays unknown")
        expect(await second.entry(for: key(1))?.spans.isEmpty == true, "legacy negative row survives")
        expect(await second.entry(for: key(2))?.storyAware == true, "current negative row survives")
        try mark()
        let revision = await second.revision(for: key(8_125))
        await second.invalidate(for: key(8_125))
        expect(await second.store(hit, for: key(8_125), ifUnchanged: revision) == false, "late result cannot undo an edit")
        try measured("invalidation")
        await second.store(.init(fetchedAt: now.addingTimeInterval(-86_401), spans: []), for: key(3))
        await second.store(.init(fetchedAt: now.addingTimeInterval(-14 * 86_400 - 1), spans: [scene]), for: key(4))
        let third = SkipTimestampStore()
        for index in [3, 4, 8_125] {
            expect(await third.entry(for: key(index)) == nil, "stale or invalidated key remains absent \(index)")
        }
        expect(await third.entry(for: key(9_999)) == hit, "unrelated scene survives mutation")
        try fm.removeItem(at: parts)
        await third.store(replacement, for: key(10_000))
        expect(await SkipTimestampStore().entry(for: key(10_000)) == replacement, "new edit survives cache eviction")
    }

    static func damagedCache() async throws {
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("skip-timestamps.json")
        let good = #"{"kind":"intro","startMs":0,"confidence":0.42}"#
        let bad = [
            #"{"kind":"intro","startMs":0}"#, #"{"kind":"intro","startMs":null,"confidence":0.5}"#,
            #"{"kind":"intro","startMs":"bad","confidence":0.5}"#,
            #"{"kind":"intro","startMs":0,"endMs":2147483648,"confidence":0.5}"#,
            #"{"kind":"intro","startMs":0,"endMs":2.5,"confidence":0.5}"#,
            #"{"kind":"unknown","startMs":0,"confidence":0.5}"#
        ] + ["null", "true", #""0.2""#, "-1", "1.2"].map { #"{"kind":"intro","startMs":0,"confidence":\#($0)}"# }
        let stamp = Date().timeIntervalSinceReferenceDate
        let publicKey = "skipdb:v3:tt1234567:1:2:3600:3600000"
        let mirrorKey = "customskip:v3:mirror:tt1234567:1:2:3600:3600000"
        for (i, corrupt) in bad.enumerated() {
            let body = #"""
            {
              "\#(publicKey)":{"fetchedAt":\#(stamp),"spans":[\#(corrupt)]},
              "\#(mirrorKey)":{"fetchedAt":\#(stamp),"spans":[\#(corrupt),\#(good)],"introEstimateMs":2147483648},
              "skipdb:v3:miss":{"fetchedAt":\#(stamp),"spans":[]},
              "vortx:legacy":{"fetchedAt":\#(stamp),"spans":[{"kind":"intro","startMs":0}]}
            }
            """#
            try Data(body.utf8).write(to: file, options: .atomic)
            let fresh = SkipTimestampStore()
            expect(await fresh.entry(for: publicKey) == nil, "damaged-only v2 retry \(i)")
            let retained = await fresh.entry(for: mirrorKey)
            expect(retained?.spans.count == 1 && retained?.spans.first?.confidence == 0.42,
                   "damaged cache preserves valid sibling \(i)")
            expect(retained?.introEstimateMs == nil, "damaged cache discards unrepresentable hint \(i)")
            expect(await fresh.entry(for: "skipdb:v3:miss")?.spans.isEmpty == true, "cached miss survives \(i)")
            expect(await fresh.entry(for: "vortx:legacy")?.spans.count == 1, "legacy row survives \(i)")
        }
    }

    static func upgradeCache() async throws {
        // Pre-scene builds could record an apparently complete credit or a miss for this cut.
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("skip-timestamps.json")
        let now = Date().timeIntervalSinceReferenceDate
        let edited = "skipdb:v3:tt1234567:1:2:104:104000"
        let old = #"""
        {
          "vortx:v2:tt1234567:1:2:102000":{"fetchedAt":\#(now),"spans":[]},
          "skipdb:v3:tt1234567:1:2:102:102000":{"fetchedAt":\#(now),"spans":[
            {"kind":"intro","startMs":0,"endMs":10000,"confidence":0.9},
            {"kind":"credits","startMs":75000,"endMs":102000,"confidence":0.9}]},
          "skipdb:v3:tt1234567:1:2:103:103000":{"fetchedAt":\#(now),"spans":[]},
          "\#(edited)":{"fetchedAt":\#(now),"spans":[{"kind":"intro","startMs":0,"endMs":12000,"confidence":0.9}]}
        }
        """#
        try Data(old.utf8).write(to: file, options: .atomic)
        let credits = SegmentCandidate(kind: .credits, start: 75, end: 102, source: .chapter, confidence: 1)
        let cached = await read("", 102, status: 0)
        let manual = SegmentResolver.timeline(cached + [credits], duration: 102)
        expect(manual.segments.map(\.end) == [10, 102] && manual.segments.allSatisfy(\.manualOnly),
               "offline old cues remain manual and cannot automate the local credits")
        expect(manual.holdsAdvance(at: 101), "a pre-scene cache cannot confirm an empty tail")
        expect(await read("", 102.001, status: 0).isEmpty, "another cut has no legacy fallback")
        let damaged = await read("", 102, status: 0, proxy: #"{"segments":{"intro":{"start_ms":"bad"}}}"#)
        let workerKey = "vortx:v2:tt1234567:1:2:102000"
        expect(await SkipTimestampStore.shared.entry(for: workerKey)?.storyAware != true,
               "a malformed worker response cannot promote an old miss")
        expect(SegmentResolver.timeline(damaged, duration: 102).holdsAdvance(at: 101),
               "the tail remains unverified after a malformed-only reply")
        let fresh = #"{"segments":{"intro":{"start_ms":"bad"},"post_credit":{"start_ms":90001,"end_ms":96000}}}"#
        let upgraded = await read(#"{"segments":{}}"#, 102, proxy: fresh)
        let timeline = SegmentResolver.timeline(upgraded + [credits], duration: 102)
        expect(timeline.segments.map(\.end) == [90.001] && timeline.protectedUntil == 96,
               "worker refresh recovers a story beside a malformed opening")
        expect(await read("", 102, requests: 0) == upgraded, "current worker and direct entries do not refetch")
        let direct = await read(fresh, 103)
        expect(SegmentResolver.timeline(direct, duration: 103).protectedUntil == 96,
               "an old negative cache receives its own refreshed story")
        await URLSession.shared.editDuringRead(edited)
        expect(await read("", 104, status: 503).isEmpty, "an accepted edit retires offline fallback")
    }

    static func malformedStories() async {
        let credits = SegmentCandidate(kind: .credits, start: 75, end: 100, source: .chapter, confidence: 1)
        let bad = [#"{"start_ms":-1,"end_ms":96000}"#, #"{"start_ms":"bad","end_ms":96000}"#,
                   #"{"start_ms":95000,"end_ms":85000}"#]
        for (index, scene) in bad.enumerated() {
            let payload = #"{"segments":{"intro":{"start_ms":0,"end_ms":10000,"match":"exact"},"post_credit":\#(scene)}}"#
            let seconds = Double(110 + index)
            for _ in 0..<2 {
                let found = await read(payload, seconds, proxy: payload)
                expect(found.filter { $0.kind == .intro }.count == 2, "worker and direct keep unrelated valid markers")
                let resolved = SegmentResolver.timeline(found + [credits], duration: seconds)
                expect(resolved.segments.first?.manualOnly == false, "valid exact openings keep their own countdown")
                expect(resolved.protectedUntil.isInfinite && resolved.segments.last?.manualOnly == true,
                       "a malformed post-credit scene cannot make an automatic tail trusted")
            }
            let workerKey = SkipTimestampService.vortxCacheKey(imdbId: "tt1234567", season: 1, episode: 2, durationSeconds: seconds)
            expect(await SkipTimestampStore.shared.entry(for: workerKey) == nil, "a malformed worker story must not persist")
            let v4 = #"{"tvdb_id":101,"type":"movie","intro":[{"start_ms":0,"end_ms":10000}],"post_credit":[\#(scene),{"start_ms":93000,"end_ms":null}]}"#
            await URLSession.shared.prepareAnime(v4)
            UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            UserDefaults.standard.setVolatileDomain([SkipTimestampService.providerKey: "theintrodb"],
                                                    forName: UserDefaults.argumentDomain)
            let rows = await SkipTimestampService.candidates(imdbId: "tvdb:101", season: nil, episode: nil, durationSeconds: seconds)
            let plan = SegmentResolver.timeline(rows + [credits], duration: seconds)
            expect(plan.segments.map(\.end) == [10, 93] && plan.segments.last?.manualOnly == true,
                   "v4 retains a good open story and intro next to a damaged scene")
            await URLSession.shared.prepareAnime(nil)
        }
        await URLSession.shared.prepareAnime(#"{"tvdb_id":101,"type":"movie","intro":[{"start_ms":"bad","end_ms":12000}],"post_credit":[{"start_ms":91000,"end_ms":97000}]}"#)
        let recovered = await SkipTimestampService.candidates(imdbId: "tvdb:101", season: nil, episode: nil, durationSeconds: 114)
        let caught = SegmentResolver.timeline(recovered + [credits], duration: 114)
        expect(caught.segments.map(\.end) == [91] && caught.protectedUntil == 97,
               "an invalid v4 opening cannot hide a real scene")
        await URLSession.shared.prepareAnime(nil)
        let other = #"{"segments":{"post_credit":{"start_ms":-1,"end_ms":96000,"match":"out-of-range"}}}"#
        expect(await read(other, 113).isEmpty, "an expressly excluded cut cannot veto automatic action")
    }

    static func main() async throws {
        if CommandLine.arguments.last != "reload" {
            try await largeCache()
            try await upgradeCache()
            await malformedStories()
        }
        let zero = #"{"segments":{"intro":{"start_ms":1000,"end_ms":25000,"match":"exact","confidence":0}}}"#
        let replaying = CommandLine.arguments.last == "reload"
        let echoCases: [(String, Bool, Bool)] = [
            ("", false, false),
            (#""imdb_id":"tt1234567","#, false, false),
            (#""season":1,"episode":2,"#, false, false),
            (#""imdb_id":"tt1234567","season":1,"episode":2,"#, false, true),
            ("", true, false),
            (#""imdb_id":"tt1234567","#, true, true),
            (#""imdb_id":"tt1234567","season":null,"episode":null,"#, true, true),
        ]
        for (index, item) in echoCases.enumerated() {
            let (fields, film, confirms) = item
            let response = "{" + fields + #""segments":{"intro":{"start_ms":1000,"end_ms":25000,"match":"exact","confidence":0.9}}}"#
            let duration = 7300 + Double(index)
            let remote = await read(response, duration, season: film ? nil : 1, episode: film ? nil : 2,
                                    custom: index.isMultiple(of: 2) ? nil : "https://mirror.example",
                                    requests: replaying ? 0 : 1)
            expect(remote.first?.releaseMatched == true, "legacy exact response retains ordinary release policy")
            let chapter = SegmentCandidate(kind: .intro, start: 1, end: 25, source: .chapter, confidence: 0.8)
            let timeline = SegmentResolver.timeline([chapter] + remote, duration: duration)
            expect(timeline.allowsCountdown(for: timeline.segments.first, requireAgreement: true, pending: false) == confirms,
                   "strict corroboration requires the complete identity echo \(index), restart \(replaying)")
        }
        let weak = await read(zero, 105, requests: replaying ? 0 : 1)
        expect(weak.first?.releaseMatched == true && SegmentResolver.resolve(weak, duration: 105).first?.manualOnly == true,
               "an exact provider result with zero confidence stays manual across restarts")
        let storyPayload = #"{"segments":{"outro":{"start_ms":75000,"end_ms":100000},"post_credit":{"start_ms":90001,"end_ms":null}}}"#
        let story = await read(#"{"segments":{}}"#, 100, proxy: storyPayload, requests: CommandLine.arguments.last == "reload" ? 0 : 1)
        expect(SegmentResolver.resolve(story, duration: 100).map(\.end) == [90.001],
               "worker post-credit scene clips the active credits action")
        let mixed = #"""
        {"segments":{
          "intro":{"start_ms":1000,"end_ms":11000,"match":"exact","confidence":0.95},
          "recap":{"start_ms":12000,"end_ms":22000,"match":"shifted","confidence":0.42,"offset_ms":-2000,"adjusted":true},
          "outro":{"start_ms":3000000,"end_ms":null,"match":"agnostic","confidence":0},
          "preview":{"start_ms":3100000,"end_ms":3150000,"match":"out-of-range","confidence":1}
        },"intro_length_estimate_ms":10000}
        """#
        let expected = [
            SegmentCandidate(kind: .intro, start: 1, end: 11, source: .crowdAPI, confidence: 0.9, releaseMatched: true),
            SegmentCandidate(kind: .recap, start: 12, end: 22, source: .crowdAPI, confidence: 0.42),
            SegmentCandidate(kind: .credits, start: 3000, end: 3600, source: .crowdAPI, confidence: 0)
        ]
        let legacyIntro = SegmentCandidate(kind: .intro, start: 1, end: 11, source: .crowdAPI, confidence: 0.9)
        let legacy = #"{"segments":{"intro":{"start_ms":1000,"end_ms":11000}}}"#
        if CommandLine.arguments.last == "reload" {
            expect(await read("", 3600, requests: 0) == expected, "disk replay after restart")
            expect(await read("", 3600, custom: "https://mirror.example", requests: 0) == expected,
                   "custom disk replay after restart")
            UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            UserDefaults.standard.setVolatileDomain([SkipTimestampService.providerKey: "skipdb"],
                                                    forName: UserDefaults.argumentDomain)
            let restart = SkipLookupRequestOwner(metaId: "tt1234567", season: 1, episode: 2,
                                                 durationSeconds: 3600, sourceGeneration: 1, loadToken: 1)!
            expect(await SkipTimestampService.cachedIntroEnd(for: restart) == 11_000,
                   "the editor reopens with this episode’s recorded end after restart")
            expect(await read("", 3600.001, requests: 0).map(\.end) == [27], "distinct second cut after restart")
            expect(await read("", 5500.001, requests: 0).map(\.end) == [11, 11], "worker first cut after restart")
            expect(await read("", 5500.002, requests: 0).map(\.end) == [27, 27], "worker second cut after restart")
            try await damagedCache()
            print("Apple direct SkipDB restart \(checks - failures)/\(checks) passed")
            if failures > 0 { exit(1) }
            return
        }
        let old = SkipTimestampStore.Entry(fetchedAt: Date(), spans: [], introEstimateMs: 9000)
        await SkipTimestampStore.shared.store(old, for: "skipdb:tt1234567:1:2:3600")
        await SkipTimestampStore.shared.store(old, for: "customskip:mirror.example:tt1234567:1:2:3600")
        await SkipTimestampStore.shared.store(old, for: "skipdb:v2:tt1234567:1:2:3600")
        let direct = await read(mixed, 3600)
        expect(direct == expected, "public mixed cold, bypass legacy cache")
        let chapter = SegmentCandidate(kind: .recap, start: 13, end: 24, source: .chapter, confidence: 0.8)
        let offered = SegmentResolver.resolve(direct, duration: 3600)
        expect(offered.map(\.manualOnly) == [false, true, true],
               "only exact observed timings on this release receive a countdown")
        let resolved = SegmentResolver.resolve(direct + [chapter], duration: 3600)
        expect(resolved.map(\.start) == [1, 13, 3000], "weak crowd evidence yields to chapter")
        expect(await read("", 3600, requests: 0) == expected, "public mixed warm")
        let owner = SkipLookupRequestOwner(metaId: "tt1234567", season: 1, episode: 2,
                                           durationSeconds: 3600, sourceGeneration: 1, loadToken: 1)!
        let key = "skipdb:v3:tt1234567:1:2:3600:3600000"
        expect(owner.skipDBHintCacheKey == key, "player hint uses the exact local runtime")
        expect(await SkipTimestampStore.shared.introEstimate(for: owner.skipDBHintCacheKey) == 10000,
               "player hint from current cache")
        let coldDisk = SkipTimestampStore()
        let disk = await coldDisk.entry(for: key)
        expect(disk?.spans.count == 3 && disk?.introEstimateMs == 10000, "public disk reload")
        let encoded = try JSONEncoder().encode(disk?.spans)
        let fields = try JSONSerialization.jsonObject(with: encoded, options: .fragmentsAllowed) as? [[String: Any]]
        expect(fields?.compactMap { $0["confidence"] as? Double } == [0.9, 0.42, 0], "disk confidence")
        let reads = await URLSession.shared.directRequests
        for provider in ["theintrodb", "unknown", "both", "skipdb"] {
            UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            UserDefaults.standard.setVolatileDomain([SkipTimestampService.providerKey: provider],
                                                    forName: UserDefaults.argumentDomain)
            let hint = await SkipTimestampService.cachedIntroEnd(for: owner)
            expect(hint == (["both", "skipdb"].contains(provider) ? 11000 : nil),
                   "only read the recorded end from the selected provider")
        }
        let unique = SkipLookupRequestOwner(metaId: "tt1234567", season: 1, episode: 3,
                                            durationSeconds: 120.5, sourceGeneration: 1, loadToken: 1)!
        let dataKey = unique.skipDBHintCacheKey!
        let start = StoredSpan(kind: "intro", startMs: 24_000, endMs: 80_350)
        let recap = StoredSpan(kind: "recap", startMs: 0, endMs: 24_000)
        for spans: [StoredSpan] in [[], [recap], [start, start],
            [.init(kind: "intro", startMs: -1, endMs: 6000)],
            [.init(kind: "intro", startMs: 0, endMs: 120_501)],
            [.init(kind: "intro", startMs: 3000, endMs: nil)],
            [.init(kind: "intro", startMs: 5500, endMs: 8000)]] {
            await SkipTimestampStore.shared.store(.init(fetchedAt: Date(), spans: spans, introEstimateMs: 61_000), for: dataKey)
            expect(await SkipTimestampService.cachedIntroEnd(for: unique) == nil,
                   "a season median cannot fill a missing or invalid opening")
        }
        await SkipTimestampStore.shared.store(.init(fetchedAt: Date(), spans: [recap, start], introEstimateMs: 61_000), for: dataKey)
        expect(await SkipTimestampService.cachedIntroEnd(for: unique) == 80_350,
               "current opening keeps its absolute end after the recap")
        await SkipTimestampStore.shared.invalidate(for: dataKey)
        expect(await SkipTimestampService.cachedIntroEnd(for: unique) == nil,
               "a submitted timing removes the cached editor offer")
        expect(await URLSession.shared.directRequests == reads, "checking the recorded end never requests markers")
        let expired = SkipTimestampStore.Entry(fetchedAt: Date(timeIntervalSince1970: 0),
                                               spans: [], introEstimateMs: 12000)
        await SkipTimestampStore.shared.store(expired, for: "expired")
        expect(await SkipTimestampStore.shared.introEstimate(for: "expired") == nil, "expired hint in hot store")
        let cut = SkipLookupRequestOwner(metaId: "tt1234567", season: 1, episode: 2,
                                         durationSeconds: 3600.001, sourceGeneration: 1, loadToken: 1)!
        expect(await SkipTimestampService.cachedIntroEnd(for: cut) == nil, "one millisecond cannot inherit a recorded end")
        let alternate = #"{"segments":{"intro":{"start_ms":1000,"end_ms":27000}}}"#
        expect(await read(alternate, 3600.001).map(\.end) == [27], "a second cut reads its own markers")
        expect(await SkipTimestampService.cachedIntroEnd(for: cut) == 27000, "the second cut has a separate editor hint")
        expect(await read("", 3600, requests: 0) == expected, "the first cut stays warm")
        let warm = await read(mixed, 3600.8)
        expect(warm.last?.end == 3600.8 && warm.last?.confidence == 0, "each cut uses its own open end")
        expect(await read(legacy, 5500.001, proxy: legacy).map(\.end) == [11, 11], "worker first cut")
        expect(await read(alternate, 5500.002, proxy: alternate).map(\.end) == [27, 27], "worker second cut")
        expect(await read("", 5500.001, requests: 0).map(\.end) == [11, 11], "worker first cut warm")
        expect(await read(legacy, 3601.2) == [legacyIntro], "adjacent second has its own entry")
        let mirror = "https://mirror.example"
        expect(await read(mixed, 3600, custom: mirror) == expected, "custom mixed cold")
        expect(await read(alternate, 3600.001, custom: mirror).map(\.end) == [27], "custom mirror second cut")
        expect(await read("", 3600, custom: "HTTPS://MIRROR.EXAMPLE:443/", requests: 0) == expected,
               "normalized equivalent mirror")
        let digest = "7cc0415210b60de6525a77b98f125543e08b38e6513a1bcd0ba866b275cb4f3d"
        let customKey = "customskip:v3:\(digest):tt1234567:1:2:3600:3600000"
        expect(await SkipTimestampStore().entry(for: customKey)?.spans.count == 3, "opaque endpoint key on disk")
        expect(await read(legacy, 3600, custom: mirror + "/one") == [legacyIntro], "mirror path")
        expect(await read(mixed, 3600, custom: mirror + "/two") == expected, "mirror path switch")
        expect(await read(legacy, 3600, custom: mirror + ":8443/two") == [legacyIntro], "mirror port")
        expect(await read(legacy, 3600, custom: "http://mirror.example") == [legacyIntro], "mirror scheme")

        let mismatched = [
            #""imdb_id":"tt7654321","season":1,"episode":2"#,
            #""imdb_id":null"#, #""season":1,"episode":3"#, #""season":2,"episode":2"#,
            #""season":null,"episode":null"#, #""season":1"#, #""season":"1","episode":2"#
        ]
        for (index, echo) in mismatched.enumerated() {
            let base = index.isMultiple(of: 2) ? nil : mirror
            let seconds = 6200 + Double(index)
            let rejected = "{\(echo)," + legacy.dropFirst()
            expect(await read(rejected, seconds, custom: base).isEmpty, "wrong episode echo \(index) is rejected")
            let corrected = #"{"imdb_id":"tt1234567","season":1,"episode":2,"# + legacy.dropFirst()
            expect(await read(corrected, seconds, custom: base) == [legacyIntro],
                   "a mismatched response never caches a hit or miss \(index)")
        }
        let film = #"{"imdb_id":"tt1234567","season":null,"episode":null,"# + legacy.dropFirst()
        expect(await read(film, 6211, season: nil, episode: nil) == [legacyIntro], "film with null coordinates")
        let invalid = [
            #""match":null"#, #""match":true"#, #""match":1"#, #""match":[]"#, #""match":{}"#,
            #""match":"unknown""#, #""match":"EXACT""#, #""match":" exact""#,
            #""confidence":null"#, #""confidence":true"#, #""confidence":false"#, #""confidence":"0.4""#,
            #""confidence":"NaN""#, #""confidence":{}"#, #""confidence":[]"#, #""confidence":1e999"#,
            #""confidence":1.00000000000000001"#, #""confidence":-1e-999"#,
            #""confidence":-0.01"#, #""confidence":1.01"#, #""match":"out-of-range","confidence":null"#
        ]
        for (i, field) in invalid.enumerated() {
            let seconds = 4000 + Double(i) * 10
            let item = #"{"start_ms":1,"end_ms":4000,\#(field)}"#
            let one = #"{"segments":{"intro":\#(item)}}"#
            let two = #"{"segments":{"intro":\#(item),"recap":{"start_ms":12000,"end_ms":22000,"confidence":0.42}}}"#
            expect(await read(one, seconds).isEmpty, "invalid evidence \(i)")
            expect(await read(two, seconds) == [expected[1]], "malformed-only retry and legacy sibling \(i)")
            expect(await read("", seconds, requests: 0) == [expected[1]], "valid sibling warm \(i)")
        }
        let malformed = [
            #"{"segments":{"intro":[]}}"#, #"{"segments":{"intro":{"start_ms":null}}}"#,
            #"{"segments":{"intro":{"start_ms":2,"end_ms":"invalid"}}}"#,
            #"{"segments":{"intro":{"start_ms":2147483648}}}"#,
            #"{"segments":{"intro":{"start_ms":5,"end_ms":2147483648}}}"#,
            #"{"segments":{},"intro_length_estimate_ms":2147483648}"#,
            #"{"segments":{},"intro_length_estimate_ms":-3}"#,
            #"{"segments":{},"intro_length_estimate_ms":"invalid"}"#, #"{"segments":false}"#, "{"
        ]
        for (i, body) in malformed.enumerated() {
            let seconds = 4500 + Double(i) * 10
            expect(await read(body, seconds).isEmpty, "bad payload \(i)")
            expect(await read(legacy, seconds) == [legacyIntro], "bad payload retry \(i)")
        }
        let wideHint = #"{"segments":{"intro":{"start_ms":1000,"end_ms":11000}},"intro_length_estimate_ms":9223372036854775807}"#
        expect(await read(wideHint, 4990) == [legacyIntro], "invalid estimate preserves good span")
        expect(await SkipTimestampStore.shared.introEstimate(for: "skipdb:v3:tt1234567:1:2:4990:4990000") == nil,
               "unsafe estimate never reaches editor")
        let badNeighbor = #"{"segments":{"intro":42,"preview":{"start_ms":false},"recap":{"start_ms":12000,"end_ms":22000,"confidence":0.42}},"intro_length_estimate_ms":[]}"#
        expect(await read(badNeighbor, 4600) == [expected[1]], "bad timings and estimate preserve sibling")
        expect(await read("", 4600, requests: 0) == [expected[1]], "recovered sibling warm")
        let shifted = #"{"segments":{"intro":{"start_ms":-500,"end_ms":11000,"match":"shifted","offset_ms":-1500}}}"#
        expect(await read(shifted, 4610).first?.start == -0.5, "preserve adjustment until existing clamp")
        let otherCut = #"{"segments":{"intro":{"start_ms":1,"end_ms":10000,"match":"out-of-range"}}}"#
        for (i, body) in [otherCut, #"{"segments":{"intro":null}}"#, #"{"segments":{}}"#].enumerated() {
            let seconds = 4700 + Double(i) * 10
            expect(await read(body, seconds).isEmpty, "legitimate empty \(i)")
            expect(await read("", seconds, requests: 0).isEmpty, "legitimate empty warm \(i)")
        }
        expect(await read("", 4800, status: 404).isEmpty, "404")
        expect(await read("", 4800, requests: 0).isEmpty, "404 cached")
        expect(await read("", 4810, status: 503).isEmpty, "503")
        expect(await read(legacy, 4810) == [legacyIntro], "503 retried")
        expect(await read(legacy, 0, season: nil, episode: nil) == [legacyIntro], "duration omitted")
        expect(await read("", -1, season: nil, episode: nil, requests: 0) == [legacyIntro], "negative omitted")
        expect(await read(otherCut, 0.5, season: nil, episode: nil).isEmpty, "duration supplied zero")
        expect(await read(legacy, 0.5, season: 0, episode: 0) == [legacyIntro], "special vs movie")
        let movie = SkipTimestampStore()
        for suffix in ["none:none:none:none", "none:none:0:500", "0:0:0:500"] {
            expect(await movie.entry(for: "skipdb:v3:tt1234567:\(suffix)") != nil, "distinct key \(suffix)")
        }
        for duration in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, Double(Int32.max) + 1] {
            expect(SkipDBLookup(imdbId: "tt1234567", season: nil, episode: nil, durationSeconds: duration) == nil,
                   "unrepresentable duration declines lookup")
        }
        let bound = SkipDBLookup(imdbId: "tt1234567", season: nil, episode: nil,
                                 durationSeconds: Double(Int32.max) + 0.99)
        expect(bound?.queryItems.last?.value == String(Int32.max), "maximum whole second")
        let badOwner = SkipLookupRequestOwner(metaId: "tt1234567", season: nil, episode: nil,
                                              durationSeconds: Double(Int32.max) + 1,
                                              sourceGeneration: 1, loadToken: 1)!
        expect(await SkipTimestampStore.shared.introEstimate(for: badOwner.skipDBHintCacheKey) == nil,
               "unsupported direct duration cannot read a stale estimate")
        for invalidClock in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude] {
            expect(await read(legacy, invalidClock, proxy: legacy, requests: 0).isEmpty, "invalid clock rejected at fan-out")
        }
        let tooLong = await read(legacy, Double(Int32.max) + 1, proxy: legacy, requests: 0)
        expect(tooLong.count == 1 && tooLong.first?.confidence == 0.95, "direct limit leaves valid proxy alone")
        let proxy = await read(otherCut, 4900, proxy: otherCut)
        expect(proxy.count == 1 && proxy.first?.confidence == 0.95, "proxy retains independent contract")
        expect(await SkipTimestampStore().entry(for: "vortx:v2:tt1234567:1:2:4900000")?.spans.count == 1,
               "proxy disk row is bound to its own cut")
        // A delayed GET from before an edit cannot repopulate that cut or its editing hint.
        let edited = "skipdb:v3:tt1234567:1:2:5512:5512000"
        let sibling = "skipdb:v3:tt1234567:1:3:5512:5512000"
        await SkipTimestampStore.shared.store(old, for: sibling)
        await URLSession.shared.editDuringRead(edited)
        expect(await read(mixed, 5512).isEmpty, "late response after edit is ignored")
        expect(await SkipTimestampStore().introEstimate(for: edited) == nil, "edit survives a restart")
        expect(await SkipTimestampStore().introEstimate(for: sibling) == 9000, "edit retains neighboring episode")
        await URLSession.shared.editDuringRead(sibling)
        expect(await read(mixed, 5513).count == 3, "neighbor edit cannot cancel current read")
        let future = SkipTimestampStore.Entry(fetchedAt: Date().addingTimeInterval(86_400), spans: [], introEstimateMs: 11000)
        await SkipTimestampStore.shared.store(future, for: "skipdb:v3:future")
        expect(await SkipTimestampStore.shared.introEstimate(for: "skipdb:v3:future") == nil, "future hint rejected in memory")
        expect(await SkipTimestampStore().introEstimate(for: "skipdb:v3:future") == nil, "future hint rejected on disk")
        mountedOwners()
        await catalogueRequests()
        await mountedAnime()
        await lookupPrivacy()
        let fresh = await URLSession.shared.freshReads
        for provider in ["skip.vortx.tv", "api.skipdb.tv", "private-lookup.example"] {
            expect(fresh.contains(provider), "app cache misses bypass stale URLCache data for \(provider)")
        }
        print("Apple direct SkipDB \(checks - failures)/\(checks) passed")
        if failures > 0 { exit(1) }
    }
}

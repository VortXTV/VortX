import Foundation

@MainActor enum LiveStationPrivacy {
    static func permitsPreview(_ item: CoreMetaItem, endpoint: URL) -> Bool { true }
}

// Local substitutes for the three network boundaries. All trailer parsing and routing is production code.
@MainActor enum AddonURLGuard {
    enum Scope { case publicNetwork }
    enum Context { case xperienceCatalog }
    struct Response { let data: Data; let finalURL: URL }
    static var payloads: [URL: Data] = [:]
    static var seen: [URL] = []
    static var allowed = true
    static var afterRead: (() -> Void)?
    static func fetch(_ url: URL, context: Context, timeout: TimeInterval, followRedirects: Bool,
                      beforeSend: @MainActor @Sendable () -> Bool) async throws -> Response {
        precondition(!followRedirects && timeout > 0 && timeout <= 8 && beforeSend())
        seen.append(url)
        afterRead?()
        guard let data = payloads[url] else { throw URLError(.notConnectedToInternet) }
        return Response(data: data, finalURL: url)
    }
    static func validate(_ url: URL, access: Scope) async -> String? { allowed ? nil : "Unavailable" }
}

@MainActor enum TMDBClient {
    struct TitleVideo: Sendable {
        let key: String
        let name: String
        let kind: String
        var official = false
        var language = "en"
        var published: String?
    }
    static var videos: [TitleVideo] = []
    static var requests = 0
    static func titleVideos(metaID: String, type: String, limit: Int) async -> [TitleVideo] {
        requests += 1
        return videos
    }
    static var preferredTrailerLanguages: [String] = []
    static let trailerLanguageBaseCode = "fr"
    static var pick: (key: String?, matchedPreferred: Bool) = (nil, false)
    static func preferredTrailerPick(metaID: String, type: String,
                                     preferredLanguages: [String]) async -> (key: String?, matchedPreferred: Bool) { pick }
}

@MainActor enum YouTubeDirectResolver {
    struct Resolved { let videoURL: URL; let audioURL: URL?; var height = 1080, seconds = 90.0 }
    static var pair: Resolved?
    static var tailRefused = false
    static var afterTail: (() -> Void)?
    static func stopsEarly(_ url: URL) async -> Bool {
        precondition(url == pair?.videoURL)
        afterTail?()
        return tailRefused
    }
    static var seen: [String] = []
    static var afterRead: (() -> Void)?
    static func resolve(videoID: String, maxHeight: Int) async -> Resolved? {
        precondition(maxHeight == 1080)
        seen.append(videoID)
        afterRead?()
        return pair
    }
}

@MainActor enum DirectTrailerSource {
    struct Clip { let picture: URL; let sound: URL? }
    struct Lookup {
        var clip: Clip?
        var asked: [String] = [], reports: [String] = []
        var afterRead: (() -> Void)?
        @MainActor func clip(id: String, type: String, languages: [String], hasLocalized: Bool) async -> Clip? {
            DirectTrailerSource.shared.asked.append("\(type) \(id) \(languages) \(hasLocalized)")
            DirectTrailerSource.shared.afterRead?()
            return DirectTrailerSource.shared.clip
        }
    }
    static var shared = Lookup()
    static func report(_ clip: Clip, since: Date) { shared.reports.append("page") }
    static func report(_ source: String, height: Int = 0, seconds: Double = 0, opening: String? = nil, since: Date) {
        shared.reports.append("\(source) \(height) \(Int(seconds))" + (opening.map { " " + $0 } ?? ""))
    }
}

@main enum PosterTrailerTests {
    @MainActor static func main() async throws {
        let movie = PosterTrailer(type: "movie", id: "tt1234567", title: "Example")!
        for (type, id) in [("tv", "tt1234567"), ("channel", "tt1234567"), ("movie", "tmdb:tv:2"),
                           ("series", "tmdb:movie:2"), ("series", "tt1234567:1:2"), ("movie", "tt123/../x"),
                           ("movie", "https://example.invalid/a"), ("series", "playlist:12345"), ("movie", "tt0000000")] {
            precondition(PosterTrailer(type: type, id: id, title: "Example") == nil)
        }
        for id in ["tt1234567", "tmdb:123", "tmdb:tv:123", "kitsu:123"] {
            precondition(PosterTrailer(type: "series", id: id, title: "Example") != nil)
        }
        let first = URL(string: "https://first.invalid/meta/movie/tt1234567.json")!
        let second = URL(string: "https://second.invalid/meta/movie/tt1234567.json")!
        let film = "https://media.invalid/trailer.mp4"
        let yt = "Abc123abc_X"
        let local = "Cba123abc_X"
        func payload(_ fields: [String: Any] = [:]) throws -> Data {
            let data: [String: Any] = ["id": "tt1234567", "type": "movie", "name": "Example"]
            return try JSONSerialization.data(withJSONObject: ["meta": data.merging(fields) { _, v in v }])
        }
        let combined = try payload(["links": [["category": "Trailer", "name": "Trailer", "url": film]],
                                    "trailerStreams": [["ytId": yt]]])
        let fallback = try payload(["trailerStreams": [["ytId": yt]]])
        var active = true
        func run(_ data: Data?, secondData: Data? = nil) async -> PosterTrailer.Playback? {
            AddonURLGuard.payloads = [:]
            AddonURLGuard.payloads[first] = data
            AddonURLGuard.payloads[second] = secondData
            AddonURLGuard.seen = []
            YouTubeDirectResolver.seen = []
            DirectTrailerSource.shared.asked = []
            DirectTrailerSource.shared.reports = []
            return await movie.resolve(sources: [first, second], current: { active })
        }
        precondition(AddonURLGuard.seen.isEmpty && YouTubeDirectResolver.seen.isEmpty)
        let direct = await run(combined)
        precondition(direct?.url.absoluteString == film && direct?.audio == nil && direct?.youTubeID == yt)
        precondition(AddonURLGuard.seen == [first] && YouTubeDirectResolver.seen.isEmpty)
        precondition(DirectTrailerSource.shared.asked.isEmpty && DirectTrailerSource.shared.reports == ["addon 0 0"],
                     "a trailer from an add-on comes first")
        AddonURLGuard.allowed = false
        let worker = await run(combined)
        precondition(worker?.url.path == "/yt/\(yt)" && worker?.url.query == "lang=fr")
        precondition(YouTubeDirectResolver.seen == [yt])
        let directOnly = try payload(["trailerStreams": [["url": film]]])
        let denied = await run(directOnly)
        precondition(denied == nil && DirectTrailerSource.shared.asked.count == 1 && YouTubeDirectResolver.seen.isEmpty)
        let publicClip = URL(string: "https://media.invalid/matched.m3u8")!
        DirectTrailerSource.shared.clip = .init(picture: publicClip, sound: nil)
        let replacedHint = await run(directOnly)
        precondition(replacedHint?.url == publicClip && replacedHint?.youTubeID == nil &&
                     DirectTrailerSource.shared.reports == ["page"] && YouTubeDirectResolver.seen.isEmpty)
        DirectTrailerSource.shared.asked = []
        let refusedAutomatic = await movie.request(sources: [first], explicit: false, current: { true })
        precondition(refusedAutomatic == nil && DirectTrailerSource.shared.asked.isEmpty)
        let absent = await run(nil)
        precondition(absent == nil && DirectTrailerSource.shared.asked.isEmpty)
        DirectTrailerSource.shared.afterRead = { active = false }
        let dismissedHint = await run(directOnly)
        precondition(dismissedHint == nil && DirectTrailerSource.shared.reports.isEmpty)
        active = true
        DirectTrailerSource.shared = .init()
        AddonURLGuard.allowed = true
        for fields: [String: Any] in [["id": "tt9999999"], ["type": "series"]] {
            let mismatch = try payload(fields.merging(["trailerStreams": [["ytId": yt]]]) { _, n in n })
            let result = await run(mismatch)
            precondition(result == nil && YouTubeDirectResolver.seen.isEmpty)
        }
        for fields: [String: Any] in [["hasScheduledVideos": true], ["behaviorHints": ["hasScheduledVideos": true]]] {
            let live = try payload(fields.merging(["trailerStreams": [["ytId": yt]]]) { _, n in n })
            let result = await run(live, secondData: fallback)
            precondition(result == nil && AddonURLGuard.seen == [first] && YouTubeDirectResolver.seen.isEmpty)
        }
        for flags in [["isLive": true] as [String: Any], ["type": "Sports"], ["behaviorHints": ["scheduled": true]]] {
            let marked = try payload(["trailerStreams": [flags.merging(["ytId": yt]) { _, new in new }]])
            let blocked = await run(marked, secondData: fallback)
            if blocked != nil || AddonURLGuard.seen != [first] || !YouTubeDirectResolver.seen.isEmpty {
                print("FAIL a live-marked trailer reached the resolver")
                exit(1)
            }
        }
        // Ordinary series use the scheduling hint for an episode calendar. Do not
        // confuse a complete numbered inventory with a station's programme guide.
        let series = PosterTrailer(type: "series", id: "tt1234567", title: "Example")!
        let endpoint = URL(string: "https://first.invalid/meta/series/tt1234567.json")!
        let episodes: [[String: Any]] = [
            ["id": "tt1234567:0:1", "season": 0, "episode": 1],
            ["id": "tt1234567:1:2", "season": 1, "episode": 2]
        ]
        let hints: [String: Any] = ["hasScheduledVideos": true, "defaultVideoId": NSNull()]
        let calendar: [String: Any] = ["type": "series", "behaviorHints": hints,
                                       "videos": episodes, "trailerStreams": [["ytId": yt]]]
        func preview(_ changes: [String: Any]) async throws -> PosterTrailer.Playback? {
            AddonURLGuard.seen = []
            YouTubeDirectResolver.seen = []
            AddonURLGuard.payloads = [endpoint: try payload(calendar.merging(changes) { _, v in v })]
            return await series.resolve(sources: [endpoint], current: { true })
        }
        let episodeResult = try await preview([:])
        guard episodeResult?.youTubeID == yt, YouTubeDirectResolver.seen == [yt] else {
            print("FAIL numbered on-demand series with an episode calendar lost its trailer")
            exit(1)
        }
        let future = try await preview(["videos": episodes + [
            ["id": "tt1234567:2:1", "season": 2, "episode": 1, "isReleased": false]
        ]])
        precondition(future?.youTubeID == yt)
        let invalid: [[String: Any]] = [
            ["videos": episodes + [["id": "tt1234567:2:1", "season": 2, "episode": 1,
                                    "isReleased": false, "isLive": true]]],
            ["videos": []], ["videos": [["id": "live-programme"]]],
            ["videos": episodes + [["id": "other:1:3", "season": 1, "episode": 3]]],
            ["videos": episodes + [["id": "tt1234567:1:3", "season": 2, "episode": 3]]],
            ["videos": episodes + [["id": "tt1234567:1:3", "season": 1, "episode": 3, "type": "tv"]]],
            ["videos": episodes + [["id": "tt1234567:1:3", "season": 1, "episode": 3, "live": true]]],
            ["isLive": true], ["hasScheduledVideos": true], ["scheduled": true],
            ["behaviorHints": ["hasScheduledVideos": true, "isLive": true]],
            ["behaviorHints": ["hasScheduledVideos": true, "featuredVideoId": "now"]],
            ["behaviorHints": ["hasScheduledVideos": true, "scheduled": true]],
            ["trailerStreams": [["ytId": yt, "type": "live"]]]
        ]
        for (index, change) in invalid.enumerated() {
            let blocked = try await preview(change)
            guard blocked == nil, YouTubeDirectResolver.seen.isEmpty else {
                print("FAIL mixed or live episode calendar reached the player \(index)")
                exit(1)
            }
        }
        print("PASS numbered series trailers and \(invalid.count) conflicting schedule cases")
        print("PASS live, typed and scheduled trailers stay out of poster playback")
        for fields: [String: Any] in [[:], ["trailerStreams": [["url": "http://private.invalid/a.mp4"]]],
                                      ["trailerStreams": [["url": film, "externalUrl": film]]],
                                      ["trailerStreams": [["ytId": "../bad"]]]] {
            let result = await run(try payload(fields))
            precondition(result == nil && YouTubeDirectResolver.seen.isEmpty)
        }
        let offline = await run(nil)
        precondition(offline == nil && DirectTrailerSource.shared.asked.isEmpty && DirectTrailerSource.shared.reports == ["none 0 0"])
        let video = URL(string: "https://video.invalid/full")!
        let audio = URL(string: "https://audio.invalid/full")!
        YouTubeDirectResolver.pair = .init(videoURL: video, audioURL: audio)
        TMDBClient.preferredTrailerLanguages = ["fr"]
        TMDBClient.pick = (local, false)
        let alternate = await run(nil, secondData: fallback)
        precondition(alternate?.url == video && alternate?.audio == audio && alternate?.youTubeID == yt)
        TMDBClient.pick = (local, true)
        let localized = await run(fallback)
        precondition(localized?.youTubeID == local && YouTubeDirectResolver.seen == [local])
        precondition(DirectTrailerSource.shared.asked == ["movie tt1234567 [\"fr\"] true"]
            && DirectTrailerSource.shared.reports.isEmpty, "the lookup knows of the localized clip")
        localized?.report(opening: "app")
        localized?.report(opening: nil)
        precondition(DirectTrailerSource.shared.reports == ["youtube 1080 90 app", "youtube 1080 90"], "the line waits for the opening")
        let tmdbOnly = await run(nil)
        precondition(tmdbOnly?.youTubeID == local)
        TMDBClient.pick = (local, false)
        let picture = URL(string: "https://media.invalid/picture.m3u8")!, sound = URL(string: "https://media.invalid/sound.m3u8")!
        DirectTrailerSource.shared.clip = .init(picture: picture, sound: sound)
        let whole = await run(fallback)
        precondition(whole?.url == picture && whole?.audio == sound && whole?.youTubeID == yt)
        precondition(YouTubeDirectResolver.seen.isEmpty && DirectTrailerSource.shared.reports == ["page"]
            && DirectTrailerSource.shared.asked == ["movie tt1234567 [\"fr\"] false"], "and only then YouTube")
        whole?.report(opening: "whole")
        precondition(DirectTrailerSource.shared.reports == ["page"], "one line for each lookup")
        DirectTrailerSource.shared.afterRead = { active = false }
        let left = await run(fallback)
        precondition(left == nil && YouTubeDirectResolver.seen.isEmpty && DirectTrailerSource.shared.reports.isEmpty)
        active = true
        DirectTrailerSource.shared.afterRead = nil
        // An automatic preview never asks the pages.
        _ = await run(nil)
        DirectTrailerSource.shared.asked = []
        AddonURLGuard.payloads = [first: fallback]
        let automatic = await movie.request(sources: [first], explicit: false, current: { true })
        precondition(automatic?.youTubeID != nil && DirectTrailerSource.shared.asked.isEmpty)
        DirectTrailerSource.shared.clip = nil
        TMDBClient.pick = (local, true)
        active = false
        let ignored = await run(fallback)
        precondition(ignored == nil && AddonURLGuard.seen.isEmpty)
        active = true
        AddonURLGuard.afterRead = { active = false }
        let replaced = await run(fallback)
        precondition(replaced == nil && YouTubeDirectResolver.seen.isEmpty && AddonURLGuard.seen == [first])
        active = true
        AddonURLGuard.afterRead = nil
        YouTubeDirectResolver.afterRead = { active = false }
        let closed = await run(fallback)
        precondition(closed == nil && YouTubeDirectResolver.seen == [local])
        await manualActions(movie: movie, film: film, yt: yt)
        print("Poster trailer identity, direct, language, audio, fallback, failure and cancellation passed")
    }

    @MainActor static func manualActions(movie: PosterTrailer, film: String, yt: String) async {
        YouTubeDirectResolver.afterRead = nil
        // The general action can substitute a full cut. Named extras and rows
        // must retain the selected id and both tracks even after a refused end.
        let picture = URL(string: film)!
        let sound = URL(string: "https://media.invalid/sound.m4a")!
        let official = URL(string: "https://media.invalid/full.m3u8")!
        DirectTrailerSource.shared = .init(clip: .init(picture: official, sound: sound))
        YouTubeDirectResolver.seen = []
        YouTubeDirectResolver.pair = .init(videoURL: picture, audioURL: sound)
        var active = true
        func choose(page: Bool = false) async -> ManualTrailerLaunch? {
            await DetailTrailer.resolveManualTrailer(title: "Trailer", videoID: yt,
                page: page ? (movie.id, movie.type, true) : nil, current: { active })
        }
        let full = await choose(page: true)
        precondition(full?.source == .player(official, audio: sound) && full?.fallback == .embed(yt))
        precondition(full?.embedStart(after: 0) == 0 && full?.embedStart(after: 60) == nil,
                     "a different cut is only a startup fallback")
        precondition(YouTubeDirectResolver.seen.isEmpty && DirectTrailerSource.shared.asked.count == 1)
        YouTubeDirectResolver.tailRefused = true
        let denied = await choose()
        precondition(denied?.source == .embed(yt) && denied?.fallback == .player(picture, audio: sound))
        precondition(YouTubeDirectResolver.seen == [yt] && DirectTrailerSource.shared.asked.count == 1)
        YouTubeDirectResolver.tailRefused = false
        let whole = await choose()
        precondition(whole?.source == .player(picture, audio: sound) && whole?.fallback == .embed(yt))
        precondition(whole?.embedStart(after: 60.874) == 60 && denied?.embedStart(after: 60) == nil)
        for invalid in [-1.0, .infinity, .nan, .greatestFiniteMagnitude] {
            precondition(whole?.embedStart(after: invalid) == nil)
        }
        precondition(DirectTrailerSource.shared.reports == ["page", "youtube 1080 90 embed", "youtube 1080 90 whole"])
        YouTubeDirectResolver.afterTail = { active = false }
        for refused in [false, true] {
            active = true
            YouTubeDirectResolver.tailRefused = refused
            let retired = await choose()
            precondition(retired == nil && DirectTrailerSource.shared.reports.count == 3)
        }
        active = true
        DirectTrailerSource.shared.afterRead = { active = false }
        let superseded = await choose(page: true)
        precondition(superseded == nil && DirectTrailerSource.shared.reports.count == 3)
        print("Manual trailer source, exact clip, both tracks, fallback, and stale owner passed")
    }
}

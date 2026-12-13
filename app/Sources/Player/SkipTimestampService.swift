import Foundation
import os

/// Layer 2: crowd-sourced skip timestamps from TheIntroDB (theintrodb.org) and/or SkipDB
/// (skipdb.tv). Looked up by the IMDB id the app already has from Cinemeta (+
/// season/episode for series, nothing for movies); reads are anonymous. Results, and misses, cache
/// to disk so an episode costs one request per provider, not one per play.
enum SkipTimestampService {

    /// UserDefaults key for the chosen skip-timestamp provider.
    /// Values: "theintrodb" (default), "skipdb", "both"
    static let providerKey = "stremiox.skipProvider"

    private static let log = Logger(subsystem: "com.stremiox.app", category: "skiptimes")

    private static var provider: String {
        UserDefaults.standard.string(forKey: providerKey) ?? "both"
    }

    /// All skip candidates for a title, merging our own skip.vortx.tv worker (primary, keyless) with
    /// the chosen third-party crowd source(s), the user's optional custom SkipDB-compatible provider,
    /// and AniSkip (anime). The VortX worker already aggregates SkipDB plus capture-on-miss server-side,
    /// so it leads; the other providers stay as fallback.
    static func candidates(imdbId: String, season: Int?, episode: Int?,
                           durationSeconds: Double) async -> [SegmentCandidate] {
        // Reject unrepresentable playback clocks before any provider converts to integer timestamps.
        // Zero and negative unknown durations still omit the direct request's duration parameter.
        guard durationSeconds.isFinite,
              Int(exactly: (durationSeconds * 1000).rounded(.towardZero)) != nil else { return [] }
        async let vortx   = vortxSkip(imdbId: imdbId, season: season, episode: episode, durationSeconds: durationSeconds)
        async let custom  = customSkip(imdbId: imdbId, season: season, episode: episode, durationSeconds: durationSeconds)
        async let aniskip = AniSkipService.candidates(metaId: imdbId, episode: episode, durationSeconds: durationSeconds)
        let crowd: [SegmentCandidate]
        switch provider {
        case "skipdb":
            crowd = await skipDB(imdbId: imdbId, season: season, episode: episode, durationSeconds: durationSeconds)
        case "both":
            async let introdb = theIntroDB(imdbId: imdbId, season: season, episode: episode, durationSeconds: durationSeconds)
            async let skipdb  = skipDB(imdbId: imdbId, season: season, episode: episode, durationSeconds: durationSeconds)
            crowd = await introdb + skipdb
        default: // "theintrodb"
            crowd = await theIntroDB(imdbId: imdbId, season: season, episode: episode, durationSeconds: durationSeconds)
        }
        return (await vortx) + crowd + (await custom) + (await aniskip)
    }

    /// Cache key for the VortX worker, bucketed by runtime like the other providers so a different
    /// rip of the same title re-derives clamped segments instead of reusing one file's duration.
    static func vortxCacheKey(imdbId: String, season: Int?, episode: Int?, durationSeconds: Double) -> String {
        let durationBucket = Int(durationSeconds / 10) * 10
        return "vortx:\(imdbId):\(season ?? 0):\(episode ?? 0):\(durationBucket)"
    }

    /// Layer 2 (primary): our self-hosted, keyless skip.vortx.tv worker. It aggregates SkipDB plus a
    /// capture-on-miss pipeline server-side, so it is the leading source. Keyed by `imdb:tt#:S:E` for
    /// an episode or `imdb:tt#` for a film. Fail-soft: any non-200, timeout, or parse error yields [].
    private static func vortxSkip(imdbId: String, season: Int?, episode: Int?,
                                  durationSeconds: Double) async -> [SegmentCandidate] {
        guard imdbId.range(of: #"^tt\d{7,8}$"#, options: .regularExpression) != nil else { return [] }
        let key = vortxCacheKey(imdbId: imdbId, season: season, episode: episode, durationSeconds: durationSeconds)
        if let cached = await SkipTimestampStore.shared.entry(for: key) {
            log.info("cache hit \(key, privacy: .public): \(cached.spans.count, privacy: .public) spans")
            return candidates(from: cached.spans, duration: durationSeconds, confidence: 0.95)
        }

        let lookup: String
        if let season, let episode {
            lookup = "imdb:\(imdbId):\(season):\(episode)"
        } else {
            lookup = "imdb:\(imdbId)"
        }
        guard var components = URLComponents(string: "https://skip.vortx.tv/skip") else { return [] }
        components.queryItems = [URLQueryItem(name: "key", value: lookup)]
        guard let url = components.url else { return [] }

        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        VortXEdgeAuth.sign(&request)   // gated host (skip.vortx.tv /skip read): stamp X-VX-Ts / X-VX-Sig
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                log.info("\(key, privacy: .public): VortX skip non-200")
                return []
            }
            let media = try JSONDecoder().decode(VortXSkipResponse.self, from: data)
            log.info("\(key, privacy: .public): \(media.spans.count, privacy: .public) spans from VortX")
            // A miss returns {"segments": {}} 200; store it so a missing title costs one ask per day.
            let entry = SkipTimestampStore.Entry(fetchedAt: Date(), spans: media.spans, introEstimateMs: nil)
            await SkipTimestampStore.shared.store(entry, for: key)
            return candidates(from: media.spans, duration: durationSeconds, confidence: 0.95)
        } catch {
            log.info("\(key, privacy: .public): VortX skip failed, \(String(describing: error), privacy: .public)")
            return []
        }
    }

    /// Layer 2a: TheIntroDB crowd spans (any media, keyed by imdb/tmdb/tvdb id).
    private static func theIntroDB(imdbId: String, season: Int?, episode: Int?,
                                   durationSeconds: Double) async -> [SegmentCandidate] {
        guard let lookup = TheIntroDBV4.lookup(metaId: imdbId, season: season, episode: episode,
                                              durationSeconds: durationSeconds) else { return [] }
        let key = lookup.cacheKey
        if let cached = await SkipTimestampStore.shared.entry(for: key) {
            log.info("cache hit \(key, privacy: .public): \(cached.spans.count, privacy: .public) spans")
            return candidates(from: cached.spans, duration: durationSeconds)
        }

        var request = URLRequest(url: lookup.url)
        request.timeoutInterval = 5
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return [] }
            switch try TheIntroDBV4.read(statusCode: http.statusCode, data: data) {
            case .notFound:
                await SkipTimestampStore.shared.store(.miss(), for: key)
                return []
            case .media(let spans):
                let stored = spans.map { StoredSpan(kind: $0.kind, startMs: $0.startMs, endMs: $0.endMs) }
                let entry = SkipTimestampStore.Entry(fetchedAt: Date(), spans: stored)
                await SkipTimestampStore.shared.store(entry, for: key)
                return candidates(from: stored, duration: durationSeconds)
            case .episodeList, .versions:
                // A non-timestamp 200 is not a durable miss. Other selected providers still contribute.
                log.info("TheIntroDB v4 returned a non-timestamp response")
                return []
            case .httpFailure(let status):
                // Invalid requests, throttling, and outages are not missing media. Never retry on v3.
                log.info("TheIntroDB v4 HTTP \(status, privacy: .public)")
                return []
            }
        } catch {
            // Do not persist transport/decode failure or expose the response/request in diagnostics.
            log.info("TheIntroDB v4 transport or response failure")
            return []
        }
    }

    /// Layer 2b: SkipDB crowd spans (any media, keyed by IMDB id only).
    private static func skipDB(imdbId: String, season: Int?, episode: Int?,
                               durationSeconds: Double) async -> [SegmentCandidate] {
        await skipDBCompatible(apiKey: ApiKeys.skipDBKey(), imdbId: imdbId, season: season,
                               episode: episode, durationSeconds: durationSeconds)
    }

    /// Layer 2c: the user's optional self-hosted SkipDB-compatible provider.
    private static func customSkip(imdbId: String, season: Int?, episode: Int?,
                                   durationSeconds: Double) async -> [SegmentCandidate] {
        guard let base = CustomSkipProvider.baseURL() else { return [] }
        return await skipDBCompatible(customBase: base, apiKey: ApiKeys.customSkipKey(), imdbId: imdbId,
                                      season: season, episode: episode, durationSeconds: durationSeconds)
    }

    private static func skipDBCompatible(customBase: String? = nil, apiKey: String?,
                                         imdbId: String, season: Int?, episode: Int?,
                                         durationSeconds: Double) async -> [SegmentCandidate] {
        guard let lookup = SkipDBLookup(imdbId: imdbId, season: season, episode: episode,
                                        durationSeconds: durationSeconds, customBase: customBase) else { return [] }
        let key = lookup.cacheKey
        if let cached = await SkipTimestampStore.shared.entry(for: key) {
            return candidates(from: cached.spans, duration: durationSeconds)
        }
        let base = customBase ?? "https://api.skipdb.tv"
        guard var components = URLComponents(string: base + "/api/segments") else { return [] }
        components.queryItems = lookup.queryItems
        guard let url = components.url else { return [] }

        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        if let apiKey {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        // No VortXEdgeAuth.sign here: skipdb.tv and the custom mirror are third-party hosts.
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return [] }
            if http.statusCode == 404 {
                await SkipTimestampStore.shared.store(.miss(), for: key)
                return []
            }
            guard http.statusCode == 200 else { return [] }
            let media = try JSONDecoder().decode(SkipDBResponse.self, from: data)
            if media.cacheable {
                let entry = SkipTimestampStore.Entry(fetchedAt: Date(), spans: media.spans,
                                                     introEstimateMs: media.introEstimateMs)
                await SkipTimestampStore.shared.store(entry, for: key)
            }
            return candidates(from: media.spans, duration: durationSeconds)
        } catch {
            log.info("Direct skip provider transport or response failure")
            return []
        }
    }

    static func supports(metaId: String) -> Bool {
        TheIntroDBV4.supports(metaId: metaId) || AniSkipService.supports(metaId: metaId)
    }

    private static func candidates(from spans: [StoredSpan], duration: Double,
                                   confidence: Double = 0.9) -> [SegmentCandidate] {
        spans.compactMap { span in
            guard let kind = SkipSegment.Kind(rawValue: span.kind) else { return nil }
            let start = span.startMs.map { Double($0) / 1000 } ?? 0          // null intro start = from 0
            let end = span.endMs.map { Double($0) / 1000 } ?? duration       // null credits end = to end of file
            return SegmentCandidate(kind: kind, start: start, end: end, source: .crowdAPI,
                                    confidence: min(span.confidence ?? confidence, confidence))
        }
    }

    /// Direct SkipDB timings have already been adjusted by the provider. Validate each span independently.
    private struct SkipDBResponse: Decodable {
        private enum Key: String, CodingKey {
            case segments, intro_length_estimate_ms, intro, recap, outro, preview, start_ms, end_ms, match, confidence
        }
        let spans: [StoredSpan]
        let introEstimateMs: Int?
        let cacheable: Bool

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: Key.self)
            let segments = try root.nestedContainer(keyedBy: Key.self, forKey: .segments)
            var malformed = false
            var accepted: [StoredSpan] = []
            for key in [Key.intro, .recap, .outro, .preview] where segments.contains(key) {
                do {
                    if try segments.decodeNil(forKey: key) { continue }
                    let span = try segments.nestedContainer(keyedBy: Key.self, forKey: key)
                    let start = try span.decode(Int32.self, forKey: .start_ms)
                    let end = try span.decodeIfPresent(Int32.self, forKey: .end_ms)
                    // Missing evidence is legacy. Explicit null or an unexpected type invalidates this span.
                    let match = span.contains(.match) ? try span.decode(String.self, forKey: .match) : "agnostic"
                    let score = span.contains(.confidence) ? try span.skipDBConfidence(forKey: .confidence) : 0.9
                    guard ["exact", "shifted", "agnostic", "out-of-range"].contains(match) else {
                        malformed = true
                        continue
                    }
                    guard match != "out-of-range" else { continue }
                    let kind = key == .outro ? "credits" : key.rawValue
                    accepted.append(StoredSpan(kind: kind, startMs: Int(start), endMs: end.map(Int.init),
                                               confidence: score))
                } catch {
                    malformed = true
                }
            }
            var estimate: Int?
            do {
                if let value = try root.decodeIfPresent(Int32.self, forKey: .intro_length_estimate_ms) {
                    if value >= 0 { estimate = Int(value) } else { malformed = true }
                }
            } catch {
                malformed = true
            }
            spans = accepted
            introEstimateMs = estimate
            cacheable = !accepted.isEmpty || !malformed
        }
    }

    /// skip.vortx.tv `/skip` shape: `{ "segments": { "<type>": { "start_ms", "end_ms", "votes",
    /// "source" }, ... } }`. A type may be absent and a miss returns `{ "segments": {} }`. Types are
    /// intro / recap / outro / preview / post_credit; `outro` maps to the `"credits"` kind and
    /// `post_credit` is dropped (no matching SkipSegment.Kind).
    private struct VortXSkipResponse: Decodable {
        struct Span: Decodable {
            let start_ms: Int?
            let end_ms: Int?
        }
        struct Segments: Decodable {
            let intro:       Span?
            let recap:       Span?
            let outro:       Span?   // mapped to kind "credits"
            let preview:     Span?
            let post_credit: Span?   // no SkipSegment.Kind, dropped on read
        }
        let segments: Segments

        var spans: [StoredSpan] {
            func stored(_ span: Span?, kind: String) -> StoredSpan? {
                guard let s = span, s.start_ms != nil else { return nil }
                return StoredSpan(kind: kind, startMs: s.start_ms, endMs: s.end_ms)
            }
            return [
                stored(segments.intro,   kind: "intro"),
                stored(segments.recap,   kind: "recap"),
                stored(segments.outro,   kind: "credits"),
                stored(segments.preview, kind: "preview"),
            ].compactMap { $0 }
        }
    }
}

/// The user's optional custom SkipDB-compatible provider. Shared by the read path
/// (SkipTimestampService.customSkip) and the submit path (SkipDBClient.submitToCustom).
enum CustomSkipProvider {
    /// The configured base URL, normalized (trailing slash stripped) and validated as http(s).
    /// Returns nil when unset or not a valid http(s) URL, so callers fail-soft / silently skip.
    static func baseURL() -> String? {
        guard let raw = ApiKeys.customSkipURL() else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let base = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        guard let scheme = URL(string: base)?.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              URL(string: base)?.host != nil else { return nil }
        return base
    }
}

private extension KeyedDecodingContainer {
    func skipDBConfidence(forKey key: Key) throws -> Double {
        // A value just outside the interval can round to 1 or 0 when decoded directly as a Double.
        let exact = try decode(Decimal.self, forKey: key)
        guard exact >= 0, exact <= 1 else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "Invalid skip confidence")
        }
        return min(try decode(Double.self, forKey: key), 0.9)
    }
}

/// One raw remote span, stored unclamped (ms + nullable bounds) so a different rip's duration
/// re-derives the clamped segment on read instead of baking one file's runtime into the cache.
struct StoredSpan: Codable, Equatable {
    let kind: String
    let startMs: Int?
    let endMs: Int?
    var confidence: Double? = nil
}

/// Tiny disk cache for crowd skip timestamps: hits live 14 days, misses 1 day (the database grows,
/// so a missing title is worth re-asking tomorrow but not every single play).
actor SkipTimestampStore {
    static let shared = SkipTimestampStore()

    struct Entry: Codable {
        let fetchedAt: Date
        let spans: [StoredSpan]
        var introEstimateMs: Int? = nil         // intro_length_estimate_ms from SkipDB (nil = not set or no data)
        static func miss() -> Entry { Entry(fetchedAt: Date(), spans: [], introEstimateMs: nil) }
    }

    private var entries: [String: Entry]?

    private var fileURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("skip-timestamps.json")
    }

    func entry(for key: String) -> Entry? {
        loadIfNeeded()
        guard let entry = entries?[key] else { return nil }
        guard Date().timeIntervalSince(entry.fetchedAt) < Self.ttl(for: entry) else { return nil }
        return entry
    }

    /// Hits live 14 days; misses (empty spans) 1 day, since the databases grow and a missing title is
    /// worth re-asking tomorrow but not every play.
    private static func ttl(for entry: Entry) -> TimeInterval {
        entry.spans.isEmpty ? 86_400 : 14 * 86_400
    }

    func store(_ entry: Entry, for key: String) {
        loadIfNeeded()
        entries?[key] = entry
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func introEstimate(for key: String?) -> Int? {
        guard let key else { return nil }
        return entry(for: key)?.introEstimateMs
    }

    func invalidate(for key: String) {
        loadIfNeeded()
        entries?[key] = nil
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// Isolate damaged cache rows. A v2 hit must still carry the evidence we accepted on the wire.
    private struct DiskRow: Decodable {
        private enum Key: String, CodingKey { case fetchedAt, spans, introEstimateMs, kind, startMs, endMs, confidence }
        let entry: Entry?

        init(from decoder: Decoder) {
            let key = decoder.codingPath.last?.stringValue ?? ""
            guard key.hasPrefix("skipdb:v2:") || key.hasPrefix("customskip:v2:") else {
                entry = try? Entry(from: decoder)
                return
            }
            do {
                let fields = try decoder.container(keyedBy: Key.self)
                let date = try fields.decode(Date.self, forKey: .fetchedAt)
                var items = try fields.nestedUnkeyedContainer(forKey: .spans)
                var spans: [StoredSpan] = []
                while !items.isAtEnd {
                    let item = try items.superDecoder()
                    do {
                        let row = try item.container(keyedBy: Key.self)
                        let kind = try row.decode(SkipSegment.Kind.self, forKey: .kind)
                        let start = try row.decode(Int32.self, forKey: .startMs)
                        let end = try row.decodeIfPresent(Int32.self, forKey: .endMs)
                        let confidence = try row.skipDBConfidence(forKey: .confidence)
                        spans.append(StoredSpan(kind: kind.rawValue, startMs: Int(start),
                                                endMs: end.map(Int.init), confidence: confidence))
                    } catch { continue }
                }
                guard items.currentIndex == 0 || !spans.isEmpty else { entry = nil; return }
                let estimate = try? fields.decode(Int32.self, forKey: .introEstimateMs)
                entry = Entry(fetchedAt: date, spans: spans,
                              introEstimateMs: estimate.flatMap { $0 >= 0 ? Int($0) : nil })
            } catch {
                entry = nil
            }
        }
    }

    private func loadIfNeeded() {
        guard entries == nil else { return }
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: DiskRow].self, from: data) else {
            entries = [:]
            return
        }
        // Prune rows already past their TTL on this first load, so the map, and every whole-map
        // re-encode in store(), stops carrying expired entries forever.
        let now = Date()
        entries = decoded.compactMapValues(\.entry).filter {
            now.timeIntervalSince($0.value.fetchedAt) < Self.ttl(for: $0.value)
        }
    }
}

/// Layer 2b: AniSkip (api.aniskip.com), the anime-specialized opening/ending/recap timestamp database
/// the desktop anime players use. Keyed by MAL id + episode, which TheIntroDB is not, so it fills the
/// gap for the `kitsu:` / `mal:` ids anime add-ons hand out. Fail-soft throughout: an unmapped id, a
/// 404, or a network error just yields [], and the SegmentResolver clamps whatever comes back.
enum AniSkipService {
    private static let log = Logger(subsystem: "com.stremiox.app", category: "skiptimes")

    /// Cheap sync check (no network) used by the player's skip gate: AniSkip can handle the anime id
    /// schemes. The actual MAL resolution + fetch happen in `candidates`, which fails soft if they miss.
    static func supports(metaId: String) -> Bool {
        ["kitsu:", "mal:", "anilist:", "anidb:"].contains { metaId.hasPrefix($0) }
    }

    static func candidates(metaId: String, episode: Int?, durationSeconds: Double) async -> [SegmentCandidate] {
        guard durationSeconds > 0, let episode, episode > 0, let mal = await malId(for: metaId) else { return [] }
        guard var components = URLComponents(string: "https://api.aniskip.com/v2/skip-times/\(mal)/\(episode)") else { return [] }
        components.queryItems = [
            URLQueryItem(name: "types[]", value: "op"),
            URLQueryItem(name: "types[]", value: "ed"),
            URLQueryItem(name: "types[]", value: "recap"),
            URLQueryItem(name: "episodeLength", value: String(Int(durationSeconds))),
        ]
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        guard let (data, resp) = try? await URLSession.shared.data(for: request),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        let res: Response
        do {
            res = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            log.info("aniskip mal \(mal, privacy: .public) ep \(episode, privacy: .public): decode failed, \(String(describing: error), privacy: .public)")
            return []
        }
        guard res.found else { return [] }
        return res.results.compactMap { r in
            let kind: SkipSegment.Kind
            switch r.skipType {
            case "op": kind = .intro
            case "ed": kind = .credits
            case "recap": kind = .recap
            default: return nil
            }
            return SegmentCandidate(kind: kind, start: r.interval.startTime, end: r.interval.endTime,
                                    source: .crowdAPI, confidence: 0.92)
        }
    }

    /// Resolve a MAL id from a Stremio anime id. `mal:` is direct; `kitsu:` resolves through the Kitsu
    /// mappings API. `anilist:` / `anidb:` are not mapped yet (they need a relations index), so they
    /// fail soft to nil.
    private static func malId(for metaId: String) async -> Int? {
        if metaId.hasPrefix("mal:") {
            return (metaId.dropFirst(4).split(separator: ":").first).flatMap { Int($0) }
        }
        // Take the id token right after the prefix, NOT .last: an episode-qualified id like
        // "kitsu:123:1:2" must resolve from anime id 123, not the trailing episode number.
        if metaId.hasPrefix("kitsu:"), let kitsu = metaId.dropFirst(6).split(separator: ":").first, Int(kitsu) != nil {
            return await kitsuToMal(String(kitsu))
        }
        return nil
    }

    private static func kitsuToMal(_ kitsuId: String) async -> Int? {
        guard let url = URL(string: "https://kitsu.io/api/edge/anime/\(kitsuId)/mappings") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue("application/vnd.api+json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: request),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = obj["data"] as? [[String: Any]] else { return nil }
        for row in rows {
            let attrs = row["attributes"] as? [String: Any]
            if (attrs?["externalSite"] as? String) == "myanimelist/anime",
               let ext = attrs?["externalId"] as? String, let id = Int(ext) {
                return id
            }
        }
        return nil
    }

    private struct Response: Decodable {
        let found: Bool
        let results: [Result]
        // AniSkip omits `found` / `results` on a not-found episode ({"found": false}); a genuinely
        // absent key decodes soft (found=false, results=[]). A malformed value is NOT swallowed here:
        // decodeIfPresent propagates the decode error so the caller can log it, instead of silently
        // yielding no segments the way a v1/v2 key mismatch on the results elements otherwise would.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            found = try c.decodeIfPresent(Bool.self, forKey: .found) ?? false
            results = try c.decodeIfPresent([Result].self, forKey: .results) ?? []
        }
        enum CodingKeys: String, CodingKey { case found, results }
        // v2 skip-times payloads are camelCase (`skipType`, `interval.startTime`, `interval.endTime`),
        // so the synthesized coding keys match the wire names with no remapping.
        struct Result: Decodable {
            let interval: Interval
            let skipType: String
        }
        struct Interval: Decodable {
            let startTime: Double
            let endTime: Double
        }
    }
}

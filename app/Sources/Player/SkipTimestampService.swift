import Foundation
import os

/// Only the mounted catalogue item can identify an episode. A saved item also needs the matching
/// video key, since its original catalogue row is no longer available to confirm an opaque id.
extension SkipLookupRequestOwner {
    init?(libraryId: String, videoId: String, type: String, saved: Bool, season: Int?, episode: Int?,
          durationSeconds: Double, sourceGeneration: Int, loadToken: Load?) {
        // Typed catalogue keys are scoped to either films or shows, even when their numbers coincide.
        let prefix = type.lowercased() == "movie" ? "tmdb:movie:" : "tmdb:tv:"
        func catalogueKey(_ value: String) -> String {
            value.hasPrefix(prefix) ? "tmdb:" + value.dropFirst(prefix.count) : value
        }
        let video = catalogueKey(videoId)
        guard let id = SkipTimestampService.title(catalogueKey(libraryId), season: season, episode: episode)
        else { return nil }
        let anime = AniSkipService.supports(metaId: id)
        switch type.lowercased() {
        case "movie":
            guard !anime, season == nil, episode == nil, video == id else { return nil }
        case "series":
            guard let episode, (1...10000).contains(episode),
                  season.map({ (0...1000).contains($0) }) ?? anime,
                  !videoId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            // Don't treat another provider's id, a different episode or the show key as an opaque row.
            let opaque = !saved && season != nil && !videoId.contains(":") && !videoId.hasPrefix("tt")
            guard opaque || (video != id &&
                SkipTimestampService.title(video, season: season, episode: episode) == id) else { return nil }
        default:
            return nil
        }
        self.init(metaId: id, season: season, episode: episode, durationSeconds: durationSeconds,
                  sourceGeneration: sourceGeneration, loadToken: loadToken, videoId: videoId)
    }
}

/// Anonymous timestamp reads use the catalogue identity, independently of tracking or submission.
enum SkipTimestampService {

    /// UserDefaults key for the chosen skip-timestamp provider.
    /// Values: "theintrodb" (default), "skipdb", "both"
    static let providerKey = "stremiox.skipProvider"

    private static let log = Logger(subsystem: "com.stremiox.app", category: "skiptimes")

    private static var provider: String {
        UserDefaults.standard.string(forKey: providerKey) ?? "both"
    }

    /// Only a recorded opening for this cut can inform the editor. The season median is not a timestamp.
    static func cachedIntroEnd<Load>(for owner: SkipLookupRequestOwner<Load>) async -> Int? {
        let selected = provider
        guard selected == "skipdb" || selected == "both", let key = owner.skipDBHintCacheKey,
              let entry = await SkipTimestampStore.shared.entry(for: key), provider == selected else { return nil }
        let openings = entry.spans.filter { $0.kind == "intro" }
        guard openings.count == 1, let start = openings[0].startMs, let end = openings[0].endMs,
              start >= 0, end > start, end <= owner.durationMilliseconds, (5_000...300_000).contains(end - start)
        else { return nil }
        return end
    }

    /// A qualifier corroborates the mounted coordinates. It must never supply missing metadata.
    fileprivate static func title(_ raw: String, season: Int?, episode: Int?) -> String? {
        guard raw.utf8.count <= 48 else { return nil }
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        let id = parts.prefix(raw.hasPrefix("tt") ? 1 : 2).joined(separator: ":")
        guard supports(metaId: id) else { return nil }
        // AniSkip has no season parameter. A special or later season needs a separate mapping
        // before its local number can identify the same timeline as a MAL episode.
        if AniSkipService.supports(metaId: id), let season, season != 1 { return nil }
        if raw == id { return id }
        guard let episode, episode > 0 else { return nil }
        if let season, raw == "\(id):\(season):\(episode)" { return id }
        return AniSkipService.supports(metaId: id) && raw == "\(id):\(episode)" ? id : nil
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
        guard let id = title(imdbId, season: season, episode: episode) else { return [] }
        if AniSkipService.supports(metaId: id) {
            return await AniSkipService.candidates(metaId: id, episode: episode, durationSeconds: durationSeconds)
        }
        guard (season == nil) == (episode == nil) else { return [] }
        if !id.hasPrefix("tt") {
            guard provider != "skipdb" else { return [] }
            return await theIntroDB(imdbId: id, season: season, episode: episode, durationSeconds: durationSeconds)
        }
        async let vortx   = vortxSkip(imdbId: id, season: season, episode: episode, durationSeconds: durationSeconds)
        async let custom  = customSkip(imdbId: id, season: season, episode: episode, durationSeconds: durationSeconds)
        let crowd: [SegmentCandidate]
        switch provider {
        case "skipdb":
            crowd = await skipDB(imdbId: id, season: season, episode: episode, durationSeconds: durationSeconds)
        case "both":
            async let introdb = theIntroDB(imdbId: id, season: season, episode: episode, durationSeconds: durationSeconds)
            async let skipdb  = skipDB(imdbId: id, season: season, episode: episode, durationSeconds: durationSeconds)
            crowd = await introdb + skipdb
        default: // "theintrodb"
            crowd = await theIntroDB(imdbId: id, season: season, episode: episode, durationSeconds: durationSeconds)
        }
        return (await vortx) + crowd + (await custom)
    }

    /// The worker accepts a title key only. Never share a local hit or miss between different runtimes.
    static func vortxCacheKey(imdbId: String, season: Int?, episode: Int?, durationSeconds: Double) -> String {
        let cut = SkipDBLookup.cutMilliseconds(durationSeconds).map(String.init) ?? "none"
        let coordinates = season.flatMap { s in episode.map { "\(s):\($0)" } } ?? "none:none"
        return "vortx:v2:\(imdbId):\(coordinates):\(cut)"
    }

    // Earlier parsers discarded post-credit scenes, even when the same entry retained credits.
    // Refresh only that exact row on use. Offline, preserve the old buttons but never automate the tail.
    private static func cached(_ key: String, duration: Double, confidence: Double = 0.9, direct: Bool = false,
                               fetch: () async throws -> SkipTimestampStore.Entry?) async -> [SegmentCandidate] {
        let cache = SkipTimestampStore.shared
        let revision = await cache.revision(for: key)
        let prior = await cache.entry(for: key)
        if let prior, prior.storyAware == true, !prior.spans.contains(where: \.invalidStory) {
            if !direct { log.info("Skip cache hit: \(prior.spans.count, privacy: .public) spans") }
            return candidates(from: prior.spans, duration: duration, confidence: confidence, direct: direct)
        }
        do {
            if let entry = try await fetch() {
                // An uncertain tail leaves unrelated, verified opening cues available.
                if entry.spans.contains(where: \.invalidStory) {
                    guard !Task.isCancelled, await cache.entry(for: key) == prior,
                          await cache.revision(for: key) == revision else { return [] }
                    let valid = entry.spans.filter { !$0.invalidStory }
                    let spans = valid.isEmpty ? prior?.spans ?? [] : valid
                    return candidates(from: spans, duration: duration, confidence: confidence,
                                      direct: direct && !valid.isEmpty) + [.incompleteCache]
                }
                guard !Task.isCancelled, await cache.store(entry, for: key, ifUnchanged: revision) else { return [] }
                return candidates(from: entry.spans, duration: duration, confidence: confidence, direct: direct)
            }
        } catch {
            log.info("Skip provider transport or response failure")
        }
        guard !Task.isCancelled, let prior, await cache.entry(for: key) == prior,
              await cache.revision(for: key) == revision else { return [] }
        return candidates(from: prior.spans, duration: duration, confidence: confidence) + [.incompleteCache]
    }

    /// Layer 2 (primary): our self-hosted, keyless skip.vortx.tv worker.
    private static func vortxSkip(imdbId: String, season: Int?, episode: Int?,
                                  durationSeconds: Double) async -> [SegmentCandidate] {
        guard imdbId.range(of: #"^tt\d{7,8}$"#, options: .regularExpression) != nil else { return [] }
        let key = vortxCacheKey(imdbId: imdbId, season: season, episode: episode, durationSeconds: durationSeconds)
        return await cached(key, duration: durationSeconds, confidence: 0.95) {
            let lookup: String
            if let season, let episode {
                lookup = "imdb:\(imdbId):\(season):\(episode)"
            } else {
                lookup = "imdb:\(imdbId)"
            }
            guard var components = URLComponents(string: "https://skip.vortx.tv/skip") else { return nil }
            components.queryItems = [URLQueryItem(name: "key", value: lookup)]
            guard let url = components.url else { return nil }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.timeoutInterval = 5
            VortXEdgeAuth.sign(&request)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                log.info("VortX skip non-200")
                return nil
            }
            let media = try JSONDecoder().decode(VortXSkipResponse.self, from: data)
            log.info("\(media.spans.count, privacy: .public) spans from VortX")
            return .init(fetchedAt: Date(), spans: media.spans)
        }
    }

    /// Layer 2a: TheIntroDB crowd spans (any media, keyed by imdb/tmdb/tvdb id).
    private static func theIntroDB(imdbId: String, season: Int?, episode: Int?,
                                   durationSeconds: Double) async -> [SegmentCandidate] {
        guard let lookup = TheIntroDBV4.lookup(metaId: imdbId, season: season, episode: episode,
                                              durationSeconds: durationSeconds) else { return [] }
        return await cached(lookup.cacheKey, duration: durationSeconds) {
            var request = URLRequest(url: lookup.url)
            request.timeoutInterval = 5
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            switch try TheIntroDBV4.read(statusCode: http.statusCode, data: data) {
            case .notFound:
                return .miss()
            case .media(let spans):
                let stored = spans.map { StoredSpan(kind: $0.kind, startMs: $0.startMs, endMs: $0.endMs) }
                return .init(fetchedAt: Date(), spans: stored)
            case .episodeList, .versions:
                log.info("TheIntroDB v4 returned a non-timestamp response")
                return nil
            case .httpFailure(let status):
                // Invalid requests, throttling, and outages are not missing media. Never retry on v3.
                log.info("TheIntroDB v4 HTTP \(status, privacy: .public)")
                return nil
            }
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
        return await cached(lookup.cacheKey, duration: durationSeconds, direct: true) {
            let base = customBase ?? "https://api.skipdb.tv"
            guard var components = URLComponents(string: base + "/api/segments") else { return nil }
            components.queryItems = lookup.queryItems
            guard let url = components.url else { return nil }

            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.timeoutInterval = 5
            if let apiKey {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            // No VortXEdgeAuth.sign here: skipdb.tv and the custom mirror are third-party hosts.
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 404 { return .miss() }
            guard http.statusCode == 200 else { return nil }
            let media = try JSONDecoder().decode(SkipDBResponse.self, from: data)
            // Legacy mirrors may omit the echo. An explicit mismatch is neither a hit nor a cached miss.
            if let title = media.imdbId, title != imdbId { return nil }
            if let coordinates = media.coordinates, coordinates.season != season || coordinates.episode != episode { return nil }
            guard media.cacheable else { return nil }
            // Keep anonymous exact timings usable under the ordinary policy. Only an explicit
            // title and, for series, both coordinates can independently confirm the mounted file.
            var spans = media.spans
            if media.imdbId == imdbId && (episode == nil || media.coordinates != nil) {
                for index in spans.indices where spans[index].releaseMatched == true {
                    spans[index].identityConfirmed = true
                }
            }
            return .init(fetchedAt: Date(), spans: spans, introEstimateMs: media.introEstimateMs)
        }
    }

    static func supports(metaId: String) -> Bool {
        TheIntroDBV4.supports(metaId: metaId) || AniSkipService.supports(metaId: metaId)
    }

    private static func candidates(from spans: [StoredSpan], duration: Double,
                                   confidence: Double = 0.9, direct: Bool = false) -> [SegmentCandidate] {
        spans.compactMap { span in
            if span.kind == "post_credit" {
                guard let start = span.startMs, start >= 0 else { return nil }
                return .story(start: Double(start) / 1000, end: span.endMs.map { Double($0) / 1000 }, source: .crowdAPI)
            }
            guard let kind = SkipSegment.Kind(rawValue: span.kind) else { return nil }
            let start = span.startMs.map { Double($0) / 1000 } ?? 0          // null intro start = from 0
            let end = span.endMs.map { Double($0) / 1000 } ?? duration       // null credits end = to end of file
            return SegmentCandidate(kind: kind, start: start, end: end, source: .crowdAPI,
                                    confidence: min(span.confidence ?? confidence, confidence),
                                    releaseMatched: direct && span.releaseMatched == true && duration > 0 &&
                                        start >= 0 && end <= duration && span.endMs != nil,
                                    identityConfirmed: direct && span.identityConfirmed == true)
        }
    }

    /// Direct SkipDB timings have already been adjusted by the provider. Validate each span independently.
    private struct SkipDBResponse: Decodable {
        private enum Key: String, CodingKey {
            case imdb_id, season, episode, segments, intro_length_estimate_ms
            case intro, recap, outro, preview, post_credit, start_ms, end_ms, match, confidence
        }
        let imdbId: String?
        let coordinates: (season: Int?, episode: Int?)?
        let spans: [StoredSpan]
        let introEstimateMs: Int?
        let cacheable: Bool

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: Key.self)
            imdbId = root.contains(.imdb_id) ? try root.decode(String.self, forKey: .imdb_id) : nil
            if root.contains(.season) || root.contains(.episode) {
                coordinates = (try root.decode(Int?.self, forKey: .season), try root.decode(Int?.self, forKey: .episode))
            } else {
                coordinates = nil
            }
            let segments = try root.nestedContainer(keyedBy: Key.self, forKey: .segments)
            var malformed = false
            var accepted: [StoredSpan] = []
            for key in [Key.intro, .recap, .outro, .preview, .post_credit] where segments.contains(key) {
                do {
                    if try segments.decodeNil(forKey: key) { continue }
                    let span = try segments.nestedContainer(keyedBy: Key.self, forKey: key)
                    if key == .post_credit, (try? span.decode(String.self, forKey: .match)) == "out-of-range" { continue }
                    let start = try span.decode(Int32.self, forKey: .start_ms)
                    let end = try span.decodeIfPresent(Int32.self, forKey: .end_ms)
                    // Missing evidence is legacy. Explicit null or an unexpected type invalidates this span.
                    let match = span.contains(.match) ? try span.decode(String.self, forKey: .match) : "agnostic"
                    let score = span.contains(.confidence) ? try span.skipDBConfidence(forKey: .confidence) : 0.9
                    guard ["exact", "shifted", "agnostic", "out-of-range"].contains(match) else {
                        if key == .post_credit { accepted.append(.unreadableStory) }
                        malformed = true
                        continue
                    }
                    guard match != "out-of-range" else { continue }
                    let kind = key == .outro ? "credits" : key.rawValue
                    accepted.append(StoredSpan(kind: kind, startMs: Int(start), endMs: end.map(Int.init),
                                               confidence: score, releaseMatched: match == "exact"))
                } catch {
                    if key == .post_credit { accepted.append(.unreadableStory) }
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
    /// `post_credit` only protects playback.
    private struct VortXSkipResponse: Decodable {
        private enum Key: String, CodingKey {
            case segments, intro, recap, outro, preview, post_credit, start_ms, end_ms
        }
        let spans: [StoredSpan]

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: Key.self)
            let segments = try root.nestedContainer(keyedBy: Key.self, forKey: .segments)
            var accepted: [StoredSpan] = []
            var malformed = false
            for key in [Key.intro, .recap, .outro, .preview, .post_credit] where segments.contains(key) {
                do {
                    if try segments.decodeNil(forKey: key) { continue }
                    let span = try segments.nestedContainer(keyedBy: Key.self, forKey: key)
                    let start = try span.decode(Int32.self, forKey: .start_ms)
                    let end = try span.decodeIfPresent(Int32.self, forKey: .end_ms)
                    accepted.append(StoredSpan(kind: key == .outro ? "credits" : key.rawValue,
                                               startMs: Int(start), endMs: end.map(Int.init)))
                } catch {
                    if key == .post_credit { accepted.append(.unreadableStory) }
                    malformed = true
                }
            }
            // Keep a valid story even if an unrelated opening is malformed. Only an actual miss is cacheable.
            if malformed && accepted.isEmpty {
                throw DecodingError.dataCorruptedError(forKey: .segments, in: root, debugDescription: "Invalid skip markers")
            }
            spans = accepted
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
    // Keep a failed scene parse distinct from an absent scene until the read has been assessed.
    static let unreadableStory = StoredSpan(kind: "post_credit", startMs: nil, endMs: nil)
    var invalidStory: Bool {
        guard kind == "post_credit" else { return false }
        guard let startMs, startMs >= 0 else { return true }
        return endMs.map { $0 <= startMs } ?? false
    }

    let kind: String
    let startMs: Int?
    let endMs: Int?
    var confidence: Double? = nil
    var releaseMatched: Bool? = nil   // Absent in older rows. Never upgrade an estimate on replay.
    var identityConfirmed: Bool? = nil   // Older caches cannot provide strict corroboration.
}

/// Tiny disk cache for crowd skip timestamps: hits live 14 days, misses 1 day (the database grows,
/// so a missing title is worth re-asking tomorrow but not every single play).
actor SkipTimestampStore {
    static let shared = SkipTimestampStore()

    struct Entry: Codable, Equatable {
        let fetchedAt: Date
        let spans: [StoredSpan]
        var introEstimateMs: Int? = nil         // intro_length_estimate_ms from SkipDB (nil = not set or no data)
        var storyAware: Bool? = true            // An absent field decodes as a pre-scene entry.
        static func miss() -> Entry { Entry(fetchedAt: Date(), spans: [], introEstimateMs: nil) }
    }

    // Keep the original JSON object for small caches. Larger ones use the same format per page.
    private static let single = -1
    private var pages: [Int: [String: Entry]] = [:]
    // Only explicit edits need a revision. A late lookup must not undo an accepted submission.
    private var edits: [String: UUID] = [:]

    func revision(for key: String) -> UUID? { edits[key] }

    func store(_ entry: Entry, for key: String, ifUnchanged revision: UUID?) -> Bool {
        guard edits[key] == revision else { return false }
        store(entry, for: key)
        return true
    }

    private var fileURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("skip-timestamps.json")
    }

    func entry(for key: String) -> Entry? {
        let id = page(for: key)
        guard let entry = pages[id]?[key] else { return nil }
        guard Self.fresh(entry, at: Date()) else { return nil }
        return entry
    }

    /// Hits live 14 days; misses (empty spans) 1 day, since the databases grow and a missing title is
    /// worth re-asking tomorrow but not every play.
    private static func ttl(for entry: Entry) -> TimeInterval {
        entry.spans.isEmpty ? 86_400 : 14 * 86_400
    }

    private static func fresh(_ entry: Entry, at now: Date) -> Bool {
        let age = now.timeIntervalSince(entry.fetchedAt)
        return age >= 0 && age < ttl(for: entry)
    }

    func store(_ entry: Entry, for key: String) {
        put(entry, for: key)
    }

    func introEstimate(for key: String?) -> Int? {
        guard let key else { return nil }
        return entry(for: key)?.introEstimateMs
    }

    func invalidate(for key: String) {
        edits[key] = UUID()
        put(nil, for: key)
    }

    /// Isolate damaged cache rows. A direct cache hit must still carry the evidence we accepted on the wire.
    private struct DiskRow: Decodable {
        private enum Key: String, CodingKey { case fetchedAt, spans, introEstimateMs, storyAware, kind, startMs, endMs, confidence, releaseMatched, identityConfirmed }
        let entry: Entry?

        init(from decoder: Decoder) {
            let key = decoder.codingPath.last?.stringValue ?? ""
            guard key.hasPrefix("skipdb:v3:") || key.hasPrefix("customskip:v3:") ||
                  key.hasPrefix("skipdb:v2:") || key.hasPrefix("customskip:v2:") else {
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
                        let kind = try row.decode(String.self, forKey: .kind)
                        guard kind == "post_credit" || SkipSegment.Kind(rawValue: kind) != nil else { continue }
                        let start = try row.decode(Int32.self, forKey: .startMs)
                        let end = try row.decodeIfPresent(Int32.self, forKey: .endMs)
                        let confidence = try row.skipDBConfidence(forKey: .confidence)
                        spans.append(StoredSpan(kind: kind, startMs: Int(start), endMs: end.map(Int.init),
                                                confidence: confidence, releaseMatched: try? row.decode(Bool.self, forKey: .releaseMatched),
                                                identityConfirmed: try? row.decode(Bool.self, forKey: .identityConfirmed)))
                    } catch { continue }
                }
                guard items.currentIndex == 0 || !spans.isEmpty else { entry = nil; return }
                let estimate = try? fields.decode(Int32.self, forKey: .introEstimateMs)
                entry = Entry(fetchedAt: date, spans: spans,
                              introEstimateMs: estimate.flatMap { $0 >= 0 ? Int($0) : nil },
                              storyAware: try? fields.decode(Bool.self, forKey: .storyAware))
            } catch {
                entry = nil
            }
        }
    }

    private var partsURL: URL { fileURL.appendingPathExtension("parts") }

    // The bucket must be stable across launches. Swift's hashValue is process-specific.
    private func part(for key: String) -> Int {
        let hash = key.utf8.reduce(UInt32(0)) { ($0 &* 31) &+ UInt32($1) }
        return Int((hash ^ (hash >> 16)) & 63)
    }

    private func read(_ url: URL) -> [String: Entry] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: DiskRow].self, from: data) else { return [:] }
        let now = Date()
        return decoded.compactMapValues(\.entry).filter { Self.fresh($0.value, at: now) }
    }

    private func page(for key: String) -> Int {
        if pages.isEmpty, (try? partsURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
            pages[Self.single] = read(fileURL)
            _ = splitIfNeeded()
        }
        if pages[Self.single] != nil { return Self.single }
        let id = part(for: key)
        if pages[id] == nil { pages[id] = read(partsURL.appendingPathComponent("\(id).json")) }
        return id
    }

    private func put(_ entry: Entry?, for key: String) {
        let id = page(for: key)
        pages[id]?[key] = entry
        let now = Date()
        let live = pages[id, default: [:]].filter { Self.fresh($0.value, at: now) }
        pages[id] = live
        if id == Self.single && splitIfNeeded() { return }
        let target = id == Self.single ? fileURL : partsURL.appendingPathComponent("\(id).json")
        // The system may purge this cache directory while the actor is still alive.
        try? Foundation.FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                           withIntermediateDirectories: true)
        try? JSONEncoder().encode(live).write(to: target, options: .atomic)
    }

    // Publish a complete directory in one same-volume rename. Before that rename the old file
    // wins. Afterwards only the directory is authoritative, even if removal of the old file failed.
    private func splitIfNeeded() -> Bool {
        guard let rows = pages[Self.single], rows.count > 512 else { return false }
        var split: [Int: [String: Entry]] = [:]
        for (key, entry) in rows { split[part(for: key), default: [:]][key] = entry }
        let manager = Foundation.FileManager.default
        let staged = fileURL.appendingPathExtension("pending")
        do {
            if manager.fileExists(atPath: staged.path) { try manager.removeItem(at: staged) }
            try manager.createDirectory(at: staged, withIntermediateDirectories: false)
            for (id, page) in split {
                try JSONEncoder().encode(page).write(to: staged.appendingPathComponent("\(id).json"), options: .atomic)
            }
            try manager.moveItem(at: staged, to: partsURL)
        } catch {
            try? manager.removeItem(at: staged)
            return false
        }
        pages = split
        try? manager.removeItem(at: fileURL)
        return true
    }
}

/// Layer 2b: AniSkip (api.aniskip.com), the anime-specialized opening/ending/recap timestamp database
/// the desktop anime players use. Keyed by MAL id + episode, which TheIntroDB is not, so it fills the
/// gap for the `kitsu:` / `mal:` ids anime add-ons hand out. Fail-soft throughout: an unmapped id, a
/// 404, or a network error just yields [], and the SegmentResolver clamps whatever comes back.
enum AniSkipService {
    private static let log = Logger(subsystem: "com.stremiox.app", category: "skiptimes")

    private static func positiveID(_ value: String) -> Int? {
        guard (1...10).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int32(value), number > 0 else { return nil }
        return Int(number)
    }

    static func supports(metaId: String) -> Bool {
        guard metaId.hasPrefix("mal:") || metaId.hasPrefix("kitsu:") else { return false }
        return positiveID(String(metaId.dropFirst(metaId.hasPrefix("mal:") ? 4 : 6))) != nil
    }

    static func candidates(metaId: String, episode: Int?, durationSeconds: Double) async -> [SegmentCandidate] {
        guard durationSeconds > 0, let length = Int(exactly: durationSeconds.rounded(.towardZero)),
              let episode, (1...10000).contains(episode), supports(metaId: metaId), !Task.isCancelled,
              let mal = await malId(for: metaId), !Task.isCancelled else { return [] }
        guard var components = URLComponents(string: "https://api.aniskip.com/v2/skip-times/\(mal)/\(episode)") else { return [] }
        components.queryItems = [
            URLQueryItem(name: "types[]", value: "op"),
            URLQueryItem(name: "types[]", value: "ed"),
            URLQueryItem(name: "types[]", value: "recap"),
            URLQueryItem(name: "episodeLength", value: String(length)),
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
            log.info("AniSkip decode failed")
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

    private static func malId(for metaId: String) async -> Int? {
        if metaId.hasPrefix("mal:") { return positiveID(String(metaId.dropFirst(4))) }
        guard metaId.hasPrefix("kitsu:"), let kitsuId = positiveID(String(metaId.dropFirst(6))),
              let url = URL(string: "https://kitsu.io/api/edge/anime/\(kitsuId)/mappings") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue("application/vnd.api+json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: request),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = obj["data"] as? [[String: Any]] else { return nil }
        var mapped: Int?
        for row in rows {
            guard let attrs = row["attributes"] as? [String: Any],
                  attrs["externalSite"] as? String == "myanimelist/anime" else { continue }
            guard let ext = attrs["externalId"] as? String, let id = positiveID(ext),
                  mapped == nil || mapped == id else { return nil }
            mapped = id
        }
        return mapped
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

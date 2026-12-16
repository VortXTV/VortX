import Combine
import Foundation

/// TorBox SEARCH-as-a-source: a lightweight client for `search-api.torbox.app` (a PUBLIC, IP-rate-limited
/// search index, SEPARATE from the account API `api.torbox.app`). For the current title's imdb id it pulls
/// both usenet and torrent results and turns them into extra `CoreStream`s that MERGE into the source list
/// the user sees, so a user with a TorBox key gets usenet AND torrent sources with NO usenet/torrent
/// add-on installed.
///
/// GATED on a TorBox key (`DebridKeys.isConfigured(.torBox)`): with no key the whole feature no-ops (no
/// fetch, no extra sources). The key is passed to lift the rate limits where the API accepts it. FAIL-SOFT:
/// any error/timeout yields no extra sources and no user-visible failure. It never blocks the normal add-on
/// stream load; a detail view fetches it in parallel and appends the result when it arrives (the same
/// async-contribution shape as `DebridCacheAwareness`).
///
/// NO referral / partnership code: these are the user's own search results against the public index, not a
/// VortX-curated list.

// MARK: - Client

enum TorBoxSearch {
    private static let base = "https://search-api.torbox.app"
    /// One session for every search: a per-request session never reused its connection or DNS answer and
    /// left a session object behind on each call.
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        return URLSession(configuration: cfg)
    }()

    /// Why a completed search attempt did not produce a usable response. This stays distinct from an
    /// empty result: an empty 2xx response is a cacheable answer, while any of these failures must be
    /// retried and reported to the provider circuit breaker.
    enum Failure: Equatable, Sendable {
        case httpStatus(Int)
        case network(URLError.Code)
        case transport
        case decode

        /// The search host does not resolve. Unlike a timeout or 5xx, an immediate retry cannot help.
        var isHostUnresolvable: Bool {
            if case let .network(code) = self { return code == .cannotFindHost || code == .dnsLookupFailed }
            return false
        }

        fileprivate var circuitReason: ProviderCircuitBreaker.FailureReason {
            switch self {
            case let .httpStatus(code):
                .httpStatus(code)
            case let .network(code):
                .network(code)
            case .transport:
                .network(.unknown)
            case .decode:
                .other("decode")
            }
        }

        fileprivate var logLabel: String {
            switch self {
            case let .httpStatus(code): "http \(code)"
            case let .network(code): "network \(code.rawValue)"
            case .transport: "transport"
            case .decode: "decode"
            }
        }
    }

    typealias Result = (streams: [CoreStream], failure: Failure?)

    /// One usenet result parsed from the search index into a playable `CoreStream` (nzb link + optional
    /// pick regex), plus torrent results (infoHash / magnet). Tolerant decoding: the index wraps items
    /// under `data.nzbs` / `data.torrents` (with fallbacks), and field names vary, so every field is
    /// optional and read defensively.
    struct Response: Decodable {
        let data: Payload?
        private enum Flags: String, CodingKey { case success, ok, error, errors, status }
        private enum Keys: String, CodingKey { case data, nzbs, torrents }
        private static func valid(_ decoder: Decoder) throws -> Bool {
            let flags = try decoder.container(keyedBy: Flags.self)
            for key in [Flags.success, .ok] where flags.contains(key) {
                guard (try? flags.decode(Bool.self, forKey: key)) == true else { return false }
            }
            if flags.contains(.error), try !flags.decodeNil(forKey: .error),
               (try? flags.decode(Bool.self, forKey: .error)) != false { return false }
            if flags.contains(.errors), try !flags.decodeNil(forKey: .errors) { return false }
            if flags.contains(.status), (try? flags.decode(Int.self, forKey: .status)) != 200 {
                guard let status = try? flags.decode(String.self, forKey: .status),
                      status == "success" || status == "ok" else { return false }
            }
            return true
        }
        let valid: Bool
        init(from decoder: Decoder) throws {
            valid = try Self.valid(decoder)
            data = try decoder.container(keyedBy: Keys.self).decodeIfPresent(Payload.self, forKey: .data)
        }
        struct Payload: Decodable {
            let nzbs: [Item]?
            let torrents: [Item]?
            let valid: Bool
            init(from decoder: Decoder) throws {
                valid = try Response.valid(decoder)
                let fields = try decoder.container(keyedBy: Keys.self)
                nzbs = try fields.decodeIfPresent([Item].self, forKey: .nzbs)
                torrents = try fields.decodeIfPresent([Item].self, forKey: .torrents)
            }
        }
        struct Item: Decodable {
            let hash: String?
            let rawTitle: String?
            let title: String?
            let magnet: String?
            let nzb: String?
            let link: String?
            let size: Int64?
            let seeders: Int?
            let age: String?
            let type: String?
            /// The index's own account cache-check result (`check_cache=true`), when it ran.
            let cached: Bool?
            let eligible: Bool

            enum CodingKeys: String, CodingKey {
                case hash, magnet, nzb, link, size, age, type, title, cached
                case url, externalUrl, ytId, nzbUrl, nzbUrls, fileIdx
                case servers, fileMustInclude, vortxProvider, behaviorHints, requestHeaders
                case rawTitle = "raw_title"
                case lastKnownSeeders = "last_known_seeders"
            }

            /// Field-tolerant decode: one bad field must not sink the whole response. `size` rides as a
            /// number OR a numeric string (the index coerces), and seeders is `last_known_seeders` with
            /// `-1` meaning unknown, so both are normalized here.
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                hash = (try? c.decodeIfPresent(String.self, forKey: .hash)) ?? nil
                rawTitle = (try? c.decodeIfPresent(String.self, forKey: .rawTitle)) ?? nil
                title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? nil
                magnet = (try? c.decodeIfPresent(String.self, forKey: .magnet)) ?? nil
                nzb = (try? c.decodeIfPresent(String.self, forKey: .nzb)) ?? nil
                link = (try? c.decodeIfPresent(String.self, forKey: .link)) ?? nil
                if let n = (try? c.decodeIfPresent(Int64.self, forKey: .size)) ?? nil {
                    size = n
                } else if let d = (try? c.decodeIfPresent(Double.self, forKey: .size)) ?? nil {
                    size = Int64(exactly: d.rounded(.towardZero))
                } else if let s = (try? c.decodeIfPresent(String.self, forKey: .size)) ?? nil {
                    size = Int64(s)
                } else {
                    size = nil
                }
                let known = (try? c.decodeIfPresent(Int.self, forKey: .lastKnownSeeders)) ?? nil
                seeders = (known ?? -1) >= 0 ? known : nil
                age = (try? c.decodeIfPresent(String.self, forKey: .age)) ?? nil
                type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? nil
                cached = (try? c.decodeIfPresent(Bool.self, forKey: .cached)) ?? nil
                let otherRoutes: [CodingKeys] = [.url, .nzb, .link, .externalUrl, .ytId, .nzbUrl, .nzbUrls, .fileIdx,
                                                 .servers, .fileMustInclude, .vortxProvider, .behaviorHints, .requestHeaders]
                func present(_ key: CodingKeys) -> Bool {
                    c.contains(key) && (try? c.decodeNil(forKey: key)) != true
                }
                eligible = try Response.valid(decoder) && !otherRoutes.contains(where: present)
                    && (!present(.type) || type == "torrent") && (!present(.magnet) || magnet != nil)
            }
        }
    }

    /// URL equality alone cannot distinguish a redirect chain or a cached response.
    /// Unknown transport history is fine for playback, but never for a waiting filter.
    private final class SearchDelivery: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var direct = false
        var fromNetwork: Bool { lock.withLock { direct } }
        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            let single = metrics.redirectCount == 0 && metrics.transactionMetrics.count == 1 &&
                metrics.transactionMetrics.first?.resourceFetchType == .networkLoad
            lock.withLock { direct = single }
        }
    }

    /// Fetch usenet + torrent search results for an imdb id and flatten to extra streams. A legitimate empty
    /// 2xx answer remains distinct from HTTP, network, transport, and decode failures so only the former may
    /// enter the session cache. `apiKey` lifts the anonymous rate limit (0/min: keyless requests always 429).
    /// `season`/`episode` scope a series fetch to one episode; nil for movies.
    /// Combined usenet + torrent results. A failure is surfaced only when neither leg produced usable rows:
    /// those partial rows remain useful and may be cached, while an all-empty failure remains retryable.
    static func streams(imdbId: String, season: Int? = nil, episode: Int? = nil, apiKey: String) async -> Result {
        guard imdbId.hasPrefix("tt") else { return ([], nil) }
        async let usenet = fetch(kind: "usenet", imdbId: imdbId, season: season, episode: episode, apiKey: apiKey)
        async let torrents = fetch(kind: "torrents", imdbId: imdbId, season: season, episode: episode, apiKey: apiKey)
        let (u, t) = await (usenet, torrents)
        let combined = u.streams + t.streams
        guard combined.isEmpty else {
            // A completed leg that supplied rows is useful even when its sibling failed. Preserve those rows
            // and treat the contribution as successful rather than poisoning the title cache.
            return (combined, nil)
        }
        // A rate limit must win over an ordinary sibling failure because it describes an account-wide cooldown.
        let failures = [u.failure, t.failure].compactMap { $0 }
        let failure = failures.first { if case .httpStatus(429) = $0 { return true }; return false }
            ?? failures.first
        return ([], failure)
    }

    /// One `GET /{kind}/imdb_id:{id}` call, bounded and fail-soft. The id-type prefix must be `imdb_id:`
    /// (the index's IdType name); `imdb:` is unknown to it and returns nothing, which made every search
    /// come back empty. Auth is the Bearer header ONLY (the JSON endpoints take no `apikey` query param,
    /// and the key must not ride in URLs anyway); anonymous requests are hard-429'd by the index.
    /// `check_cache=true` asks the index to flag which results the user's own account already has cached.
    private static func fetch(kind: String, imdbId: String, season: Int?, episode: Int?, apiKey: String) async -> Result {
        var comps = URLComponents(string: "\(base)/\(kind)/imdb_id:\(imdbId)")
        var query = [
            URLQueryItem(name: "metadata", value: "false"),
            URLQueryItem(name: "check_cache", value: "true"),
        ]
        if let season { query.append(URLQueryItem(name: "season", value: String(season))) }
        if let episode { query.append(URLQueryItem(name: "episode", value: String(episode))) }
        comps?.queryItems = query
        guard let url = comps?.url else { return ([], .decode) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        let delivery = SearchDelivery()
        do {
            (data, response) = try await session.data(for: req, delegate: delivery)
        } catch let error as URLError {
            return ([], .network(error.code))
        } catch {
            // Offline, DNS/TLS failures, and timeouts have no valid HTTP answer and must never cache as empty.
            return ([], .transport)
        }
        guard let code = (response as? HTTPURLResponse)?.statusCode else { return ([], .transport) }
        // 429 = over the TorBox scraper allowance (the account's daily search cooldown). The index returns
        // "Rate limit exceeded: 0 per 1 minute" for EVERY search until the cooldown resets (~24h), so surface
        // it as a distinct signal instead of an empty "no results" the caller can't tell apart.
        if code == 429 { return ([], .httpStatus(429)) }
        guard (200...299).contains(code) else { return ([], .httpStatus(code)) }
        let checked = kind == "torrents" && code == 200 && delivery.fromNetwork && response.url == url &&
            !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            imdbId.count > 2 && imdbId.utf8.dropFirst(2).allSatisfy { (48...57).contains($0) } &&
            ((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Age") ?? "0") == "0"
        guard let rows = decodeStreams(data, imdbId: imdbId, checkedTorrents: checked) else { return ([], .decode) }
        return (rows, nil)
    }

    static func decodeStreams(_ data: Data, imdbId: String, checkedTorrents: Bool, now: Date = Date()) -> [CoreStream]? {
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else { return nil }
        var rows = (response.data?.nzbs ?? []).compactMap { stream(from: $0, imdbId: imdbId) }
        let checked = checkedTorrents && response.valid && response.data?.valid == true
        let clock = ISO8601DateFormatter()
        for item in response.data?.torrents ?? [] {
            guard var row = stream(from: item, imdbId: imdbId) else { continue }
            if checked, item.eligible, item.cached == false, let hash = item.hash,
               hash.utf8.count == 40, hash.allSatisfy({ $0.isASCII && $0.isHexDigit }), hash.contains(where: { $0 != "0" }),
               row.infoHash == hash.lowercased(), consistentMagnet(item.magnet, hash: hash) {
                if let seeds = item.seeders, seeds <= 1_000_000 { row.waitingSeeders = seeds }
                row.waitingAgeSeconds = item.age.flatMap { ageSeconds($0, now: now, clock: clock) }
                if row.waitingSeeders != nil || row.waitingAgeSeconds != nil { row.waitingObservedAt = now }
            }
            rows.append(row)
        }
        return rows
    }

    private static func consistentMagnet(_ value: String?, hash: String) -> Bool {
        guard let value else { return true }
        guard value.utf8.count <= 8192, value.lowercased().hasPrefix("magnet:?"), !value.contains("#"),
              let items = URLComponents(string: value)?.queryItems else { return false }
        let topics = items.filter { $0.name.lowercased() == "xt" }
        return topics.count == 1 && topics.first?.value?.lowercased() == "urn:btih:" + hash.lowercased()
    }

    // The index also emits relative labels and numbers with no unit. Neither can prove age.
    private static let duration = try? NSRegularExpression(
        pattern: #"^P(?:([0-9]{1,8})D)?(?:T(?:([0-9]{1,8})H)?(?:([0-9]{1,8})M)?(?:([0-9]{1,10})S)?)?$"#)
    private static func ageSeconds(_ value: String, now: Date, clock: ISO8601DateFormatter) -> Int? {
        guard !value.isEmpty, value.utf8.count <= 48 else { return nil }
        if value.hasPrefix("P") {
            let range = NSRange(value.startIndex..., in: value)
            guard value != "P", !value.hasSuffix("T"),
                  let match = duration?.firstMatch(in: value, range: range), match.range == range else { return nil }
            var seconds = 0
            for (i, unit) in [86_400, 3_600, 60, 1].enumerated() {
                if let part = Range(match.range(at: i + 1), in: value), let count = Int(value[part]) {
                    seconds += count * unit
                }
            }
            return Double(seconds) < now.timeIntervalSince1970 ? seconds : nil
        }
        guard let date = clock.date(from: value), clock.string(from: date) == value,
              date.timeIntervalSince1970 > 0, date <= now else { return nil }
        return Int(now.timeIntervalSince(date))
    }

    /// Build a `CoreStream` from one search item. Usenet vs torrent is discriminated by the index's own
    /// `type` field / the presence of an nzb link, NEVER by hash-emptiness: EVERY item carries a non-empty
    /// `hash` (for usenet it is the NZB md5, TorBox's usenet cache key), so keying usenet on an empty hash
    /// mis-mapped every usenet result into a bogus torrent with an md5 "infohash". A usenet item maps to a
    /// usenet stream (`nzbUrl`); a torrent item maps to a raw torrent (`infoHash` + `sources` trackers from
    /// the magnet). Items with neither identity are dropped.
    private static func stream(from item: Response.Item, imdbId: String) -> CoreStream? {
        let displayName = [item.rawTitle, item.title].compactMap { $0 }.first {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } ?? "TorBox Search"
        let sizeSuffix = item.size.map { " · \(byteSize($0))" } ?? ""
        // The index's own cache-check (`check_cache=true`): a text marker so `StreamRanking.isCached`
        // lights the ⚡ badge + within-tier cache bonus with no extra provider round trip.
        let cachedSuffix = item.cached == true ? " · ⚡ Cached" : ""

        // USENET: typed usenet by the index, or carrying an nzb link.
        if (item.type ?? "").lowercased() == "usenet" || (item.nzb ?? "").isEmpty == false {
            guard let nzb = (item.nzb ?? item.link), !nzb.isEmpty, nzb.lowercased().hasPrefix("http") else { return nil }
            let desc = "TorBox Usenet\(sizeSuffix)\(cachedSuffix)"
            // Carry the index's authoritative NZB md5 so the usenet cache-check / resolve poll can key on
            // it (md5-of-the-link-string is only a fallback guess that misses for index-served nzbs).
            let marker = item.hash.flatMap { $0.isEmpty ? nil : ["usenethash:" + $0.lowercased()] }
            return make(name: "📰 " + displayName, description: desc, nzbUrl: nzb, sources: marker)
        }

        // TORRENT: an infohash (or a magnet we can pull one from).
        if let hash = torrentHash(item), !hash.isEmpty {
            let seeders = item.seeders.map { " · 👤 \($0)" } ?? ""
            let desc = "TorBox Search\(sizeSuffix)\(seeders)\(cachedSuffix)"
            let magnet = item.magnet
            let trackers = magnet.map { magnetTrackers($0) } ?? []
            return make(name: displayName, description: desc, infoHash: hash.lowercased(), sources: trackers.isEmpty ? nil : trackers)
        }
        return nil
    }

    /// A torrent item's infohash: the explicit `hash`, else parsed from the magnet `xt=urn:btih:`.
    private static func torrentHash(_ item: Response.Item) -> String? {
        if let h = item.hash, !h.isEmpty { return h }
        guard let magnet = item.magnet,
              let range = magnet.range(of: "btih:", options: .caseInsensitive) else { return nil }
        let after = magnet[range.upperBound...]
        let hex = after.prefix { $0.isHexDigit }
        return hex.isEmpty ? nil : String(hex)
    }

    /// `tracker:`-prefixed trackers from a magnet's `tr=` params, in the shape `DebridResolve.magnet`
    /// expects on `CoreStream.sources` (the same convention the resolve path reads).
    private static func magnetTrackers(_ magnet: String) -> [String] {
        guard let comps = URLComponents(string: magnet) else { return [] }
        return (comps.queryItems ?? []).filter { $0.name == "tr" }.compactMap {
            $0.value.flatMap { "tracker:" + $0 }
        }
    }

    private static func byteSize(_ bytes: Int64) -> String {
        let fmt = ByteCountFormatter()
        fmt.countStyle = .binary
        return fmt.string(fromByteCount: bytes)
    }

    /// Build a `CoreStream` via JSON decode so it tracks the struct's own (all-optional) field set with no
    /// manual memberwise init, the same technique `CoreMetaItem.placeholder` uses.
    private static func make(name: String, description: String, nzbUrl: String? = nil,
                             infoHash: String? = nil, sources: [String]? = nil) -> CoreStream? {
        var json: [String: Any] = ["name": name, "description": description]
        if let nzbUrl { json["nzbUrl"] = nzbUrl }
        if let infoHash { json["infoHash"] = infoHash }
        if let sources { json["sources"] = sources }
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(CoreStream.self, from: data)
    }
}

// MARK: - Per-view contributor

/// A per-detail-view `@StateObject` that fetches TorBox search results for the current title and publishes
/// them as an extra source group to MERGE into the list (mirrors `DebridCacheAwareness`'s shape). Gated on
/// a TorBox key; no key = no fetch = empty group = the list is unchanged. De-dups by imdb id so a re-render
/// of the same title does not re-hit the index.
@MainActor
final class TorBoxSearchSource: ObservableObject {
    typealias SearchResult = TorBoxSearch.Result
    typealias FetchStreams = (SourceIndexIdentity.PublicationTarget, String) async -> SearchResult
    typealias KeyGate = @MainActor () -> Bool
    typealias KeyProvider = @MainActor () -> String
    typealias RecordFailure = (TorBoxSearch.Failure) async -> Void
    typealias RecordSuccess = () async -> Void

    /// The extra streams from the search index, ready to merge. Empty until a fetch completes (and always
    /// with no TorBox key). One group so the source list shows a single "TorBox Search" section.
    @Published private(set) var streams: [CoreStream] = [] {
        didSet {
            epoch &+= 1
            // Search has one torrent response per title. Index it once, outside row rendering.
            checkedCounts.removeAll(keepingCapacity: true)
            checkedAt = nil
            var seen = Set<String>()
            for row in streams {
                guard let hash = row.infoHash?.lowercased() else { continue }
                guard seen.insert(hash).inserted else {
                    checkedCounts.removeValue(forKey: hash)
                    continue
                }
                guard let count = row.waitingSeeders, (1...1_000_000).contains(count),
                      let time = row.waitingObservedAt,
                      confirmedAt[hash].map({ $0 < time }) ?? true else { continue }
                checkedAt = min(time, checkedAt ?? time)
                checkedCounts[hash] = count
            }
        }
    }
    private var checkedCounts: [String: Int] = [:]
    private var checkedAt: Date?

    // Remember a later account hit across episode changes. A hit supersedes only
    // older observations of its hash and never causes a search or a re-ranking.
    private var confirmedAt: [String: Date] = [:]
    func retireSwarmCounts(_ hits: Set<String>) {
        guard !hits.isEmpty, currentOwnerToken != nil else { return }
        let now = Date()
        confirmedAt = confirmedAt.filter { now.timeIntervalSince($0.value) < 120 }
        for hash in hits {
            confirmedAt[hash] = now
            checkedCounts.removeValue(forKey: hash)
        }
    }

    // Re-entering the picker or changing PIN / audience need not rotate the account.
    // The search cache keeps the original selection, including for in-flight requests.
    private struct Viewer: Equatable {
        let account: UUID
        let selection: UUID
    }
    private var selection = UUID()
    private var viewerSubscriptions = Set<AnyCancellable>()
    private var currentViewer: Viewer? {
        let store = ProfileStore.shared
        guard let id = store.activeID, !store.needsPicker, store.profiles.contains(where: { $0.id == id }),
              let account = LegacyWatchOwnership.captureApplicationEpoch() else { return nil }
        return Viewer(account: account, selection: selection)
    }
    private func retireViewer() {
        selection = UUID()
        if !checkedCounts.isEmpty { objectWillChange.send() }
    }

    /// The account search is the only issuer. Its session cache retains the original sample time.
    func currentSwarmCounts(now: Date = Date()) -> [String: Int] {
        guard let checkedAt, checkedAt <= now, now.timeIntervalSince(checkedAt) < 120,
              currentOwnerToken != nil, let key = shownKey, let viewer = cache[key]?.viewer,
              currentViewer == viewer else { return [:] }
        return checkedCounts
    }
    /// Monotonic epoch bumped whenever `streams` is REPLACED. `SourceListModel` folds this into its
    /// O(1) rebuild signature (a single Int compare instead of hashing the array).
    private(set) var epoch = 0
    /// The sealed target for the currently published rows. Merge authorization revalidates this target against
    /// the page resolution before any row can enter the visible list.
    private struct Owner: Equatable {
        let capture: CredentialScopeRegistry.Capture
        let revision: UInt64
        let profile: UUID?

        @MainActor static func current() -> Self? {
            let capture = CredentialScopeRegistry.shared.capture()
            guard capture.scope == DebridKeys.shared.owner else { return nil }
            return Self(capture: capture, revision: DebridKeys.shared.revision, profile: ProfileStore.shared.activeID)
        }
    }
    private var owner: Owner?
    private var ownerToken = UUID()
    private var targetForOwner: SourceIndexIdentity.PublicationTarget?
    /// Anonymous token only. Neither a credential nor a stable identity enters the ranking snapshot.
    var currentOwnerToken: UUID? {
        guard shownKey != nil, let owner, owner == Owner.current() else { return nil }
        return ownerToken
    }
    var publishedTarget: SourceIndexIdentity.PublicationTarget? {
        currentOwnerToken == nil ? nil : targetForOwner
    }
    /// Separate from the rows epoch: a legitimate empty response or terminal transport failure changes
    /// settlement without changing `streams`, and SourceListModel must rebuild for that transition too.
    @Published private(set) var settlementEpoch = 0
    private var settlementContentID: String?
    private var settlementTerminal = false

    /// The title currently shown (its fetch key). Switching titles resets `streams` so a previous title's
    /// results can never leak onto one we don't (or can't) fetch.
    private var shownKey: String?
    /// The fetch key currently in flight, so the paired `.onChange` + `.onAppear` for the same title issue
    /// exactly one network round trip instead of two.
    private var inFlightKey: String?
    /// Until when repeated refresh ticks are suppressed from logging the open-circuit skip (F13). The
    /// breaker already refuses each attempt; without this, one detail visit while a cooldown runs logs
    /// the same "circuit open" line once per tick (26 in diag 6). One line per episode, with the
    /// seconds remaining, then silence until the cooldown lapses.
    private var circuitLogSuppressedUntil: Date?
    /// Session cache of completed results, keyed by "imdb|season|episode". A hit re-publishes with no network,
    /// so browsing back and forth never re-hits the TorBox scraper. Re-hitting on every open is exactly what
    /// exhausts the account's small daily search allowance and trips its ~24h `cooldown_until`.
    private var cache: [String: (rows: [CoreStream], viewer: Viewer?)] = [:]
    /// The 429/request-failure backoff itself is NOT instance state anymore: it lives in the shared
    /// `ProviderCircuitBreaker`, keyed by the provider account. This type is a per-detail-view
    /// `@StateObject`, so a `cooldownUntil` kept HERE was forgotten every time a view was torn down and
    /// rebuilt (every navigation away and back), letting the next view re-fire the request that just got
    /// rate-limited. The diag-21 log shows the same content id tripping TorBox's scraper cooldown six
    /// separate times because of exactly that. `shouldAttempt`/`recordFailure`/`recordSuccess` below are
    /// the replacement; every instance shares the same breaker state. Search rate limits apply to the
    /// account, not to an IMDb id, so the breaker key is deliberately stable while the result cache and
    /// in-flight ownership remain keyed by the individual title.
    ///
    /// A literal, not `Self.breakerProvider`: this file also compiles standalone under
    /// `SOURCE_INDEX_IDENTITY_TESTING` (see `TorBoxIdentityBoundaryTests.swift`'s header), whose minimal
    /// `DebridService` stub carries no raw value. `DebridService` never overrides its raw values (they
    /// default to the case name), so this matches `Self.breakerProvider` in the real app exactly.
    private static let breakerProvider = "torBox"
    private static let breakerSourceID = "search-api-account"
    /// How long the search host is skipped after it fails DNS resolution (cannotFindHost / dnsLookupFailed).
    /// The host is gone, not busy, so no instance or title asks it meanwhile. Bounded, because one failed
    /// lookup (a captive network, a VPN change, a resolver outage) must not cost the provider for as long as
    /// the app keeps running, which on a TV is days.
    static let searchHostRetirement: TimeInterval = 15 * 60
    private static var searchHostRetiredUntil: Date?
    private static var searchHostRetired: Bool { searchHostRetiredUntil.map { $0 > Date() } ?? false }
    /// Main-actor mirror of the shared breaker's cooldown, learned from this type's own breaker reads and
    /// failure records. While it runs, a new title settles terminal at once instead of first publishing a
    /// pending generation; the async breaker check below still decides whether a request actually starts.
    private static var knownCircuitOpenUntil: Date?
    private var task: Task<Void, Never>?
    private let fetchStreams: FetchStreams
    private let hasKey: KeyGate
    private let keyProvider: KeyProvider
    private let recordFailure: RecordFailure
    private let recordSuccess: RecordSuccess

    init(
        fetchStreams: @escaping FetchStreams = { target, apiKey in
            await TorBoxSearch.streams(
                imdbId: target.titleID,
                season: target.season,
                episode: target.episode,
                apiKey: apiKey
            )
        },
        hasKey: @escaping KeyGate = {
            DebridKeys.shared.isConfigured(.torBox)
        },
        keyProvider: @escaping KeyProvider = {
            DebridKeys.shared.key(for: .torBox)
        },
        recordFailure: RecordFailure? = nil,
        recordSuccess: RecordSuccess? = nil
    ) {
        self.fetchStreams = fetchStreams
        self.hasKey = hasKey
        self.keyProvider = keyProvider
        let breakerProvider = Self.breakerProvider
        let breakerSourceID = Self.breakerSourceID
        self.recordFailure = recordFailure ?? { failure in
            await ProviderCircuitBreaker.shared.recordFailure(
                provider: breakerProvider,
                sourceID: breakerSourceID,
                phase: .discover,
                reason: failure.circuitReason
            )
        }
        self.recordSuccess = recordSuccess ?? {
            await ProviderCircuitBreaker.shared.recordSuccess(
                provider: breakerProvider,
                sourceID: breakerSourceID
            )
        }
        let store = ProfileStore.shared
        store.$pickedThisLaunch.dropFirst().sink { [weak self] picked in
            if !picked { self?.retireViewer() }
        }.store(in: &viewerSubscriptions)
        store.$profiles.dropFirst().sink { [weak self] roster in
            let profiles = ProfileStore.shared
            guard let id = profiles.activeID, let before = profiles.profiles.first(where: { $0.id == id }),
                  let after = roster.first(where: { $0.id == id }),
                  before.isKids == after.isKids, before.pin == after.pin,
                  profiles.pickedThisLaunch || roster.count == 1 else {
                self?.retireViewer()
                return
            }
        }.store(in: &viewerSubscriptions)
    }

    func settlementState(for contentID: String?) -> SourceContributorSettlement {
        guard let contentID,
              SourceIndexIdentity.imdbTitleID(contentID) != nil,
              DebridKeys.shared.isConfigured(.torBox),
              RemoteConfig.snapshot.isFeatureOn(
                "torBoxSearch", default: RemoteConfigDefaults.featureTorBoxSearch
              ), !Self.searchHostRetired else { return .inactive }
        // Cleared (or never started): no work is in flight, so nothing can arrive to justify holding the
        // source list open until its deadline.
        guard currentOwnerToken != nil, let settled = settlementContentID else { return .inactive }
        guard settled == contentID else { return .pending }
        return settlementTerminal ? .terminal : .pending
    }

    func settlementState(for resolution: SourceIndexIdentity.TargetResolution) -> SourceContributorSettlement {
        guard let target = SourceIndexIdentity.validatedTarget(resolution) else { return .inactive }
        return settlementState(for: target.contentID)
    }

    private func publishSettlement(contentID: String?, terminal: Bool) {
        guard settlementContentID != contentID || settlementTerminal != terminal else { return }
        settlementContentID = contentID
        settlementTerminal = terminal
        settlementEpoch &+= 1
    }

    private func retireOwner() {
        clearResults()
        cache.removeAll()
        confirmedAt.removeAll()
        owner = nil
    }

    /// Recheck after each suspension. A cancelled predecessor may never clear a new owner's request.
    private func owns(_ key: String) -> Bool {
        guard SourceContributorCompletionOwnership.accepts(
            completedKey: key, shownKey: shownKey, inFlightKey: inFlightKey, canceled: Task.isCancelled
        ) else { return false }
        guard currentOwnerToken != nil else { retireOwner(); return false }
        return true
    }

    /// Fetch search results for one resolver-built target. A mismatch, absent target, malformed relationship,
    /// missing key, or fleet-off state clears publication synchronously and launches no transport.
    func refresh(call: AuxiliarySourcePipeline.Call) {
        guard let target = SourceIndexIdentity.validatedTarget(call.resolution) else {
            clearResults(); return
        }
        guard hasKey(), let current = Owner.current() else { retireOwner(); return }
        if owner != current {
            retireOwner()
            owner = current
            ownerToken = UUID()
        }
        guard RemoteConfig.snapshot.isFeatureOn(
            "torBoxSearch", default: RemoteConfigDefaults.featureTorBoxSearch
        ), !Self.searchHostRetired else {
            clearResults(); return
        }
        let fetchKey = target.contentID
        let viewer = currentViewer
        let circuitKnownOpen = Self.knownCircuitOpenUntil.map { $0 > Date() } ?? false
        // New title: publish its cached results (or clear), so the prior title's streams never linger.
        if fetchKey != shownKey {
            task?.cancel()
            task = nil
            inFlightKey = nil
            shownKey = fetchKey
            targetForOwner = target
            streams = cache[fetchKey]?.rows ?? []
            publishSettlement(contentID: fetchKey, terminal: cache[fetchKey] != nil || circuitKnownOpen)
        }
        if cache[fetchKey] != nil {
            publishSettlement(contentID: fetchKey, terminal: true)
            return
        }                                                  // cached: already published above, no round trip
        if inFlightKey == fetchKey { return }             // the paired onChange/onAppear for this id: fetch once
        task?.cancel()
        inFlightKey = fetchKey
        publishSettlement(contentID: fetchKey, terminal: circuitKnownOpen)
        let key = keyProvider()
        // H9 diagnostic (terminal-run repro): confirm refresh actually fires with a key. Logs the id + whether
        // a non-empty TorBox key is present (never the key itself). If this line never appears, the gate above
        // no-op'd; if it appears but the count line below is 0, the index returned nothing for the id.
        //
        // SCOPE, not sentinels. This used to render `s=\(season ?? -1) e=\(episode ?? -1)`, so the MOVIE case
        // (nil/nil, which is the correct movie-level query and the only thing a movie screen ever passes)
        // printed as `s=-1 e=-1`. In the diag-21 export that read as a malformed series search fired during a
        // movie teardown; it is neither. `scope=movie` says what the request is, and the episode form still
        // prints its real coordinates, so a genuinely wrong coordinate pair is now distinguishable from the
        // movie case instead of hiding behind the same two numbers.
        let scope = target.season == nil && target.episode == nil
            ? "scope=movie"
            : "scope=episode s=\(target.season.map(String.init) ?? "-") e=\(target.episode.map(String.init) ?? "-")"
        VXProbe.log("torbox-search", "refresh id=\(VXProbeRedaction.identityToken(target.titleID)) \(scope) hasKey=\(key.isEmpty ? "no" : "yes")")
        task = Task { [weak self] in
            guard let self, self.owns(fetchKey) else { return }
            // F13: consult the cooldown READ-ONLY first. Repeated refresh ticks during an open circuit
            // would each run shouldAttempt (harmless) but each log a "circuit open" line; one line per
            // episode with the seconds remaining is the honest summary. This path never consumes the
            // half-open probe: once the cooldown lapses, the ordinary shouldAttempt flow below grants it.
            if let remaining = await ProviderCircuitBreaker.shared.cooldownRemaining(
                provider: Self.breakerProvider, sourceID: Self.breakerSourceID
            ) {
                guard self.owns(fetchKey) else { return }
                self.inFlightKey = nil
                self.task = nil
                Self.knownCircuitOpenUntil = Date().addingTimeInterval(remaining)
                if self.circuitLogSuppressedUntil == nil || Date() >= self.circuitLogSuppressedUntil! {
                    VXProbe.log("torbox-search", "circuit open for id=\(VXProbeRedaction.identityToken(target.titleID)), skipping fetch for \(Int(remaining))s")
                    self.circuitLogSuppressedUntil = Date().addingTimeInterval(max(1, remaining - 1))
                }
                self.publishSettlement(contentID: fetchKey, terminal: true)
                return
            }
            // Ask the SHARED breaker, not instance state: an open circuit here means some earlier caller
            // (possibly a now-dead view) already saw the account-level TorBox search service back off, and
            // that memory must survive this view's own lifetime. `shouldAttempt` also grants at most one
            // half-open probe once the cooldown elapses, so this refresh may be the probe owner even while
            // the circuit was open a moment ago.
            guard self.owns(fetchKey) else { return }
            guard await ProviderCircuitBreaker.shared.shouldAttempt(
                provider: Self.breakerProvider, sourceID: Self.breakerSourceID
            ) else {
                guard self.owns(fetchKey) else { return }
                self.inFlightKey = nil
                self.task = nil
                VXProbe.log("torbox-search", "circuit open for id=\(VXProbeRedaction.identityToken(target.titleID)), skipping fetch")
                self.publishSettlement(contentID: fetchKey, terminal: true)
                return
            }
            // The attempt is granted: only now is this title's search genuinely pending.
            guard self.owns(fetchKey) else { return }
            self.publishSettlement(contentID: fetchKey, terminal: false)
            let result = await self.fetchStreams(target, key)
            guard self.owns(fetchKey) else { return }
            if let failure = result.failure, result.streams.isEmpty {
                // An unsuccessful request is never a cacheable empty result. A 429 trips on the first
                // occurrence, while other failures use the shared breaker's ordinary failure policy.
                if failure.isHostUnresolvable {
                    Self.searchHostRetiredUntil = Date().addingTimeInterval(Self.searchHostRetirement)
                }
                await self.recordFailure(failure)
                if let remaining = await ProviderCircuitBreaker.shared.cooldownRemaining(
                    provider: Self.breakerProvider, sourceID: Self.breakerSourceID
                ) {
                    Self.knownCircuitOpenUntil = Date().addingTimeInterval(remaining)
                }
                guard self.owns(fetchKey) else { return }
                self.inFlightKey = nil
                self.task = nil
                VXProbe.log("torbox-search", "\(failure.logLabel) error for id=\(VXProbeRedaction.identityToken(target.titleID)), not caching"
                    + (failure.isHostUnresolvable ? ", search host retired for \(Int(Self.searchHostRetirement / 60)) min" : ""))
                self.publishSettlement(contentID: fetchKey, terminal: true)
                return
            }
            // A completed HTTP response with results (or a legit empty 200): the host is reachable, so
            // reset the breaker before caching.
            await self.recordSuccess()
            Self.knownCircuitOpenUntil = nil
            guard self.owns(fetchKey) else { return }
            self.inFlightKey = nil
            self.task = nil
            VXProbe.log("torbox-search", "fetched \(result.streams.count) stream(s) for id=\(VXProbeRedaction.identityToken(target.titleID))")
            self.cache[fetchKey] = (result.streams, viewer)
            self.streams = result.streams
            self.publishSettlement(contentID: fetchKey, terminal: true)
        }
    }

    #if SOURCE_INDEX_IDENTITY_TESTING
    func refresh(target resolution: SourceIndexIdentity.TargetResolution) {
        refresh(call: AuxiliarySourcePipeline.callForTesting(resolution))
    }

    static var breakerSourceIDForTesting: String { breakerSourceID }

    static func resetSessionStateForTesting() {
        searchHostRetiredUntil = nil
        knownCircuitOpenUntil = nil
    }

    /// Moves a running retirement into the past, as the clock would.
    static func expireSearchHostRetirementForTesting() {
        if searchHostRetiredUntil != nil { searchHostRetiredUntil = .distantPast }
    }

    var ownerStateForTesting: (shownKey: String?, inFlightKey: String?, hasTask: Bool) {
        (shownKey: shownKey, inFlightKey: inFlightKey, hasTask: task != nil)
    }
    #endif

    /// Empty the PUBLISHED results (and the shown-key, so a later refresh for the same title
    /// re-publishes from cache instead of being deduped into staying empty) without touching the
    /// session cache or scraper-cooldown state. Cancel and release the current request so a preload owner
    /// cannot keep a stale network operation alive after retaining its winner. For an owner that reuses ONE
    /// instance across titles (the batch-download coordinator #119, unlike the per-view @StateObjects
    /// that die with their screen): the result pool is PER-TITLE, and a title that cannot query the
    /// index (no imdb id / no key) must see it EMPTY, never a predecessor title's results - `refresh`
    /// early-returns on those gates without clearing, so the owner clears explicitly.
    func clearResults() {
        task?.cancel()
        task = nil
        inFlightKey = nil
        shownKey = nil
        targetForOwner = nil
        publishSettlement(contentID: nil, terminal: true)
        if !streams.isEmpty { streams = [] }
    }

    /// Re-find sources: drop this title's SESSION-CACHED search result so the next `refresh` re-queries the
    /// scraper instead of re-serving the stale cached rows, then blank the published streams via
    /// `clearResults`. The 429/request-failure cooldown lives in the shared `ProviderCircuitBreaker` (keyed
    /// by the TorBox search account) and the key gate lives in `hasKey`; BOTH are left untouched, so a re-find still
    /// honors an active rate-limit cooldown and never re-fires without a configured key. Only the per-title
    /// result cache is invalidated.
    func invalidateCachedResult(for resolution: SourceIndexIdentity.TargetResolution) {
        if let target = SourceIndexIdentity.validatedTarget(resolution) {
            cache.removeValue(forKey: target.contentID)
        }
        clearResults()
    }

    /// Merge only with a capability proving that these rows and this page share one validated target.
    func merged(
        into groups: [CoreStreamSourceGroup],
        call: AuxiliarySourcePipeline.Call
    ) -> [CoreStreamSourceGroup] {
        let authorization = SourceIndexIdentity.mergeAuthorization(
            published: publishedTarget,
            page: call.resolution
        )
        return Self.merge(authorizedBy: authorization, streams, into: groups)
    }

    #if SOURCE_INDEX_IDENTITY_TESTING
    func merged(
        into groups: [CoreStreamSourceGroup],
        for resolution: SourceIndexIdentity.TargetResolution
    ) -> [CoreStreamSourceGroup] {
        merged(into: groups, call: AuxiliarySourcePipeline.callForTesting(resolution))
    }
    #endif

    /// The pure merge. `nonisolated static` so `SourceListModel`'s off-main assembly can run it over a
    /// snapshotted `streams` array without hopping to the main actor. A nil capability is a pure pass-through.
    nonisolated static func merge(
        authorizedBy authorization: SourceIndexIdentity.MergeAuthorization?,
        _ extra: [CoreStream],
        into groups: [CoreStreamSourceGroup]
    ) -> [CoreStreamSourceGroup] {
        guard authorization != nil else { return groups }
        guard !extra.isEmpty else { return groups }
        var seenHashes: Set<String> = []
        var seenNZB: Set<String> = []
        var seenURLs: Set<String> = []
        for group in groups {
            for s in group.streams {
                if let h = s.infoHash?.lowercased() { seenHashes.insert(h) }
                if let n = s.nzbUrl { seenNZB.insert(n) }
                if let u = s.url { seenURLs.insert(u) }
            }
        }
        let fresh = extra.filter { s in
            if let h = s.infoHash?.lowercased() { return !seenHashes.contains(h) }
            if let n = s.nzbUrl { return !seenNZB.contains(n) }
            if let u = s.url { return !seenURLs.contains(u) }
            return true
        }
        guard !fresh.isEmpty else { return groups }
        // H9 diagnostic: how many of the fetched search streams survived the dedup into the visible list. A
        // fetched>0 but merged=0 here means every result collided with an add-on stream (dedup dropped them);
        // a healthy line means the rows are in `streamGroups` and any invisibility is a downstream render/rank
        // problem, not a fetch/merge one.
        NSLog("[torbox-search] merged %d new row(s) into %d group(s)", fresh.count, groups.count)
        return groups + [CoreStreamSourceGroup(id: "vortx.torbox.search", addon: "TorBox Search", streams: fresh)]
    }
}

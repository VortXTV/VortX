import Foundation

/// Local `/nzb/create` transport, injectable without launching a server or touching a provider account.
enum UsenetNodeClient {
    enum ClientError: Error, Equatable {
        case createFailed(Int), badResponse, unsafeEndpoint, nativeUnavailable, unsupportedArchive, invalidSelector
        case selectionUnmatched, nativeRejected
        /// A native refusal whose body carried one of the engine's fixed reason codes (never free text).
        case nativeFailed(Int, String)
        /// The indexer refused to hand over the NZB, with its Newznab error code when the engine forwarded one.
        case indexerRefused(Int, Int?)

        /// No file could be chosen for the requested episode: names tagged with another episode, or names
        /// with no episode tag at all and no pattern to follow.
        var isEpisodeSelectionMiss: Bool {
            self == .selectionUnmatched || self == .nativeFailed(422, "selection_unsupported")
        }
    }

    /// The native engine's fixed failure vocabulary. Only these exact codes are ever surfaced; any other
    /// body text is dropped, because a provider response could echo an NZB URL or credentials.
    static let nativeReasonCodes: Set<String> = [
        "invalid_request", "unsupported_archive_or_encoding", "article_integrity_failed", "provider_timeout",
        "session_closed", "resource_limit", "provider_unavailable", "selection_unmatched", "selection_ambiguous",
        "selection_unsupported", "invalid_selector", "operation_cancelled", "operation_reused",
        // The NZB link answered with an indexer refusal (limits, key) or with something that is not an NZB.
        "nzb_indexer_error", "nzb_unreadable",
        // An incomplete or damaged NZB (fixed sub-codes), and a missing article reached during playback.
        "nzb_segment_gap", "nzb_duplicate_segment", "nzb_claim_mismatch", "yenc_crc", "archive_volume_gap",
        "article_missing",
        // Every article of the release was missing on every provider tried: the release is gone, not slow.
        missingOnEveryProviderCode,
    ]

    /// Whether `reason` is one of the engine's fixed codes: an exact code above, or an indexer's non-2xx
    /// answer reported as `nzb_indexer_http_<status>` (three digits only, so nothing else can ride along).
    static func isNativeReason(_ reason: String) -> Bool {
        if nativeReasonCodes.contains(reason) { return true }
        let prefix = "nzb_indexer_http_"
        guard reason.hasPrefix(prefix) else { return false }
        let status = reason.utf8.dropFirst(prefix.utf8.count)
        return status.count == 3 && status.allSatisfy { (48...57).contains($0) }
            && Int(String(decoding: status, as: UTF8.self)).map { (100...599).contains($0) } == true
    }

    /// The Newznab error code an indexer refused with, when the engine forwarded it as a plain number.
    private static func indexerCode(_ object: [String: Any]?) -> Int? {
        guard let code = object?["indexerCode"] as? Int, (100...999).contains(code) else { return nil }
        return code
    }

    /// Only fixed reason labels/numeric codes may reach diagnostics. Error descriptions and provider
    /// response bodies can contain an NZB URL or NNTP credentials.
    static func failureReason(_ error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let failure = error as? ClientError {
            switch failure {
            case .createFailed(let status): return "http_\(status)"
            case .badResponse: return "invalid_response"
            case .unsafeEndpoint: return "unsafe_endpoint"
            case .nativeUnavailable: return "native_capabilities_unavailable"
            case .unsupportedArchive: return "unsupported_archive"
            case .invalidSelector: return "invalid_selector"
            case .selectionUnmatched: return "selection_unmatched"
            case .nativeRejected: return "native_rejected"
            case .nativeFailed(let status, let reason): return "http_\(status)_\(reason)"
            case .indexerRefused(let status, let code):
                return "http_\(status)_nzb_indexer_error" + (code.map { "_code_\($0)" } ?? "")
            }
        }
        if let failure = error as? URLError { return "network_\(failure.code.rawValue)" }
        return "resolver_error"
    }

    private static func legacyControlBase(_ base: String) -> URL? {
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        guard VortxNativeServer.protectedSession == nil else { return nil }
        #endif
        return NativeTransportPolicy.localControlBase(base)
    }

    struct Endpoint: Sendable, Equatable {
        let base: String
        let publication = Endpoint.currentPublication

        static var currentPublication: UUID? {
            #if os(macOS) && !VORTX_NO_EMBEDDED_SERVER
            return NativeTransportPolicy.MacAdmission.shared.publication
            #else
            return nil
            #endif
        }
    }

    /// A native binding has no HTTP control address, even while its media port is live.
    enum Channel: Sendable {
        case legacy(Endpoint)
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        case native(ProtectedNzbSession.Binding)
        #endif
    }

    enum PlaybackSource {
        case mounted
        case incoming(OperationLease?)

        func lease(mounted: @autoclosure () -> OperationLease?) -> OperationLease? {
            switch self {
            case .mounted: return mounted()
            case .incoming(let lease): return lease
            }
        }

        func admits(_ url: URL, mounted: @autoclosure () -> OperationLease?) -> Bool {
            OperationLease.admitsMedia(url, lease: lease(mounted: mounted()))
        }
    }

    struct Selection: Sendable {
        struct Episode: Sendable { let season: Int; let episode: Int }
        var fileIdx: Int? = nil
        var fileMustInclude: String? = nil
        var episode: Episode? = nil
        /// The requested episode's absolute number across the series (season 1 onwards, specials excluded).
        var absoluteEpisode: Int? = nil

        /// Anime is often released by absolute number ("Show - 061", "Show.S01E61") while the catalogue counts
        /// per season (S02E05). This last attempt asks for that number: as S01E<n> for names carrying a tag, and
        /// as an exact-number pattern for names without one (the engine applies the pattern only when a name
        /// has no tag, and still rejects a pattern that matches more than one file). The regex avoids
        /// look-around, which the engine's regex engine does not support.
        var absoluteNumberRetry: Selection? {
            guard let absolute = absoluteEpisode, let episode, episode.season != 1 || episode.episode != absolute else { return nil }
            return Selection(fileIdx: nil, fileMustInclude: "(?:^|[^0-9])0*\(absolute)(?:[^0-9]|$)",
                             episode: Episode(season: 1, episode: absolute))
        }

        /// The resident title's episode numbers for the absolute-number retry. CoreBridge installs the provider
        /// at start; anywhere it is not installed the list is empty and the retry never runs.
        @MainActor static var residentEpisodeNumbers: () -> [(season: Int?, episode: Int?)] = { [] }

        /// The absolute number of `season`x`episode` in this episode list, or nil when it is not in it.
        static func absoluteEpisode(season: Int, episode: Int, in videos: [(season: Int?, episode: Int?)]) -> Int? {
            struct Number: Hashable, Comparable {
                let season: Int, episode: Int
                static func < (a: Number, b: Number) -> Bool { (a.season, a.episode) < (b.season, b.episode) }
            }
            let numbers = Set(videos.compactMap { video -> Number? in
                guard let s = video.season, let e = video.episode, s >= 1, e >= 1 else { return nil }
                return Number(season: s, episode: e)
            }).sorted()
            return numbers.firstIndex(of: Number(season: season, episode: episode)).map { $0 + 1 }
        }

        /// The second, add-on-trusting attempt after a strict selection matched nothing: only the add-on's
        /// own `fileMustInclude`, without VortX's season/episode numbers or a `fileIdx` whose order may be the
        /// add-on's rather than the engine's. nil when the add-on gave no pattern (there is nothing to trust).
        /// The engine still refuses a pattern that matches more than one file, so this cannot pick a random one.
        var addonPatternOnly: Selection? {
            guard let pattern = fileMustInclude,
                  !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  episode != nil || fileIdx != nil else { return nil }
            return Selection(fileIdx: nil, fileMustInclude: pattern, episode: nil)
        }

        fileprivate var isValid: Bool {
            (fileIdx.map { (0..<131_072).contains($0) } ?? true)
                && (fileMustInclude.map { $0.utf8.count <= 512 } ?? true)
                && (episode.map { (0...9999).contains($0.season) && (1...9999).contains($0.episode) } ?? true)
        }
    }

    struct CreatedStream: Sendable {
        let url: URL
        let lease: OperationLease?
        let postHash: String?
    }

    /// An optional warning about the selected media. Missing evidence says nothing about
    /// completeness and never changes release memory, availability or the playback decision.
    struct SegmentHealth: Sendable {
        let enabled: @Sendable () -> Bool
        let warn: @Sendable (Int) -> Void
        var warnBytes: (@Sendable (Int, Int64) -> Void)?
        var displayCurrent: (@MainActor @Sendable () -> Bool)?

        func supported(by data: Data) -> Bool {
            guard enabled(), data.count <= 2 * 1024 * 1024, let object = try? OwnerHistoryExactJSON.Object(data)
                else { return false }
            return object["segmentHealth"] == Data("1".utf8)
        }

        static func warning(in data: Data, key: String) -> Int? {
            // The versioned response uses a 16-byte hex key. Older opaque keys still play.
            guard key.utf8.count == 32, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  data.count <= 2 * 1024 * 1024, let object = try? OwnerHistoryExactJSON.Object(data),
                  object["error"] == nil, let field = object["segmentHealth"],
                  let report = try? OwnerHistoryExactJSON.Object(field), report.fields.count == 1,
                  let raw = report["missingParts"], raw.count <= 10, raw.allSatisfy({ (48...57).contains($0) }),
                  let count = Int32(String(decoding: raw, as: UTF8.self)), count > 0
                else { return nil }
            return Int(count)
        }
    }

    // MARK: Release outcomes (the engine's `"outcomes"` capability, version 2)

    /// The engine's code for a release whose articles were missing on every provider asked. The only failure the
    /// engine remembers as dead.
    static let missingOnEveryProviderCode = "missing_on_every_provider"
    static let releaseOutcomesVersion = 2
    static let releaseOutcomesPath = "/nzb/outcomes"
    static let forgetReleaseOutcomesPath = "/nzb/outcomes/forget"
    /// The engine refuses a lookup with more entries in any list, or a longer link (400 invalid_request).
    static let outcomeLookupLimit = 512
    static let outcomeLinkByteLimit = 8192

    /// What one create learned about the release, read only from an engine that advertises release outcomes.
    /// The post hash names the release however many NZB links reach it; it is a fixed-shape digest, never
    /// provider or indexer text.
    struct ReleaseReport: Sendable, Equatable {
        /// 64 lowercase hex characters, or nil when the engine sent none or anything else.
        let postHash: String?
        /// The engine reached the providers and every article was missing on all of them.
        let missingOnEveryProvider: Bool
        /// The create succeeded and returned a stream key.
        let opened: Bool
    }

    /// Whether `/nzb/capabilities` advertises the release outcomes this app reads (`"outcomes"`, version 2).
    static func advertisesReleaseOutcomes(_ capabilities: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: capabilities) as? [String: Any],
              let outcomes = object["outcomes"] as? [String: Any],
              let version = outcomes["version"] as? NSNumber,
              CFGetTypeID(version) == CFNumberGetTypeID() else { return false }
        return version == NSNumber(value: releaseOutcomesVersion)
    }

    /// The release report in one `/nzb/create` answer. Anything outside the fixed shapes is dropped.
    static func releaseReport(statusCode: Int, body: Data) -> ReleaseReport {
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let succeeded = (200...299).contains(statusCode)
        let key = object?["key"] as? String
        if succeeded ? object?["error"] != nil : object?["key"] != nil {
            return ReleaseReport(postHash: nil, missingOnEveryProvider: false, opened: false)
        }
        return ReleaseReport(postHash: postHash(object?["postHash"]),
                             missingOnEveryProvider: statusCode == 502 && object?["error"] as? String == missingOnEveryProviderCode,
                             opened: succeeded && !(key ?? "").isEmpty)
    }

    private static func postHash(_ value: Any?) -> String? {
        guard let value = value as? String, value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return value
    }

    /// What the engine remembers about one link or post (`POST /nzb/outcomes`). A dead verdict comes only from a
    /// link whose NZB lists the very articles found missing; a dead hint says another NZB of the same post was
    /// dead, and must never be shown or ranked as dead. Times are the engine's Unix seconds.
    enum ReleaseOutcome: Sendable, Equatable {
        /// A link or post the engine knows, with no verdict standing.
        case known(postHash: String)
        case dead(postHash: String, at: TimeInterval, expires: TimeInterval)
        case played(postHash: String, at: TimeInterval, expires: TimeInterval)
        case deadHint(postHash: String, at: TimeInterval, expires: TimeInterval)

        var postHash: String {
            switch self {
            case .known(let hash), .dead(let hash, _, _), .played(let hash, _, _), .deadHint(let hash, _, _): return hash
            }
        }
    }

    /// One lookup, already inside the engine's limits. `servers` holds provider endpoints only.
    struct OutcomeLookup: Sendable, Equatable {
        let nzbURLs: [String]
        let postHashes: [String]
        let servers: [String]
        let complete: Bool
    }

    /// The engine's answer, entry for entry in request order (nil: nothing known).
    struct ReleaseOutcomes: Sendable, Equatable {
        let links: [ReleaseOutcome?]
        let posts: [ReleaseOutcome?]
    }

    /// Builds a lookup the engine accepts: at most `outcomeLookupLimit` links (each at most
    /// `outcomeLinkByteLimit` bytes) and well-formed post hashes, each once, in order. Each saved server is
    /// reduced to the provider endpoint the engine compares (`scheme://host:port` plus the connection count
    /// path its parser requires), so no account name or password ever leaves in a lookup.
    static func outcomeLookup(nzbURLs: [String], postHashes: [String], servers: [String]) -> OutcomeLookup {
        func unique(_ values: [String]) -> [String] {
            var seen = Set<String>()
            return values.filter { seen.insert($0).inserted }
        }
        let links = unique(nzbURLs.filter { !$0.isEmpty && $0.utf8.count <= outcomeLinkByteLimit })
        let posts = unique(postHashes.compactMap { postHash($0) })
        // A lookup projects credentials away. Check every original member before
        // deduplicating endpoints, so a refused route cannot be erased.
        let validated = servers.count <= providerLimit ? servers.compactMap(outcomeServer) : []
        let endpoints = validated.count == servers.count ? unique(validated) : []
        return OutcomeLookup(nzbURLs: Array(links.prefix(outcomeLookupLimit)),
                             postHashes: Array(posts.prefix(outcomeLookupLimit)),
                             servers: Array(endpoints.prefix(outcomeLookupLimit)),
                             complete: validated.count == servers.count && endpoints.count <= outcomeLookupLimit)
    }

    static let providerLimit = 16

    /// Reject malformed names and prohibited literals before building a partial
    /// route. The transport must still enforce its own DNS and connection policy.
    static func eligibleHost(_ raw: String) -> Bool {
        var host = raw.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.utf8.count <= 253,
              !["localhost", "local", "home.arpa"].contains(where: { host == $0 || host.hasSuffix("." + $0) })
        else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard let last = labels.last, labels.count > 1 else { return false }
        if last.allSatisfy(\.isNumber) {
            let bytes = labels.compactMap { UInt8($0) }
            guard labels.count == 4, bytes.count == 4,
                  bytes.map(String.init).joined(separator: ".") == host else { return false }
            switch (bytes[0], bytes[1], bytes[2]) {
            case (0, _, _), (10, _, _), (127, _, _), (224..., _, _), (100, 64...127, _),
                 (169, 254, _), (172, 16...31, _), (192, 168, _), (192, 0, 0), (192, 0, 2),
                 (192, 88, 99), (198, 18...19, _), (198, 51, 100), (203, 0, 113):
                return false
            default: return true
            }
        }
        if last.hasPrefix("0x"), last.dropFirst(2).allSatisfy(\.isHexDigit) { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    /// The lookup accepts a validated login or its login-free projection.
    static func outcomeServer(_ raw: String) -> String? {
        guard var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              scheme == "nntps", let host = parts.percentEncodedHost, eligibleHost(host),
              parts.query == nil, parts.fragment == nil, let port = parts.port, (1...65535).contains(port),
              let connections = Int(parts.path.dropFirst()), (1...100).contains(connections),
              parts.path == "/" + String(connections) else { return nil }
        if parts.user != nil || parts.password != nil {
            guard let user = parts.user, let password = parts.password,
                  [user, password].allSatisfy({ (1...1024).contains($0.utf8.count)
                      && $0.rangeOfCharacter(from: .controlCharacters) == nil }) else { return nil }
        }
        parts = URLComponents()
        parts.scheme = scheme
        parts.percentEncodedHost = host.lowercased()
        parts.port = port
        parts.path = "/1"
        return parts.string
    }

    /// The JSON body of a lookup; `servers` is left out when empty, so the engine judges by the providers it
    /// last used.
    static func outcomeLookupBody(_ lookup: OutcomeLookup) -> Data? {
        guard lookup.complete else { return nil }
        var body: [String: Any] = ["nzbUrls": lookup.nzbURLs, "postHashes": lookup.postHashes]
        if !lookup.servers.isEmpty { body["servers"] = lookup.servers }
        return try? JSONSerialization.data(withJSONObject: body)
    }

    /// One answer entry. A posts entry is never dead: a lookup by post hash alone can only hint. Anything
    /// malformed reads as nothing known; an unknown outcome reads as known without a verdict.
    static func releaseOutcome(_ entry: Any?, fromPosts: Bool) -> ReleaseOutcome? {
        guard let entry = entry as? [String: Any], let hash = postHash(entry["postHash"]) else { return nil }
        func seconds(_ value: Any?) -> TimeInterval? {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID() else { return nil }
            return number.doubleValue
        }
        if let hint = entry["deadHint"] as? [String: Any] {
            guard let at = seconds(hint["at"]), let expires = seconds(hint["expires"]) else { return .known(postHash: hash) }
            return .deadHint(postHash: hash, at: at, expires: expires)
        }
        guard let outcome = entry["outcome"] as? String,
              let at = seconds(entry["at"]), let expires = seconds(entry["expires"]) else { return .known(postHash: hash) }
        switch outcome {
        case "dead": return fromPosts ? .deadHint(postHash: hash, at: at, expires: expires)
                                      : .dead(postHash: hash, at: at, expires: expires)
        case "played": return .played(postHash: hash, at: at, expires: expires)
        default: return .known(postHash: hash)
        }
    }

    #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
    /// Protected answers are all-or-nothing. Only direct, unambiguous entries
    /// with bounded Unix seconds may supply a ranking verdict.
    static func ownerOutcomes(_ reply: ProtectedNzbControl.Reply, for request: OutcomeLookup) -> ReleaseOutcomes? {
        guard request.postHashes.isEmpty, !request.servers.isEmpty,
              let result = releaseOutcomes(statusCode: reply.status, body: reply.body, for: request),
              let body = try? OwnerHistoryExactJSON.Object(reply.body),
              Set(body.fields.keys) == ["links", "posts"],
              let entries = try? OwnerHistoryExactJSON.array(body.required("links")) else { return nil }
        for (raw, answer) in zip(entries, result.links) {
            if raw == Data("null".utf8) { continue }
            guard let answer, let entry = try? OwnerHistoryExactJSON.Object(raw) else { return nil }
            let keys = Set(entry.fields.keys)
            switch answer {
            case .known: guard keys == ["postHash"] else { return nil }
            case .deadHint: guard keys == ["postHash", "deadHint"] else { return nil }
            case .dead(_, let at, let expires), .played(_, let at, let expires):
                let limit: TimeInterval
                if case .dead = answer { limit = UsenetReleaseMemory.deadLifetime }
                else { limit = UsenetReleaseMemory.playedLifetime }
                guard keys == ["postHash", "outcome", "at", "expires"],
                      at > 0, at <= Date().timeIntervalSince1970, expires > at, expires - at <= limit,
                      at.rounded() == at, expires.rounded() == expires else { return nil }
            }
        }
        return result
    }
    #endif

    /// The engine's answer to `lookup`, or nil for a refusal or an answer that does not match the request.
    static func releaseOutcomes(statusCode: Int, body: Data, for lookup: OutcomeLookup) -> ReleaseOutcomes? {
        guard lookup.complete, statusCode == 200, let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let links = object["links"] as? [Any], let posts = object["posts"] as? [Any],
              links.count == lookup.nzbURLs.count, posts.count == lookup.postHashes.count else { return nil }
        return ReleaseOutcomes(links: links.map { releaseOutcome($0, fromPosts: false) },
                               posts: posts.map { releaseOutcome($0, fromPosts: true) })
    }

    /// How one lookup went: answered, an engine that does not advertise release outcomes, or no answer.
    enum OutcomeLookupResult: Sendable, Equatable {
        case answered(ReleaseOutcomes)
        case notAdvertised
        case failed
    }

    /// Asks the local engine what it remembers about `lookup`'s links and posts. Only a literal loopback engine
    /// that advertises release outcomes is asked; nothing is sent to any other.
    static func lookUpReleaseOutcomes(base: String, lookup: OutcomeLookup, session: URLSession) async -> ReleaseOutcomes? {
        if case .answered(let outcomes) = await releaseOutcomesLookup(base: base, lookup: lookup, session: session) {
            return outcomes
        }
        return nil
    }

    static func releaseOutcomesLookup(base: String, lookup: OutcomeLookup, session: URLSession) async -> OutcomeLookupResult {
        guard lookup.complete, let origin = legacyControlBase(base) else { return .failed }
        switch await advertisesReleaseOutcomes(origin: origin, session: session) {
        case false?: return .notAdvertised
        case nil: return .failed
        case true?: break
        }
        guard let payload = outcomeLookupBody(lookup) else { return .failed }
        var request = URLRequest(url: origin.appendingPathComponent(String(releaseOutcomesPath.dropFirst())))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload
        request.timeoutInterval = 4
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await session.data(for: request, delegate: NoRedirects()),
              let outcomes = releaseOutcomes(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0,
                                             body: data, for: lookup) else { return .failed }
        return .answered(outcomes)
    }

    /// Asks the local engine to forget every release it remembers. True once the engine answered 204.
    static func forgetReleaseOutcomes(base: String, session: URLSession) async -> Bool {
        await releaseOutcomesForget(base: base, session: session) == .forgot
    }

    /// How a forget went: the engine forgot (204), it does not advertise release outcomes (it keeps no book this
    /// app reads, and is never asked), or no answer.
    enum OutcomeForgetResult: Sendable, Equatable {
        case forgot
        case notAdvertised
        case failed
    }

    static func releaseOutcomesForget(base: String, session: URLSession) async -> OutcomeForgetResult {
        guard let origin = legacyControlBase(base) else { return .failed }
        switch await advertisesReleaseOutcomes(origin: origin, session: session) {
        case false?: return .notAdvertised
        case nil: return .failed
        case true?: break
        }
        var request = URLRequest(url: origin.appendingPathComponent(String(forgetReleaseOutcomesPath.dropFirst())))
        request.httpMethod = "POST"
        request.timeoutInterval = 4
        guard let (_, response) = try? await session.data(for: request, delegate: NoRedirects()) else { return .failed }
        return (response as? HTTPURLResponse)?.statusCode == 204 ? .forgot : .failed
    }

    /// nil when the engine could not be asked.
    private static func advertisesReleaseOutcomes(origin: URL, session: URLSession) async -> Bool? {
        var probe = URLRequest(url: origin.appendingPathComponent("nzb/capabilities"))
        probe.timeoutInterval = 2
        probe.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (capabilities, response) = try? await session.data(for: probe, delegate: NoRedirects()),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return advertisesReleaseOutcomes(capabilities)
    }

    /// One native create, not one server. Copies of a playback reference share this lease; explicit
    /// retirement wins even when a launch request or prepared-episode snapshot still retains a copy.
    final class OperationLease: @unchecked Sendable, Equatable {
        /// Every lease of this process not closed yet, and the cancels still on their way to the engine.
        private final class Registry: @unchecked Sendable {
            private struct Entry { weak var lease: OperationLease? }
            private let lock = NSLock()
            private var live: [String: Entry] = [:]
            private var cancelling = 0
            private var waiting: [CheckedContinuation<Void, Never>] = []

            func add(_ lease: OperationLease) { lock.withLock { live[lease.id] = Entry(lease: lease) } }
            func beginCancel(_ id: String) {
                lock.withLock {
                    live[id] = nil
                    cancelling += 1
                }
            }
            var leases: [OperationLease] { lock.withLock { live.values.compactMap(\.lease) } }
            func cancelEnded() {
                let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    cancelling -= 1
                    guard cancelling == 0 else { return [] }
                    defer { waiting.removeAll() }
                    return waiting
                }
                for waiter in waiters { waiter.resume() }
            }
            func settled() async {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let now = lock.withLock { () -> Bool in
                        guard cancelling > 0 else { return true }
                        waiting.append(continuation)
                        return false
                    }
                    if now { continuation.resume() }
                }
            }
        }
        private static let registry = Registry()

        /// The account boundary: closes every lease this process still holds, a stream being played and a create
        /// still being prepared alike, so nothing the previous owner started keeps running.
        static func retireAll() {
            for lease in registry.leases { lease.close() }
        }

        /// Returns once the engine took every cancel sent so far, or each gave up (three brief tries). The account
        /// boundary waits for this before it asks the engine to forget.
        static func settleCancels() async {
            await registry.settled()
        }

        let id: String
        private let lock = NSLock()
        private var closed = false
        private var mediaURL: URL?
        private var selectedGap: (url: URL, count: Int, current: @MainActor @Sendable () -> Bool)?

        /// This hint belongs to the exact open, never to a source row, post or later selection.
        fileprivate func rememberGap(_ count: Int, for url: URL, health: SegmentHealth) {
            guard let displayCurrent = health.displayCurrent else { return }
            let enabled = health.enabled
            lock.withLock {
                if !closed { selectedGap = (url, count, { enabled() && displayCurrent() }) }
            }
        }

        @MainActor func selectedMissingParts(for url: URL) -> Int? {
            guard let gap = lock.withLock({ selectedGap }), gap.url == url, gap.current(), !isClosed else { return nil }
            return gap.count
        }

        /// A matching loopback address alone says nothing about who launched a
        /// stream. Keep only the issued media URL in its original in-memory lease.
        static func nativeAdmission(for url: URL, lease: OperationLease?) -> (@Sendable () -> Bool)? {
            #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER)
            guard url.path == "/nzb/stream",
                  ["127.0.0.1", "localhost", "::1", "[::1]"].contains(url.host?.lowercased() ?? "") else { return nil }
            #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
            let protected = VortxNativeServer.protectedSession != nil
            #else
            let protected = false
            #endif
            #if os(macOS) && !VORTX_NO_EMBEDDED_SERVER
            guard protected || NativeTransportPolicy.MacAdmission.shared.protectsMedia else { return nil }
            #else
            guard protected else { return nil }
            #endif
            return { [weak lease] in
                guard let lease else { return false }
                return lease.lock.withLock { lease.mediaURL == url && !lease.closed } && lease.transportIsCurrent()
            }
            #else
            return nil
            #endif
        }

        static func admitsMedia(_ url: URL, lease: OperationLease?) -> Bool {
            nativeAdmission(for: url, lease: lease)?() != false
        }

        fileprivate func bindMedia(_ url: URL) { lock.withLock { mediaURL = url } }

        private var monitor: Task<Void, Never>?
        private var closeObservers: [@Sendable () -> Void] = []
        private let cleanup: @Sendable () async -> Void
        private let ownerIsCurrent: @Sendable () async -> Bool
        private let transportIsCurrent: @Sendable () -> Bool

        fileprivate init(operation: UUID, ownerIsCurrent: @escaping @Sendable () async -> Bool,
                         transportIsCurrent: @escaping @Sendable () -> Bool,
                         cleanup: @escaping @Sendable () async -> Void) {
            self.id = operation.uuidString.lowercased()
            self.ownerIsCurrent = ownerIsCurrent
            self.transportIsCurrent = transportIsCurrent
            self.cleanup = cleanup
            Self.registry.add(self)
        }

        fileprivate convenience init(origin: URL, session: URLSession,
                                     ownerIsCurrent: @escaping @Sendable () async -> Bool,
                                     transportIsCurrent: @escaping @Sendable () -> Bool = { true },
                                     waitForDrain: Bool = false,
                                     retired: @escaping @Sendable (Bool) -> Void = { _ in }) {
            let operation = UUID()
            let id = operation.uuidString.lowercased()
            let cancelURL = origin.appendingPathComponent("nzb/operations/\(id)/cancel")
            // Cleanup must outlive the resolver's request session.
            let configuration = session.configuration
            configuration.timeoutIntervalForRequest = 3
            configuration.timeoutIntervalForResource = 3
            let session = URLSession(configuration: configuration)
            self.init(operation: operation, ownerIsCurrent: ownerIsCurrent, transportIsCurrent: transportIsCurrent) {
                var drained = false
                defer { session.invalidateAndCancel(); retired(drained) }
                var request = URLRequest(url: cancelURL)
                request.httpMethod = "POST"
                if waitForDrain { request.setValue("1", forHTTPHeaderField: "VortX-Wait-For-Drain") }
                request.timeoutInterval = 3
                request.cachePolicy = .reloadIgnoringLocalCacheData
                // Idempotent UUID cancellation also tombstones an unknown key. Retry only the same
                // operation, boundedly, if a transient loopback failure loses the acknowledgement.
                for attempt in 0..<3 {
                    guard transportIsCurrent() else { return }
                    if let (_, reply) = try? await session.data(for: request, delegate: NoRedirects()),
                       let response = reply as? HTTPURLResponse, response.statusCode == 204 {
                        guard waitForDrain else { return }
                        if response.value(forHTTPHeaderField: "VortX-Operation-Drained")?.lowercased() == id {
                            drained = true
                            return
                        }
                    }
                    if attempt < 2 { try? await Task.sleep(for: .milliseconds(250)) }
                }
            }
        }

        static func == (lhs: OperationLease, rhs: OperationLease) -> Bool { lhs === rhs }
        // A revoked transport is unusable immediately, even before the monitor
        // wakes to clean up the native operation and notify observers.
        var isClosed: Bool { lock.withLock { closed } || !transportIsCurrent() }

        /// A consumer can retire its queued/paused work when authority closes. Never capture this
        /// lease in the observer; capture the consumer weakly. Callbacks run outside the lock and
        /// may arrive on any executor. Registration after retirement is notified immediately.
        func onClose(_ observer: @escaping @Sendable () -> Void) {
            let notifyNow = lock.withLock {
                guard !closed else { return true }
                closeObservers.append(observer)
                return false
            }
            if notifyNow { observer() }
        }

        fileprivate func startMonitoring() {
            let check = ownerIsCurrent, transport = transportIsCurrent
            lock.withLock {
                guard !closed else { return }
                monitor = Task.detached { [weak self] in
                    while !Task.isCancelled {
                        guard await check(), transport() else { self?.close(); return }
                        // Never hold the lease across a suspension: otherwise the monitor itself
                        // would prevent the final prepared/ref release from retiring the operation.
                        guard self != nil else { return }
                        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    }
                }
            }
        }

        /// Revalidate captured authority immediately before a consumer adopts the operation.
        /// `isClosed` alone is a state check, not a substitute for this admission check.
        func validateOwner() async throws {
            guard !Task.isCancelled, !isClosed, await ownerIsCurrent(), transportIsCurrent(), !isClosed, !Task.isCancelled else {
                close()
                throw CancellationError()
            }
        }

        /// A closed transport may still authorize a fresh same-owner Retry. This checks only
        /// captured authority, never whether this old operation can be reused (it cannot).
        func authorityIsCurrent() async -> Bool {
            guard !Task.isCancelled else { return false }
            return await ownerIsCurrent()
        }

        func close() {
            let observers = lock.withLock { () -> [@Sendable () -> Void]? in
                guard !closed else { return nil }
                Self.registry.beginCancel(id)
                closed = true
                selectedGap = nil
                monitor?.cancel()
                monitor = nil
                let observers = closeObservers
                closeObservers.removeAll()
                return observers
            }
            guard let observers else { return }
            let registry = Self.registry
            for observer in observers { observer() }
            let cleanup = self.cleanup
            Task.detached(priority: .utility) {
                await cleanup()
                registry.cancelEnded()
            }
        }

        deinit { close() }
    }

    private struct NativeCapabilities: Decodable {
        let version: Int
        let raw: Bool
        let multipartYenc: Bool
        let checksumsRequired: Bool
        let archives: [String]
        let operationCancellation: Bool?
        let operationIdFormat: String?
        let selection: NativeSelection?
        /// The engine can download a release ahead of playback to disk (see `UsenetDiskAllowance`).
        let diskPreload: Bool?
        struct NativeSelection: Decodable {
            let fileIdx: Bool
            let fileMustInclude: Bool
            let episode: Bool
            let fileIdxOrder: String
            let regexSyntax: String
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func acceptsNativeCapabilities(statusCode: Int, body: Data) -> Bool {
        guard statusCode == 200, let capabilities = try? JSONDecoder().decode(NativeCapabilities.self, from: body),
              capabilities.version == 1, capabilities.raw, capabilities.multipartYenc, capabilities.checksumsRequired,
              capabilities.operationCancellation == true, capabilities.operationIdFormat == "uuid",
              let selection = capabilities.selection, selection.fileIdx, selection.fileMustInclude, selection.episode,
              selection.fileIdxOrder == "nzb-media-or-archive-entry-order", selection.regexSyntax == "bare-or-js-ims",
              Set(["rar4-store", "rar5-store", "7z-copy"]).isSubset(of: Set(capabilities.archives)) else { return false }
        return true
    }

    private static func createDeadline(timeout: TimeInterval, route: ContinuousClock.Instant?) throws -> ContinuousClock.Instant {
        guard timeout.isFinite, timeout > 0 else { throw URLError(.timedOut) }
        let ceiling = ContinuousClock.now.advanced(by: .seconds(min(timeout, 35)))
        return min(route ?? ceiling, ceiling)
    }

    /// URLRequest's timeout measures inactivity. A trickling legacy reply must also stop at the
    /// route deadline, without changing the independent cleanup requests issued by the lease.
    private static func createData(_ request: URLRequest, session: URLSession, deadline: ContinuousClock.Instant,
                                   admit: @escaping @Sendable () async throws -> Void) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let start = ContinuousClock.now
        let remaining = start.duration(to: deadline)
        guard remaining > .zero else { throw URLError(.timedOut) }
        let parts = remaining.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        var bounded = request
        bounded.timeoutInterval = min(request.timeoutInterval, seconds)
        let limit = min(deadline, start.advanced(by: .seconds(bounded.timeoutInterval)))
        return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            defer { group.cancelAll() }
            group.addTask { [bounded] in
                try await admit()
                try Task.checkCancellation()
                guard ContinuousClock.now < limit else { throw URLError(.timedOut) }
                return try await session.data(for: bounded, delegate: NoRedirects())
            }
            group.addTask {
                try await Task.sleep(until: limit, clock: .continuous)
                throw URLError(.timedOut)
            }
            guard let result = try await group.next() else { throw CancellationError() }
            try Task.checkCancellation()
            guard ContinuousClock.now < limit else { throw URLError(.timedOut) }
            return result
        }
    }

    static func createStream(channel: Channel, addon: Bool, nzbURLs: [String], servers: [String],
                             savedEligibility: [String]? = nil,
                             session: URLSession, timeout: TimeInterval, routeDeadline: ContinuousClock.Instant? = nil,
                             selection: Selection, onRelease: @escaping @Sendable (ReleaseReport) -> Void,
                             segmentHealth: SegmentHealth, complete: Bool = false,
                             ownerIsCurrent: @escaping @Sendable () async -> Bool) async throws -> CreatedStream {
        switch channel {
        case .legacy(let endpoint):
            guard savedEligibility == nil else { throw ClientError.nativeUnavailable }
            do {
                return try await createStream(endpoint: endpoint, nzbURLs: nzbURLs, servers: servers,
                    session: session, timeout: timeout, routeDeadline: routeDeadline, selection: selection,
                    onRelease: onRelease, segmentHealth: segmentHealth, ownerIsCurrent: ownerIsCurrent)
            } catch {
                guard !Task.isCancelled, await ownerIsCurrent() else { throw CancellationError() }
                #if os(macOS) && !VORTX_NO_EMBEDDED_SERVER
                guard NativeTransportPolicy.MacAdmission.shared.isCurrent(endpoint.publication) else {
                    throw CancellationError()
                }
                #endif
                throw error
            }
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        case .native(let binding):
            let deadline = try createDeadline(timeout: timeout, route: routeDeadline)
            guard selection.isValid else { throw ClientError.invalidSelector }
            guard await ownerIsCurrent(), binding.isCurrent(), !Task.isCancelled else { throw CancellationError() }
            guard ContinuousClock.now.duration(to: deadline) >= .milliseconds(1) else { throw ClientError.nativeUnavailable }
            let health = segmentHealth.enabled() ? segmentHealth : nil
            let payload = try createBody(nzbURLs: nzbURLs, servers: servers, selection: selection,
                                         health: health != nil, operation: nil)
            let allowance = UsenetDiskAllowance.protectedRequest()
            let created: ProtectedNzbControl.Created
            do {
                created = try await binding.create(route: addon ? .addon : .saved, body: payload,
                                                   requested: allowance.requested, free: allowance.free,
                                                   savedEligibility: savedEligibility, routeDeadline: deadline)
            } catch {
                guard binding.isCurrent(), !Task.isCancelled, await ownerIsCurrent() else { throw CancellationError() }
                throw ClientError.nativeUnavailable
            }
            // The adapter compensates a cancelled pending request. Only an actual
            // success transfers the very same operation to playback and downloads.
            let operation = created.operation
            let lease: OperationLease? = created.reply.status == 200
                ? OperationLease(operation: operation, ownerIsCurrent: ownerIsCurrent,
                                 transportIsCurrent: { binding.isCurrent() },
                                 cleanup: { await binding.cancel(operation) }) : nil
            do {
                guard await ownerIsCurrent(), binding.isCurrent(), !Task.isCancelled else { throw CancellationError() }
                guard let media = URL(string: "http://127.0.0.1:\(binding.mediaPort)") else { throw ClientError.badResponse }
                // No protected report may enter the unscoped legacy outcome store.
                let stream = try await decodeCreate(origin: media, data: created.reply.body, code: created.reply.status,
                                                    onRelease: nil, segmentHealth: health, lease: lease, deadline: deadline,
                                                    selectedGapBytes: complete ? created.reply.selectedGapBytes : nil)
                lease?.bindMedia(stream.url)
                try await lease?.validateOwner()
                guard ContinuousClock.now < deadline else { throw ClientError.nativeUnavailable }
                lease?.startMonitoring()
                return stream
            } catch {
                lease?.close()
                guard !Task.isCancelled, binding.isCurrent(), await ownerIsCurrent() else { throw CancellationError() }
                guard ContinuousClock.now < deadline else { throw ClientError.nativeUnavailable }
                throw error
            }
        #endif
        }
    }

    static func createStream(endpoint: Endpoint, nzbURLs: [String], servers: [String], session: URLSession,
                             timeout: TimeInterval, routeDeadline: ContinuousClock.Instant? = nil, selection: Selection = Selection(),
                             onRelease: (@Sendable (ReleaseReport) -> Void)? = nil,
                             segmentHealth: SegmentHealth? = nil,
                             ownerIsCurrent: @escaping @Sendable () async -> Bool) async throws -> CreatedStream {
        try await createStream(base: endpoint.base, nzbURLs: nzbURLs, servers: servers, session: session,
                               timeout: timeout, routeDeadline: routeDeadline, selection: selection, onRelease: onRelease,
                               segmentHealth: segmentHealth, publication: endpoint.publication,
                               ownerIsCurrent: ownerIsCurrent)
    }

    /// `onRelease` hears the release report of the create, only from an engine that advertises release outcomes;
    /// an older engine is never read for them.
    static func createStream(base: String, nzbURLs: [String], servers: [String], session: URLSession,
                             timeout: TimeInterval, routeDeadline: ContinuousClock.Instant? = nil, selection: Selection = Selection(),
                             onRelease: (@Sendable (ReleaseReport) -> Void)? = nil,
                             segmentHealth: SegmentHealth? = nil,
                             publication: UUID? = Endpoint.currentPublication,
                             ownerIsCurrent: @escaping @Sendable () async -> Bool) async throws -> CreatedStream {
        guard let origin = legacyControlBase(base) else { throw ClientError.unsafeEndpoint }
        #if os(macOS) && !VORTX_NO_EMBEDDED_SERVER
        let admission = NativeTransportPolicy.MacAdmission.shared
        let transportIsCurrent: @Sendable () -> Bool = { admission.isCurrent(publication) }
        #endif
        let deadline = try createDeadline(timeout: timeout, route: routeDeadline)
        try Task.checkCancellation()
        guard await ownerIsCurrent() else { throw CancellationError() }
        guard selection.isValid else { throw ClientError.invalidSelector }
        var probe = URLRequest(url: origin.appendingPathComponent("nzb/capabilities"))
        probe.timeoutInterval = min(timeout, 4)
        probe.cachePolicy = .reloadIgnoringLocalCacheData
        let admit: @Sendable () async throws -> Void = {
            guard await ownerIsCurrent() else { throw CancellationError() }
            #if os(macOS) && !VORTX_NO_EMBEDDED_SERVER
            guard transportIsCurrent() else { throw CancellationError() }
            #endif
        }
        let (capabilities, response) = try await createData(probe, session: session, deadline: deadline, admit: admit)
        guard acceptsNativeCapabilities(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0,
                                        body: capabilities) else { throw ClientError.nativeUnavailable }
        try Task.checkCancellation()
        var releaseSink: (@Sendable (ReleaseReport) -> Void)?
        if advertisesReleaseOutcomes(capabilities) { releaseSink = onRelease }
        if (try? JSONDecoder().decode(NativeCapabilities.self, from: capabilities))?.diskPreload == true,
           let allowance = UsenetDiskAllowance.current() {
            await postDiskAllowance(origin: origin, bytes: allowance, session: session, deadline: deadline, admit: admit)
            try Task.checkCancellation()
        }
        guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
        #if os(macOS) && !VORTX_NO_EMBEDDED_SERVER
        guard let ticket = admission.begin(.child, servers: servers, publication: publication) else {
            throw CancellationError()
        }
        defer { admission.createFinished(ticket) }
        let lease = OperationLease(origin: origin, session: session, ownerIsCurrent: ownerIsCurrent,
                                   transportIsCurrent: transportIsCurrent, waitForDrain: publication != nil) { drained in
            admission.end(ticket, drained: drained)
        }
        #else
        let lease = OperationLease(origin: origin, session: session, ownerIsCurrent: ownerIsCurrent)
        #endif
        lease.startMonitoring()
        do {
            return try await withTaskCancellationHandler {
                try await lease.validateOwner()
                try Task.checkCancellation()
                let stream = try await postCreate(origin: origin, nzbURLs: nzbURLs, servers: servers,
                    session: session, timeout: timeout, deadline: deadline, selection: selection, onRelease: releaseSink,
                    segmentHealth: segmentHealth?.supported(by: capabilities) == true ? segmentHealth : nil,
                    lease: lease)
                #if os(macOS) && !VORTX_NO_EMBEDDED_SERVER
                guard admission.bindStream(ticket) else { throw CancellationError() }
                #endif
                return stream
            } onCancel: { lease.close() }
        } catch {
            lease.close()
            throw error
        }
    }

    /// Tell the engine how much of a release it may download ahead to disk. Best-effort: a failure only
    /// leaves the engine on its previous (or default) allowance.
    private static func postDiskAllowance(origin: URL, bytes: Int64, session: URLSession, deadline: ContinuousClock.Instant,
                                          admit: @escaping @Sendable () async throws -> Void) async {
        guard let payload = try? JSONSerialization.data(withJSONObject: ["nzbDiskCacheBytes": bytes]) else { return }
        var request = URLRequest(url: origin.appendingPathComponent("settings"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload
        request.timeoutInterval = 2
        _ = try? await createData(request, session: session, deadline: deadline, admit: admit)
    }

    private static func createBody(nzbURLs: [String], servers: [String], selection: Selection,
                                   health: Bool, operation: String?) throws -> Data {
        var body: [String: Any] = ["servers": servers, "nzbUrls": nzbURLs]
        if let operation { body["operationId"] = operation }
        if health { body["segmentHealth"] = true }
        if let index = selection.fileIdx { body["fileIdx"] = index }
        if let pattern = selection.fileMustInclude { body["fileMustInclude"] = pattern }
        if let episode = selection.episode {
            body["episode"] = ["season": episode.season, "episode": episode.episode]
        }
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { throw ClientError.badResponse }
        return payload
    }

    private static func postCreate(origin: URL, nzbURLs: [String], servers: [String], session: URLSession,
                                   timeout: TimeInterval, deadline: ContinuousClock.Instant, selection: Selection,
                                   onRelease: (@Sendable (ReleaseReport) -> Void)?,
                                   segmentHealth: SegmentHealth?,
                                   lease: OperationLease) async throws -> CreatedStream {
        let createURL = origin.appendingPathComponent("nzb/create")
        let payload = try createBody(nzbURLs: nzbURLs, servers: servers, selection: selection,
                                     health: segmentHealth != nil, operation: lease.id)
        var request = URLRequest(url: createURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await createData(request, session: session, deadline: deadline) {
            try await lease.validateOwner()
        }
        try Task.checkCancellation()
        try await lease.validateOwner()
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        return try await decodeCreate(origin: origin, data: data, code: code, onRelease: onRelease,
                                      segmentHealth: segmentHealth, lease: lease, deadline: deadline)
    }

    private static func decodeCreate(origin: URL, data: Data, code: Int,
                                     onRelease: (@Sendable (ReleaseReport) -> Void)?,
                                     segmentHealth: SegmentHealth?, lease: OperationLease?,
                                     deadline: ContinuousClock.Instant, selectedGapBytes: Int64? = nil) async throws -> CreatedStream {
        guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
        onRelease?(releaseReport(statusCode: code, body: data))
        if code == 422 {
            // A 422 also covers a selector with no matching file. Do not turn every native refusal
            // into an archive diagnosis, and never log the untrusted response text.
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            switch object?["error"] as? String {
            case "selection_unmatched": throw ClientError.selectionUnmatched
            case "unsupported_archive", "unsupported_archive_or_encoding": throw ClientError.unsupportedArchive
            case let reason? where isNativeReason(reason): throw ClientError.nativeFailed(code, reason)
            default: throw ClientError.nativeRejected
            }
        }
        guard (200...299).contains(code) else {
            // Keep the engine's fixed reason (e.g. provider_unavailable vs provider_timeout) so a failed
            // play is diagnosable; the status alone hid whether the NZB download or the provider failed.
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if let reason = object?["error"] as? String, isNativeReason(reason) {
                if reason == "nzb_indexer_error" { throw ClientError.indexerRefused(code, indexerCode(object)) }
                throw ClientError.nativeFailed(code, reason)
            }
            throw ClientError.createFailed(code)
        }
        guard let lease, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let key = object["key"] as? String, !key.isEmpty else { throw ClientError.badResponse }
        // A stream key is one opaque value, never additional query parameters or a fragment.
        let keyCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let encodedKey = key.addingPercentEncoding(withAllowedCharacters: keyCharacters) else {
            throw ClientError.badResponse
        }
        guard let streamURL = URL(string: "\(origin.appendingPathComponent("nzb/stream").absoluteString)?key=\(encodedKey)") else {
            throw ClientError.badResponse
        }
        if let segmentHealth, let count = SegmentHealth.warning(in: data, key: key) {
            try await lease.validateOwner()
            if segmentHealth.enabled(), !Task.isCancelled, !lease.isClosed, ContinuousClock.now < deadline {
                lease.rememberGap(count, for: streamURL, health: segmentHealth)
                if let selectedGapBytes, let warnBytes = segmentHealth.warnBytes {
                    warnBytes(count, selectedGapBytes)
                } else {
                    segmentHealth.warn(count)
                }
            }
        }
        guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
        #if os(macOS) && !VORTX_NO_EMBEDDED_SERVER
        guard !lease.isClosed else { throw CancellationError() }
        lease.bindMedia(streamURL)
        #endif
        return CreatedStream(url: streamURL, lease: lease, postHash: postHash(object["postHash"]))
    }
}

/// What kind of failure a local (own provider) NZB attempt ended with, read only from the fixed reason
/// strings `UsenetNodeClient.failureReason` produces (never provider text).
enum UsenetLocalFailure: Equatable {
    /// The indexer would not hand over a usable NZB: a refusal (with its Newznab code when known), a non-2xx
    /// answer (with its HTTP status), or an answer that is not an NZB.
    case indexerRefused(code: Int?, status: Int?)
    case providerTimeout
    case episodeNotFound
    case unsupportedArchive
    /// The NZB is incomplete or damaged: missing or duplicate parts, a wrong part count, a corrupt article.
    case incomplete
    case providersCouldNotFetch
    /// Every article of the release was missing on every provider tried: removed or expired everywhere.
    case missingOnEveryProvider
    case tooLarge
    case other

    private static let incompleteCodes = ["article_integrity", "nzb_segment_gap", "nzb_duplicate_segment",
                                          "nzb_claim_mismatch", "yenc_crc", "archive_volume_gap", "article_missing"]

    init(reason: String) {
        if reason == "http_502_" + UsenetNodeClient.missingOnEveryProviderCode {
            self = .missingOnEveryProvider
        } else if let range = reason.range(of: "nzb_indexer_error") {
            let code = reason[range.upperBound...].hasPrefix("_code_")
                ? Int(reason[range.upperBound...].dropFirst("_code_".count)) : nil
            self = .indexerRefused(code: code, status: nil)
        } else if let range = reason.range(of: "nzb_indexer_http_") {
            self = .indexerRefused(code: nil, status: Int(reason[range.upperBound...]))
        } else if reason.contains("nzb_unreadable") {
            self = .indexerRefused(code: nil, status: nil)
        } else if reason.contains("provider_timeout") || reason.hasPrefix("http_504") || reason == "network_-1001" {
            self = .providerTimeout
        } else if reason.contains("selection_") {
            self = .episodeNotFound
        } else if reason.contains("unsupported_archive") {
            self = .unsupportedArchive
        } else if Self.incompleteCodes.contains(where: { reason.contains($0) }) {
            self = .incomplete
        } else if reason.contains("provider_unavailable") || reason.hasPrefix("http_502") {
            self = .providersCouldNotFetch
        } else if reason.contains("resource_limit") || reason.hasPrefix("http_503") {
            self = .tooLarge
        } else {
            self = .other
        }
    }

    static func isIndexerRefusal(_ reason: String) -> Bool {
        if case .indexerRefused = UsenetLocalFailure(reason: reason) { return true }
        return false
    }

    /// Failures TorBox can get past (its own providers, repair, archive handling). An indexer refusal is never
    /// one: TorBox would fetch the same refused link. A release missing on the viewer's own providers may
    /// still be on TorBox's.
    static func cloudCanRecover(_ reason: String) -> Bool {
        // A timeout can occur before provider admission. Recognise only
        // fixed recoverable reasons here, with the route proof checked separately.
        switch reason {
        case "unsupported_archive", "http_422_unsupported_archive_or_encoding",
             "http_502_article_integrity_failed", "http_502_nzb_segment_gap", "http_502_nzb_duplicate_segment",
             "http_502_nzb_claim_mismatch", "http_502_yenc_crc", "http_502_archive_volume_gap",
             "http_502_article_missing", "http_502_missing_on_every_provider":
            return true
        default: return false
        }
    }
}

/// What to tell the user when an NZB could not be played through their own providers, chosen only from
/// the engine's fixed reason codes (never provider text). nil keeps the generic message.
enum UsenetFailureMessage {
    /// Appended when TorBox is configured but was not asked to download the release.
    static let torBoxNotTried = "TorBox wasn't tried because you use your own usenet providers."

    static func forLocalReason(_ reason: String) -> String? {
        if reason == "provider_store_unavailable" {
            return "Your Usenet accounts could not be read. Please try again."
        }
        if reason == "secure_login_required" {
            return "A Usenet login needs encryption. Check the secure port in Usenet settings or choose another source."
        }
        switch UsenetLocalFailure(reason: reason) {
        case .indexerRefused(let code, let status):
            return indexerRefusal(code: code, status: status)
        case .providerTimeout:
            return "Your usenet providers didn't finish opening this release in time. Try again, or pick a release split into fewer parts."
        case .episodeNotFound:
            return "This NZB doesn't contain this episode in a way VortX can identify. Try a single-episode release."
        case .unsupportedArchive:
            return "This release is packed in a way on-device playback can't read (compressed or encrypted). Try another release."
        case .incomplete:
            return "This NZB is incomplete or damaged, so it can't be played from your usenet providers. Try another release."
        case .providersCouldNotFetch:
            return "Your usenet providers couldn't fetch this release. It may have been removed or be incomplete. Try another release."
        case .missingOnEveryProvider:
            return "This release is no longer available on any of your usenet providers. Try another release."
        case .tooLarge:
            return "This release is too large to open on this device right now. Try another release."
        case .other:
            return nil
        }
    }

    /// Newznab codes: 100-102 and 910 are key or account problems, 300 is a removed item, 500 and 501 are
    /// request and download limits.
    private static func indexerRefusal(code: Int?, status: Int?) -> String {
        if [500, 501].contains(code) || status == 429 {
            return "Your indexer refused this download because its download limit has been reached. Try a release from another indexer, or try again later."
        }
        if [100, 101, 102, 910].contains(code) || [401, 403].contains(status) {
            return "Your indexer refused this download because of an API key or account problem. Check the indexer in Settings, or try a release from another indexer."
        }
        if code == 300 || [404, 410].contains(status) {
            return "Your indexer no longer has this release (it was removed). Try a release from another indexer."
        }
        return "Your indexer refused to hand over this NZB (a download limit, an API key problem, or a removed release). Try a release from another indexer."
    }
}

/// How much of a usenet release the engine may download ahead of playback to disk, from the Streaming
/// cache setting (the player's own key, with its never-more-than-half-of-free-space safety). nil when the
/// setting was never touched, so the engine keeps its own 2 GB default; 0 when the viewer chose Off;
/// Unlimited is half of the free space, enough for a whole film on most devices.
enum UsenetDiskAllowance {
    static let settingKey = "stremiox.diskCacheBytes"
    static let unlimitedSentinel: Int64 = -1
    private static let unknownFreeSpaceCeiling: Int64 = 2 * 1024 * 1024 * 1024

    static func bytes(stored: Int64?, freeDisk: Int64?) -> Int64? {
        guard let stored else { return nil }
        if stored == 0 { return 0 }
        let ceiling = freeDisk.map { max(0, $0 / 2) } ?? unknownFreeSpaceCeiling
        return stored == unlimitedSentinel ? ceiling : min(max(stored, 0), ceiling)
    }

    static func current() -> Int64? {
        let stored = (UserDefaults.standard.object(forKey: settingKey) as? NSNumber)?.int64Value
        return bytes(stored: stored, freeDisk: freeDiskBytes())
    }

    static func protectedRequest() -> (requested: Int64?, free: Int64?) {
        let stored = (UserDefaults.standard.object(forKey: settingKey) as? NSNumber)?.int64Value
        let free = freeDiskBytes().map { max(0, $0) }
        return (stored.map { $0 == unlimitedSentinel ? (free ?? 0) / 2 : max(0, $0) }, free)
    }

    private static func freeDiskBytes() -> Int64? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        #if !os(tvOS)
        if let values = try? caches.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = values.volumeAvailableCapacityForImportantUsage {
            return Int64(important)
        }
        #endif
        if let attributes = try? FileManager.default.attributesOfFileSystem(forPath: caches.path),
           let free = attributes[.systemFreeSize] as? NSNumber {
            return free.int64Value
        }
        return nil
    }
}

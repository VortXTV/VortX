import Foundation

/// The final media URL a prepared next episode's warm was redirected to, bound to that episode and to the
/// add-on link it was resolved from. Handing it to libmpv at the advance skips the add-on resolve and redirect
/// that FFmpeg otherwise replays on the open and on every reconnect of the header reads.
///
/// The add-on link stays the identity everywhere (progress, scrobble, sticky source, history, subtitle
/// hashing). This value lives only in memory: it is never persisted, synced or logged; printing it shows the
/// host only.
struct PreparedTransport: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let url: URL
    /// Wall clock, so an advance after a Mac slept still sees the true age.
    let resolvedAt: Date
    let episodeID: String
    let sourceURL: URL

    var host: String { url.host?.lowercased() ?? "-" }
    var description: String { "transport host=\(host)" }
    var debugDescription: String { description }
}

enum PreparedTransportPolicy {
    /// The remote kill switch, read through RemoteConfig. Baked on; false keeps every advance on the add-on link.
    static let remoteConfigKey = "bingeFinalTransport"
    static let bakedDefault = true
    /// A captured URL older than this is never handed to the player.
    static let maxAge: TimeInterval = 600
    /// The near-credits refresh reads this much of a retained HTTP link.
    static let nearCreditsRefreshBytes = 1 << 20

    enum Rejection: String, Error, Sendable {
        case noRedirect = "no-redirect"
        case insecure
        case status
        case contentType = "type"
        case size
        case headers
        case local
        case credentials
    }

    /// Whether `receipt` (the bounded warm of `sourceURL`) proved a final media URL the player may open instead:
    /// at least one 30x hop to a different host, a final https URL without credentials, a 206 (or a 200 that
    /// states its length), a video or octet-stream body, the add-on's size hint when it gives one, no request
    /// or proxy headers, and nothing on this device or the local network.
    static func capture(
        sourceURL: URL,
        requestHeaders: [String: String]?,
        videoSize: Int64?,
        receipt: BoundedRangeWarmup.Receipt,
        episodeID: String,
        now: Date
    ) -> Result<PreparedTransport, Rejection> {
        guard requestHeaders?.isEmpty ?? true else { return .failure(.headers) }
        guard isRemoteHTTP(sourceURL) else { return .failure(.local) }
        let redirectStatuses: Set<Int> = [301, 302, 303, 307, 308]
        guard receipt.hops.contains(where: {
            redirectStatuses.contains($0.statusCode) && $0.toHost.lowercased() != $0.fromHost.lowercased()
        }),
              let final = receipt.finalURL else { return .failure(.noRedirect) }
        guard final.scheme?.lowercased() == "https" else { return .failure(.insecure) }
        guard final.user == nil, final.password == nil else { return .failure(.credentials) }
        guard isRemoteHTTP(final) else { return .failure(.local) }
        switch receipt.statusCode {
        case 206?:
            break
        case 200?:
            guard (receipt.totalLength ?? 0) > 0 else { return .failure(.status) }
        default:
            return .failure(.status)
        }
        guard acceptsContentType(receipt.contentType) else { return .failure(.contentType) }
        if let videoSize, videoSize > 0 {
            guard let total = receipt.totalLength, Int64(total) == videoSize else { return .failure(.size) }
        }
        return .success(PreparedTransport(url: final, resolvedAt: now, episodeID: episodeID, sourceURL: sourceURL))
    }

    /// The URL the player opens for the consumed prepared value: its captured transport when the switch is on,
    /// it was captured for `episodeID` from exactly `sourceURL`, and it is younger than `maxAge`; otherwise nil
    /// (open the add-on link).
    static func adoptedURL(
        _ transport: PreparedTransport?,
        episodeID: String,
        sourceURL: URL,
        enabled: Bool,
        now: Date
    ) -> URL? {
        guard enabled, let transport,
              transport.episodeID == episodeID,
              transport.sourceURL == sourceURL,
              isFresh(resolvedAt: transport.resolvedAt, now: now) else { return nil }
        return transport.url
    }

    /// A captured URL younger than `maxAge`, on a clock that did not move backwards. The same rule holds for a
    /// capture adopted at the advance and for one frozen by a prefetch arm (`BingePrefetchArmRecord`).
    static func isFresh(resolvedAt: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(resolvedAt)
        return age >= 0 && age < maxAge
    }

    /// A retained value whose link can yield a transport: a remote, headerless HTTP link (not a raw torrent).
    static func refreshesNearCredits(url: URL, requestHeaders: [String: String]?, rawTorrent: Bool) -> Bool {
        !rawTorrent && (requestHeaders?.isEmpty ?? true) && isRemoteHTTP(url)
    }

    /// Apple TV refreshes a retained link once near the credits unless its warm captured under two minutes
    /// ago. No capture, an older one, or a clock that moved backwards is due.
    static func nearCreditsRefreshDue(capturedAt: Date?, now: Date) -> Bool {
        guard let capturedAt else { return true }
        let age = now.timeIntervalSince(capturedAt)
        return age < 0 || age >= 120
    }

    /// `video/*` or `application/octet-stream`. An HTML page (a provider's error or login page) never is.
    static func acceptsContentType(_ raw: String?) -> Bool {
        guard let type = BoundedRangeWarmup.Receipt.mediaType(raw) else { return false }
        return type == "application/octet-stream" || (type.hasPrefix("video/") && type.count > "video/".count)
    }

    private static func isRemoteHTTP(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return false }
        return !StreamRequestHeaderPolicy.isLocalPlaybackHost(host)
    }
}

/// One fallback to the add-on link for the load that opened a captured transport and failed before its first
/// frame. Later failures, and failures after the first frame, take the ordinary recovery, which reopens the
/// add-on link.
struct PreparedTransportFallback<Owner: Hashable & Sendable>: Sendable {
    private var owner: Owner?

    mutating func arm(owner: Owner) { self.owner = owner }

    mutating func clear() { owner = nil }

    /// True exactly once, for the armed load failing before its first frame. Any failure of that load spends
    /// the arm.
    mutating func takeFallback(failedOwner: Owner?, hasStartedPlaying: Bool) -> Bool {
        guard let owner, let failedOwner, owner == failedOwner else { return false }
        self.owner = nil
        return !hasStartedPlaying
    }
}

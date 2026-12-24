import Foundation

/// AirPlay video lets the receiver read the asset. Only native media with a
/// public address and no credentials, custom headers or signed query can go.
enum AirPlayVideoPolicy {
    enum Action { case audioOnly, waiting, prepare, picker, playing }

    enum Output { case local, audioOnly, mirrored, captured, externalVideo, restricted }

    /// External playback sends video independently of screen mirroring. A speaker, screen
    /// capture or connected display alone is never evidence that the picture was transferred.
    static func output(videoReady: Bool, externalPlayback: Bool, protectionBlocked: Bool,
                       mirrored: Bool, airPlayAudio: Bool, captured: Bool = false) -> Output {
        if protectionBlocked { return .restricted }
        if videoReady && externalPlayback { return .externalVideo }
        if mirrored { return .mirrored }
        if captured { return .captured }
        return airPlayAudio ? .audioOnly : .local
    }

    static func permits(_ url: URL, headers: [String: String]?) -> Bool {
        guard headers?.isEmpty != false, url.scheme?.lowercased() == "https",
              url.query == nil, ReceiverURLPolicy.permits(url),
              ["m3u8", "mp4", "m4v", "mov"].contains(url.pathExtension.lowercased()) else { return false }
        let host = ReceiverURLPolicy.normalizedHost(url.host ?? "")
        guard !host.hasSuffix(".lan"), !host.hasSuffix(".home.arpa"), !host.hasSuffix(".localdomain"),
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath.removingPercentEncoding,
              !path.contains(where: { "?&#=;@%\\".contains($0) }) else { return false }
        // Some IPTV addresses embed a login and password in path segments
        // instead of URL userinfo. Reject these even under a server prefix.
        let fields = path.lowercased().split(separator: "/")
        for (index, field) in fields.enumerated() {
            if ["live", "movie", "series", "timeshift"].contains(field), fields.count - index >= 4 { return false }
            if ["token", "access_token", "auth", "apikey", "api_key", "password", "session"].contains(field) {
                return false
            }
        }
        return true
    }

    /// A selected speaker is never proof that the picture moved to a TV.
    static func action(eligible: Bool, nativeReady: Bool, canPrepare: Bool, externalVideo: Bool) -> Action {
        guard eligible else { return .audioOnly }
        if nativeReady { return externalVideo ? .playing : .picker }
        return canPrepare ? .prepare : .waiting
    }
}

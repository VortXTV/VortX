import CryptoKit
import Foundation

/// Builds Infuse's documented x-callback play link with a stable, media-shaped filename.
///
/// The stream URL remains the authoritative playback address. The filename is metadata only: it
/// gives Infuse a title, episodic identity, and (when available) an IMDb tag it can use to match
/// metadata and Skip Intro without adding a stream to the user's Infuse library.
enum InfuseDeepLink {
    private static let fallbackExtension = "mkv"

    /// Infuse accepts a fetchable subtitle URL. The player's mounted files, add-on receipts and
    /// community tracks grant local playback only. Embedded tracks stay inside the original media.
    static func captionNotice(selected: Bool) -> String? {
        selected ? "Infuse opens the video only. Local, embedded and provider subtitles stay private." : nil
    }

    /// `startSeconds` becomes Infuse's `position`; `subtitle` becomes `sub`, the subtitle Infuse loads with the
    /// video; `success`/`failure` become `x-success`/`x-error`, the callbacks that bring the viewer and their
    /// stopping point back to VortX.
    static func playURL(stream: URL, metadata: PlaybackMeta?, startSeconds: Double? = nil,
                        subtitle: ExternalSubtitle? = nil,
                        success: URL? = nil, failure: URL? = nil) -> URL? {
        var components = URLComponents()
        components.scheme = "infuse"
        components.host = "x-callback-url"
        components.path = "/play"
        var items = [
            URLQueryItem(name: "url", value: stream.absoluteString),
            URLQueryItem(name: "filename", value: filename(for: stream, metadata: metadata))
        ]
        if let start = InfuseReturnPolicy.startPosition(startSeconds) {
            items.append(URLQueryItem(name: "position", value: String(start)))
        }
        if let subtitle { items.append(URLQueryItem(name: "sub", value: subtitle.url.absoluteString)) }
        if let success { items.append(URLQueryItem(name: "x-success", value: success.absoluteString)) }
        if let failure { items.append(URLQueryItem(name: "x-error", value: failure.absoluteString)) }
        components.queryItems = items
        // URLComponents leaves `&`, `=`, `+` and `?` unescaped inside values; the nested stream and
        // callback URLs must not split Infuse's own query.
        components.percentEncodedQueryItems = components.queryItems?.map {
            URLQueryItem(name: $0.name, value: $0.value?.addingPercentEncoding(withAllowedCharacters: queryValueAllowed))
        }
        return components.url
    }

    private static let queryValueAllowed: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return allowed
    }()

    static func filename(for stream: URL, metadata: PlaybackMeta?) -> String {
        let title = sanitizedComponent(metadata?.name ?? stream.deletingPathExtension().lastPathComponent)
        var components = [title.isEmpty ? "VortX" : title]

        if let metadata, let season = metadata.season, let episode = metadata.episode,
           season >= 0, episode >= 0 {
            components.append(String(format: "S%02dE%02d", season, episode))
        }
        if let identityTag = identityTag(from: metadata?.libraryId) {
            components.append(identityTag)
        }

        return components.joined(separator: " ") + ".\(fileExtension(for: stream))"
    }

    private static func sanitizedComponent(_ value: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|")
            .union(.controlCharacters)
        let stripped = value.components(separatedBy: illegal).joined(separator: " ")
        return stripped
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func identityTag(from libraryID: String?) -> String? {
        guard let libraryID else { return nil }
        if libraryID.hasPrefix("tt"), libraryID.count > 2,
           libraryID.dropFirst(2).allSatisfy(\.isNumber) {
            return "{imdb-\(libraryID)}"
        }
        let parts = libraryID.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.first == "tmdb", let numeric = parts.last,
              !numeric.isEmpty, numeric.allSatisfy(\.isNumber), let value = Int(numeric), value > 0
        else { return nil }
        return "{tmdb-\(value)}"
    }

    private static func fileExtension(for stream: URL) -> String {
        let candidate = stream.pathExtension.lowercased()
        guard !candidate.isEmpty, candidate.count <= 8,
              candidate.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) })
        else { return fallbackExtension }
        return candidate
    }
}

/// A short-lived, explicitly released public address. No player file, add-on or local
/// selection URL can be substituted for the viewer's independently checked file.
struct ExternalSubtitle: Equatable, Sendable {
    let url: URL
    private let verifiedAt: TimeInterval

    fileprivate init(url: URL, verifiedAt: TimeInterval) {
        self.url = url
        self.verifiedAt = verifiedAt
    }

    func isFresh(at now: TimeInterval) -> Bool { (0...10).contains(now - verifiedAt) }
}

/// Only viewer-entered static caption addresses. The pinned anonymous fetch, not this
/// syntax check, establishes public DNS and HTTPS reachability on both reads.
struct PublicCaptionProof: Sendable {
    static let byteLimit = 1_048_576
    let url: URL
    private let digest: Data
    private let received: TimeInterval
    let allowsCast: Bool

    var isWebVTT: Bool { url.pathExtension == "vtt" }
    var title: String { isWebVTT ? "Public WebVTT" : "Public SRT" }
    var language: String { String(url.lastPathComponent.prefix { $0 != "." }) }

    static func address(_ raw: String) -> URL? {
        guard raw.utf8.count <= 240, raw.hasPrefix("https://"),
              let url = URL(string: raw), url.absoluteString == raw,
              let host = url.host, raw == "https://" + host + url.path,
              host.range(of: #"\A(?:[a-z][a-z0-9-]{0,22}[a-z0-9]?\.){1,4}[a-z]{2,16}\z"#,
                         options: .regularExpression) != nil,
              !host.hasSuffix(".ts.net"),
              !host.split(separator: ".").contains(where: { $0.hasPrefix("xn--") || $0.hasSuffix("-") }),
              let suffix = host.split(separator: ".").last,
              !["localhost", "local", "localdomain", "internal", "home", "lan", "invalid", "arpa",
                "test", "example", "onion", "corp", "private"].contains(String(suffix)),
              url.path.range(of: #"\A/(?:captions/|subtitles/)?(?:tt[0-9]{1,12}/(?:s[0-9]{1,3}e[0-9]{1,4}/)?)?[a-z]{2,3}(?:-[A-Z][a-z]{3})?(?:-(?:[A-Za-z]{2}|[0-9]{3}))?(?:\.(?:forced|sdh|cc))?\.(?:vtt|srt)\z"#,
                             options: .regularExpression) != nil else { return nil }
        return url
    }

    init?(url: URL, status: Int, headers: [String: String], data: Data, received: TimeInterval) {
        guard Self.address(url.absoluteString) == url, status == 200, received.isFinite,
              (1...Self.byteLimit).contains(data.count),
              let type = headers["content-type"]?.lowercased().replacingOccurrences(of: " ", with: ""),
              !headers.keys.contains(where: {
                  ["set-cookie", "www-authenticate", "location", "content-location", "authorization",
                   "content-encoding", "refresh"].contains($0.lowercased())
              }),
              !headers.contains(where: { name, value in
                  name.lowercased() == "cache-control" &&
                      (value.lowercased().contains("private") || value.lowercased().contains("no-store"))
              }),
              headers["vary"].map({ $0.lowercased() == "accept-encoding" }) ?? true,
              let text = String(data: data, encoding: .utf8),
              text.contains(" --> "), !text.contains("<"), !text.contains("\\"), !text.contains("/"),
              !text.contains("#EXT"), !text.contains("{"), !text.utf8.contains(0),
              text.range(of: #"[A-Za-z][A-Za-z0-9+.-]{1,24}:"#,
                         options: .regularExpression) == nil else { return nil }
        if url.pathExtension == "vtt" {
            guard ["text/vtt", "text/vtt;charset=utf-8"].contains(type),
                  text.hasPrefix("WEBVTT\n\n") || text.hasPrefix("WEBVTT\r\n\r\n") else { return nil }
        } else {
            guard ["application/x-subrip", "text/srt"].contains(where: { type == $0 || type == $0 + ";charset=utf-8" }),
                  text.replacingOccurrences(of: "\r\n", with: "\n").range(of: #"\A[0-9]{1,6}\n[0-9]{2}:[0-5][0-9]:[0-5][0-9],[0-9]{3} --> [0-9]{2}:[0-5][0-9]:[0-5][0-9],[0-9]{3}\n"#,
                             options: .regularExpression) != nil else { return nil }
        }
        self.url = url
        self.allowsCast = url.pathExtension == "vtt" && headers["access-control-allow-origin"] == "*"
            && headers["access-control-allow-credentials"] == nil
        self.digest = Data(SHA256.hash(data: data))
        self.received = received
    }

    func usable(at now: TimeInterval) -> Bool { (0...600).contains(now - received) }

    func release(verified: Self, consent: Bool, current: Bool, now: TimeInterval,
                 forCast: Bool = false) -> ExternalSubtitle? {
        guard consent, current, usable(at: now), verified.received >= received,
              !forCast || (allowsCast && verified.allowsCast),
              url.absoluteString == verified.url.absoluteString, digest == verified.digest else { return nil }
        let subtitle = ExternalSubtitle(url: url, verifiedAt: verified.received)
        return subtitle.isFresh(at: now) ? subtitle : nil
    }
}

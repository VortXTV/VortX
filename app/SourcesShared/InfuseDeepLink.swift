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
        selected ? "VortX keeps subtitle files private. Choose a track from the video in Infuse." : nil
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

/// The subtitle the viewer chose, handed to another player with the video. Only a web address that other app can
/// fetch for itself is kept: a file inside VortX, a `data:` subtitle and anything VortX serves on this device's own
/// loopback are out of its reach, so they are never handed over. Only players whose own documentation names a
/// subtitle parameter receive it (Infuse's `sub`).
struct ExternalSubtitle: Equatable, Sendable {
    let url: URL

    init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              !host.isEmpty, !Self.isLoopback(host) else { return nil }
        self.url = url
    }

    private static func isLoopback(_ host: String) -> Bool {
        host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "0.0.0.0"
            || host.hasPrefix("127.")
    }
}

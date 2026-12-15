import Foundation

/// Cross-platform "resolve a trailer to a playable URL" type, compiled into every target
/// (SourcesShared is in all of them). A meta's trailer is either a direct (non-YouTube) stream
/// URL or a YouTube id; this collapses both into one `playableURL` the players can hand to libmpv.
///
/// YouTube trailers resolve to a playable URL with NO embedded server. `playableURL` uses the always-remote
/// `StremioServer.trailerResolverBase` (`trailer.vortx.tv/yt/{id}`); at play time the players additionally try
/// the on-device `YouTubeDirectResolver` (InnerTube) plus the local `VXTrailerProxy` (127.0.0.1) first. So a
/// YouTube-only trailer has a `playableURL` on EVERY scheme, Lite included, and the tvOS Trailer button shows
/// there too. `watchURL` is the public youtube.com link for surfaces that open an external player (iOS/macOS).
struct TrailerRequest: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let youTubeID: String?
    /// A non-YouTube `trailerStreams` url, if the meta carried a direct stream.
    let directURL: URL?
    /// Release year (4 digits) + media type ("movie"/"series"): the key the `/clip` resolver matches a
    /// trailer on (Apple iTunes preview, by title+year), since iTunes has no id we can pass. Defaulted so
    /// callers that lack a year/type (e.g. a home board-row hero) still build a title-only /clip request.
    var year: String? = nil
    var mediaType: String = "movie"
    /// IMDb id (`tt...`) when known: the `/clip` worker keys on it (KinoCheck) to fetch the exact
    /// trailer/clip, preferred over title+year matching. nil for tmdb:/kitsu: catalog ids.
    var imdbID: String? = nil

    /// The libmpv-playable URL for the muted, looping AMBIENT in-hero clip: a direct (non-YouTube) trailer
    /// stream when the meta carried one, else the `/yt/{id}` native resolver URL for the meta's YouTube id
    /// (`StremioServer.trailerResolverBase` + `/yt/{id}`, the SAME path the full Trailer button and our
    /// YouTube URL playback use). The R2 `trailer.vortx.tv/clip` ambient snippet has been RETIRED (owner
    /// directive): now that `/yt` plays the real trailer directly, the ambient background loop is that same
    /// full trailer, just played muted + looping. This is a thin ambient alias of `nativeFullTrailerURL()`.
    ///
    /// FAIL-SOFT: no direct stream and no YouTube id -> nil, and every consumer keeps its still backdrop (no
    /// error is surfaced). A 404 / timeout / undeployed resolver likewise surfaces to the player as
    /// `endFileError` -> still backdrop. A direct stream is always preferred over the resolver. Consumed by
    /// tvOS (`TVInHeroTrailerView` via the detail `heroTrailerLayer` + `HomeHeroTrailerModel`) and the iOS
    /// detail hero's last-resort ambient branch; the WKWebView IFrame (`InHeroYouTubeTrailerView`) using
    /// `youTubeID` is the no-server / Lite fallback where the `/yt` route is unavailable.
    var playableURL: URL? {
        nativeFullTrailerURL()
    }

    /// The public YouTube watch link, for surfaces that open trailers externally.
    var watchURL: URL? {
        Self.videoID(youTubeID).flatMap { URL(string: "https://www.youtube.com/watch?v=\($0)") }
    }

    /// The FULL-trailer NATIVE playback URL (owner FINAL architecture, HARD): a direct (non-YouTube) trailer
    /// stream when the meta carried one, else the embedded/remote server's `/yt/{id}` resolver (server.js:
    /// InnerTube ANDROID client -> a direct media URL that libmpv/AVPlayer plays natively). This is the SAME
    /// path our YouTube/Twitch URL playback already uses - NOT the trailer.vortx.tv/clip route (that is only
    /// the 10s ambient billboard snippet) and NOT any full-trailer R2 route (the owner rejected R2 full-trailer
    /// storage). Server-gated: on the Lite build (no embedded server) a YouTube-only trailer returns nil, so
    /// the caller falls back to the 10s ambient clip / hides the button - no error screen.
    ///
    /// `preferredYouTubeID` lets a caller pass a language-selected id (D11) that overrides the meta's default
    /// `youTubeID`; the `?lang=` hint carries the resolved base language so the resolver's own fallback chain
    /// (user-lang -> en -> original/any) matches the client pick. The shape MATCHES tvOS `resolveFullTrailerURL`
    /// exactly so a warmed resolve is shared across platforms.
    func nativeFullTrailerURL(preferredYouTubeID: String? = nil, languageCode: String? = nil) -> URL? {
        if let direct = Self.directVideoURL(directURL?.absoluteString) { return direct }
        guard let yt = Self.videoID(preferredYouTubeID) ?? Self.videoID(youTubeID) else { return nil }
        var c = URLComponents(string: "\(StremioServer.trailerResolverBase)/yt/\(yt)")
        let lang = (languageCode?.isEmpty == false) ? languageCode : nil
        if let lang { c?.queryItems = [URLQueryItem(name: "lang", value: lang)] }
        return c?.url
    }

    /// This is a syntactic allow-list for a single progressive media file. The trailer
    /// player does not receive credentials, headers, manifests or arbitrary URL schemes.
    private static func directVideoURL(_ raw: String?) -> URL? {
        guard let raw, raw.utf8.count <= 2048, raw.hasPrefix("https://"),
              raw.utf8.allSatisfy({ (33...126).contains($0) }),
              !raw.lowercased().contains(".m3u8"), // matches the player router, including double suffixes
              !raw.replacingOccurrences(of: "%20", with: "").contains("%"),
              !raw.contains("\\"), !raw.contains("@"),
              let parts = URLComponents(string: raw), parts.port == nil || parts.port == 443, parts.user == nil,
              parts.password == nil, parts.query == nil, parts.fragment == nil,
              let host = parts.host?.lowercased(), host.utf8.count <= 253,
              raw.dropFirst(8).prefix(while: { $0 != "/" }).lowercased() == host + (parts.port == nil ? "" : ":443"),
              let url = parts.url, url.absoluteString == raw,
              ["mp4", "m4v", "mov", "webm"].contains(url.pathExtension.lowercased()),
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let suffix = labels.last, suffix.count >= 2,
              suffix.utf8.allSatisfy({ (97...122).contains($0) }),
              !["local", "localdomain", "lan", "localhost", "internal", "home", "arpa", "onion", "corp"].contains(String(suffix)),
              labels.allSatisfy({ label in
                  (1...63).contains(label.count) && label.first != "-" && label.last != "-"
                      && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        return url
    }

    static func videoID(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count == 11, raw.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else { return nil }
        return raw
    }

    private static func linkedVideoID(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if let bare = videoID(raw) { return bare }
        // Legacy links only contribute a validated ID. The supplied URL is never opened.
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased(), url.user == nil, url.password == nil,
              ["youtu.be", "www.youtu.be", "youtube.com", "www.youtube.com", "m.youtube.com"].contains(host)
        else { return nil }
        return videoID(CoreMetaItem.youTubeID(from: raw))
    }

    /// Direct add-on links are considered only on the explicit Trailer action. A new
    /// link cannot start a hero preview or replace an existing ambient stream.
    static func from(meta: CoreMetaItem, explicit: Bool = false) -> TrailerRequest? {
        let streams = meta.trailerStreams ?? []
        let links = (meta.links ?? []).filter { $0.category.caseInsensitiveCompare("Trailer") == .orderedSame }
        // A second listing cannot strip a stream's provider, proxy headers or alternate source.
        func key(_ url: URL) -> String { (url.host ?? "").lowercased() + url.path }
        let restricted = Set(streams.compactMap { stream -> String? in
            guard stream.ytId != nil || stream.infoHash != nil || stream.nzbUrl != nil || stream.nzbUrls != nil
                    || stream.externalUrl != nil || stream.vortxProvider != nil || stream.behaviorHints?.proxyHeaders != nil
            else { return nil }
            return directVideoURL(stream.url).map(key)
        })
        func admitted(_ raw: String?) -> URL? {
            guard let url = directVideoURL(raw), !restricted.contains(key(url)) else { return nil }
            return url
        }
        let streamURL = streams.lazy.compactMap { admitted($0.url) }.first
        let direct = streamURL ?? (explicit ? links.lazy.compactMap { admitted($0.url) }.first : nil)
        let yt = streams.lazy.compactMap { videoID($0.ytId) }.first
            ?? links.lazy.compactMap { linkedVideoID($0.url) }.first
            ?? links.lazy.compactMap { linkedVideoID($0.name) }.first
        guard direct != nil || yt != nil else { return nil }
        // 4-digit year from releaseInfo ("2024", "2024-2025", "2024-") so /clip can disambiguate the right
        // film/series; nil if not parseable. type is movie/series.
        let yr = (meta.releaseInfo?.prefix(4)).map(String.init)
        let year = (yr?.count == 4 && yr?.allSatisfy(\.isNumber) == true) ? yr : nil
        let imdbID = meta.id.hasPrefix("tt") ? meta.id : nil
        return TrailerRequest(title: meta.name, youTubeID: yt, directURL: direct,
                              year: year, mediaType: meta.type, imdbID: imdbID)
    }
}

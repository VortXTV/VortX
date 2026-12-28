import Foundation
import CryptoKit
import Combine

/// Native in-client MEDIA-SERVER resolution: turn an IMDb id (or title+year) into a DIRECT, streamable
/// HTTPS URL from a personal media server the user runs (Jellyfin / Emby / Plex), so a title the user
/// already owns plays straight from their own box with no add-on. The credentials (server URL + API key +
/// user id) are INJECTED here; the Settings surface is `MediaServersSettingsView` (the same Keychain-backed
/// shape as `DebridKeys`/`DebridKeysView`). This mirrors `DebridResolver` exactly: a `MediaServerProviding`
/// protocol + per-service ACTOR conformers + a `@MainActor` `MediaServerCoordinator`.
///
/// WIRED AND LIVE. `MediaServerSource` (the source-list contributor) calls
/// `MediaServerCoordinator.shared.find(...)`, and that contributor is mounted by the iOS/tvOS detail pages,
/// the tvOS player, and `SourceListModel`, so media-server hits flow into the unified ranked source list like
/// any add-on. `MediaServerCoordinator.reload(configs:)` is the credential seam the Settings surface feeds.
///
/// API focus: JELLYFIN and PLEX are implemented (`JellyfinProvider` / `PlexProvider`). Emby shares almost the
/// same REST surface as Jellyfin (parameterize the host header / auth scheme) and is served through the
/// Jellyfin provider's compatible REST calls.

// MARK: - Value types

/// Which media-server product a config points at. Jellyfin and Plex are implemented; Emby rides the
/// Jellyfin-compatible REST surface.
enum MediaServerKind: String, Sendable, CaseIterable {
    case jellyfin, emby, plex
}

/// The injectable credentials for one media server, supplied by `MediaServersSettingsView` (the
/// Keychain-backed Settings surface, like `DebridKeys`).
/// `baseURL` is the server root the user pastes, e.g. `https://jelly.example.com` or `http://192.168.1.10:8096`.
struct MediaServerConfig: Sendable, Equatable {
    let kind: MediaServerKind
    let baseURL: String   // server root, no trailing path; scheme required (primary = urls.first)
    let apiKey: String    // Jellyfin/Emby API key (or Plex per-server access token)
    let userId: String    // the Jellyfin user whose library to search (empty = server-wide where allowed)
    /// Stable server identity (group ids, keychain accounts, sync merge key). Stamped on every hit so the
    /// source list can badge + dedup across configs. Defaulted so the groundwork's 4-arg init still compiles.
    let id: UUID
    /// User-facing badge ("Living Room Plex"), used as the hit's `serverName` and the source group's label.
    let displayName: String
    /// Ordered connection candidates. Plex returns several (local / remote / relay); Jellyfin & Emby have one.
    /// The provider tries them in order; `baseURL` is the primary (urls.first) for the single-URL path.
    let urls: [String]

    init(kind: MediaServerKind, baseURL: String, apiKey: String, userId: String,
         id: UUID = UUID(), displayName: String = "", urls: [String] = []) {
        self.kind = kind
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.userId = userId
        self.id = id
        self.displayName = displayName.isEmpty ? (URL(string: baseURL)?.host ?? kind.rawValue) : displayName
        self.urls = urls.isEmpty ? [baseURL] : urls
    }
}

struct ServerDownloadPermission: Decodable, Sendable {
    let allowed: Bool
    init(from decoder: Decoder) {
        allowed = (try? decoder.singleValueContainer().decode(Bool.self)) == true
    }
}

/// Read language tags only from the stream table for this exact edition.
/// A malformed optional tag must not discard a playable server result.
struct ServerEmbeddedTracks: Equatable, Sendable {
    struct Language: Decodable {
        let code: String?
        init(from decoder: Decoder) {
            let tag = try? decoder.singleValueContainer().decode(String.self)
            if let tag, tag.utf8.count <= 16,
               tag.wholeMatch(of: #/[A-Za-z]{2,3}(?:[-_][A-Za-z0-9]{2,8})?/#) != nil {
                code = String(tag.prefix(while: \.isLetter)).lowercased()
            } else { code = nil }
        }
    }
    struct Index: Decodable {
        let valid: Bool
        init(from decoder: Decoder) {
            let index = try? decoder.singleValueContainer().decode(Int.self)
            valid = index.map { (0...16384).contains($0) } ?? false
        }
    }
    enum Track { case audio(String), caption(String) }
    var audio = [String]()
    var captions = [String]()
    init(_ tracks: [Track] = []) {
        for track in tracks.prefix(128) {
            switch track {
            case .audio(let code): if !audio.contains(code) { audio.append(code) }
            case .caption(let code): if !captions.contains(code) { captions.append(code) }
            }
        }
    }
}

/// A matched media-server item with its resolved direct-play URL. The `streamURL` is the static
/// direct-play endpoint (`?static=true`), i.e. the original file streamed without transcoding.
struct MediaServerHit: Sendable, Equatable {
    /// Which server this hit came from (so the UI can label / dedup across configs).
    let kind: MediaServerKind
    let itemId: String
    let name: String
    /// Stremio-style coarse type for the matched item: "movie" or "episode".
    let type: String
    /// Container/extension from the chosen MediaSource (e.g. "mkv", "mp4"), when the server reports it.
    let container: String?
    /// Vertical resolution from the chosen MediaSource's video stream (e.g. 1080, 2160), when reported.
    let resolution: Int?
    /// The playable direct-play URL (static stream of the original file).
    let streamURL: URL
    /// A short-lived, loopback-only route for the authenticated original file.
    var playbackRoute: URL?
    /// The originating server's stable id + display name (badging + source group identity).
    let serverId: UUID
    let serverName: String
    /// File size in bytes, when the server reports it (feeds the ranking size cap + display).
    let sizeBytes: Int64?
    /// The source file name, when the server reports it (feeds the quality parser: remux / HDR / codec tags).
    let fileName: String?
    let editionID: String
    var editionName: String?
    let durationMS: Int64?
    let externalSubtitleCount: Int
    let formatDetails: [String]
    var embeddedTracks = ServerEmbeddedTracks()
    var editionDigest: String?
    var originalPart: String?
    var originalRevision: String?
    var originalCount: Int?
    var originalTicks: Int64?
    var originalDownloadAllowed: Bool?
    var multipart: PlexMultipart?

    /// A spanning file is playable as a whole. It cannot be treated as an
    /// independent original or a separate server watched mark for each episode.
    func withSpan(_ first: Int?, _ last: Int?) -> Self {
        guard type == "episode", let first, let last, first < last else { return self }
        var result = self
        result.editionName = [String(localized: "Episodes \(first)–\(last)"), editionName]
            .compactMap { $0 }.joined(separator: " · ")
        result.originalDownloadAllowed = false
        return result
    }

    /// Only a verified single file can use this binding. The credential binds the
    /// remaining file to this particular grant, including servers without a separate user id.
    func boundEdition(token: String, user: String, part: String, version: String?,
                      count: Int? = nil, ticks: Int64? = nil, canDownload: Bool? = nil) -> Self {
        guard multipart == nil, !token.isEmpty, !part.isEmpty, !itemId.isEmpty, !editionID.isEmpty,
              kind == .plex || !user.isEmpty, let sizeBytes, sizeBytes > 0,
              let durationMS, durationMS > 0,
              var location = URLComponents(url: streamURL, resolvingAgainstBaseURL: false) else { return self }
        location.query = nil
        location.fragment = nil
        guard let path = location.string else { return self }
        let fields: [String?] = ["server-file-v1", serverId.uuidString, kind.rawValue, user, path,
            type, itemId, editionID, part, String(sizeBytes), String(durationMS), fileName, container, version]
        guard let bytes = try? JSONEncoder().encode(fields) else { return self }
        var copy = self
        copy.originalPart = part
        copy.originalRevision = version
        copy.originalCount = count
        copy.originalTicks = ticks
        copy.originalDownloadAllowed = canDownload
        copy.editionDigest = HMAC<SHA256>.authenticationCode(for: bytes, using: SymmetricKey(data: Data(token.utf8)))
            .map { String(format: "%02x", $0) }.joined()
        return copy
    }

    // Only an exact, unique provider-id match can link a history item. A title search may still play.
    var watchTitle: String?
    var watchSeries: String?
    var watchSeason: Int?
    var watchEpisode: Int?
    var watchVersion: String?
    var editionKey: String { "\(kind.rawValue)|\(itemId)|\(editionID)" }
}

/// No title match permits the usual fallback. A matched but inaccessible or
/// split edition never authorises a different title search or a first-part URL.
struct MediaServerMatches: Sendable {
    var hits: [MediaServerHit] = []
    var omitted = false
    var matchedSeries = false
    var partial = false
    var ambiguous = false
    var matched: Bool { matchedSeries || omitted || partial || ambiguous || !hits.isEmpty }
    var declarations: [String: [String: Int]] = [:]

    /// Count declarations before filtering. A broken body or denied copy
    /// with the same item and edition id still makes that id ambiguous.
    mutating func record<T: Decodable>(_ entries: [MediaServerEntry<T>]?, itemID: String) {
        for entry in entries ?? [] {
            for id in entry.identifiers { declarations[itemID, default: [:]][id, default: 0] += 1 }
        }
    }

    mutating func include(_ hit: MediaServerHit?) {
        if let hit { hits.append(hit) } else { omitted = true }
    }

    mutating func rejectAmbiguous() {
        let counts = declarations
        let count = hits.count
        hits.removeAll { counts[$0.itemId]?[$0.editionID] != 1 }
        if hits.count != count { omitted = true }
        hits.sort { $0.editionKey < $1.editionKey }
    }
}

/// An invalid rendition (for instance an overflowing size) cannot suppress
/// independently valid alternatives. Parts themselves always decode as a unit.
struct MediaServerEntry<Value: Decodable>: Decodable {
    private enum Key: String, CodingKey, CaseIterable { case source = "Id", media = "id" }
    let identifiers: Set<String>
    let value: Value?
    init(from decoder: Decoder) throws {
        var ids = Set<String>()
        if let fields = try? decoder.container(keyedBy: Key.self) {
            for key in Key.allCases {
                if let value = try? fields.decode(String.self, forKey: key) { ids.insert(value) }
                else if let number = try? fields.decode(Int64.self, forKey: key) { ids.insert(String(number)) }
            }
        }
        identifiers = ids
        value = ids.count == 1 ? (try? Value(from: decoder)) : nil
    }
}

enum MediaServerError: Error, Equatable {
    case noServer
    case invalidConfig          // missing/garbage base URL or credentials
    case authFailed             // 401 from the server
    case accessDenied           // 403 is not proof of invalid credentials or pending approval
    case notFound               // no item matched
    case providerError(String)  // network/decode/other server-reported failure
}

// MARK: - Protocol

/// A single media server's resolver. Actor-isolated: each owns its own `URLSession` and serial work, so
/// the coordinator can fan a query out across configured servers concurrently with Sendable captures.
protocol MediaServerProviding: Sendable {
    var kind: MediaServerKind { get }

    /// Find by IMDb id. For series, pass `season`/`episode` to resolve the SxEy episode item (the series is
    /// resolved first, then its child episode). Returns empty matches on a clean no-match; throws `MediaServerError`
    /// on auth/network failure.
    func findByImdb(_ ttId: String, season: Int?, episode: Int?) async throws -> MediaServerMatches

    /// Title+year fallback when no IMDb id is available (or it did not match). For series, `season`/`episode`
    /// resolve the episode within the matched series.
    func findByTitle(_ title: String, year: Int?, season: Int?, episode: Int?,
                     expectedID: String?) async throws -> MediaServerMatches
}

/// A provider can cap any page below the requested limit. Only advance by the
/// returned count, and never combine conflicting offsets, totals or item identities.
struct MediaServerPages<Row> {
    var rows: [Row] = []
    private var seen = Set<String>()
    private var expected: Int?
    private var previous: Data?
    private(set) var complete = false

    mutating func append(_ page: [Row], offset: Int?, total: Int?, limit: Int, payload: Data,
                         id: (Row) -> String?) -> Bool {
        let start = rows.count
        // Stop on a replay, but withdraw a changed ID before filtering on title, type or season.
        if payload == previous { return false }
        var conflicts = Set<String>()
        for key in page.compactMap(id) where !seen.insert(key).inserted { conflicts.insert(key) }
        if !conflicts.isEmpty { rows.removeAll { id($0).map(conflicts.contains) == true } }
        if start > 0, (offset ?? start) != start || total != expected { return false }
        for row in page.prefix(limit) where id(row).map(conflicts.contains) != true { rows.append(row) }
        guard conflicts.isEmpty else { return false }
        guard page.count <= limit, (offset ?? start) == start else { return false }
        // A short legacy reply without a declared total may be used for
        // playback, but is not sufficient to grant history access.
        guard let total else { complete = page.count < limit; return false }
        expected = total
        complete = rows.count == total
        guard !page.isEmpty, rows.count < total else { return false }
        previous = payload
        return true
    }

    func checkInterruption(_ error: Error) throws {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
        if let failure = error as? MediaServerError, failure == .authFailed || failure == .accessDenied { throw error }
        if rows.isEmpty && !(error is MediaServerPageLimit) { throw error }
    }
}

struct MediaServerPageLimit: Error {}

/// Missing ends describe one episode. A declared but invalid end rules out
/// only that file, without hiding independent episodes in the same response.
struct MediaServerEpisodeEnd: Decodable {
    let value: Int
    init(from decoder: Decoder) throws {
        let field = try decoder.singleValueContainer()
        if let number = try? field.decode(Int32.self) { value = Int(number) }
        else if let text = try? field.decode(String.self), let number = Int32(text), String(number) == text {
            value = Int(number)
        } else { value = -1 }
    }
}

// MARK: - Shared helpers

enum MediaServerResolve {
    /// A loopback host is shared with unrelated streams. Match only the
    /// exact route attached to the selected source in this player session.
    static func playbackFailure(selected: URL?, active: URL?) -> String? {
        guard let selected, let active,
              selected.absoluteString.utf8.elementsEqual(active.absoluteString.utf8) else { return nil }
        return String(localized: "This server file didn’t load. Check server access or choose another source.")
    }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
        }
    }

    static func label(_ raw: String?, token: String) -> String? {
        guard let text = MediaServerAuth.safeLabel(raw, token: token)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.utf8.count <= 192,
              text.rangeOfCharacter(from: .controlCharacters) == nil,
              !text.contains("/"), !text.contains("\\") else { return nil }
        return text
    }

    /// The player's width buckets also recognise a cropped scope frame.
    static func resolution(_ width: Int?, _ height: Int?) -> Int? {
        let w = width.flatMap { (1...32768).contains($0) ? $0 : nil } ?? 0
        let h = height.flatMap { (1...32768).contains($0) ? $0 : nil } ?? 0
        let lines = max(h, w >= 3200 ? 2160 : w >= 1800 ? 1080 : w >= 1200 ? 720 : 0)
        return [2160, 1440, 1080, 720, 576, 540, 480, 360, 240].first { lines + lines / 20 >= $0 }
    }

    static func format(width: Int?, height: Int?, range: String?, profile: String?,
                       bitrate: Int64?, subtitles: Int, token: String) -> [String] {
        var result: [String] = []
        if let width, let height, (1...32768).contains(width), (1...32768).contains(height) {
            result.append("\(width)×\(height)")
        }
        if let value = label(range, token: token) { result.append(value) }
        if let value = label(profile, token: token) { result.append(value) }
        if let bitrate, bitrate > 0 { result.append(String(format: "%.1f Mbps", Double(bitrate) / 1_000_000)) }
        if subtitles > 0 { result.append(String(localized: "External subtitles: \(subtitles)")) }
        return result
    }

    static func usableContainer(_ text: String?) -> Bool {
        guard let text else { return true }
        let value = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return !["iso", "dvd", "bluray", "bdmv", "img", "m3u8", "mpd", "mpls", "ifo"].contains(value)
    }

    /// Normalize a user-pasted base URL: trim, drop a trailing slash, require an http(s) scheme. Returns nil
    /// when it cannot be made into a usable root (so callers fail soft as `.invalidConfig`).
    static func normalizedBase(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        while s.hasSuffix("/") { s.removeLast() }
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = u.host, !host.isEmpty,
              u.user == nil, u.password == nil, u.query == nil, u.fragment == nil,
              !s.contains("\\"), (1...65535).contains(u.port ?? 80) else { return nil }
        return s
    }

    /// Score a Jellyfin Episode item against a SxEy target using its `ParentIndexNumber` (season) and
    /// `IndexNumber` (episode). Exact match = 2; episode-only match (season unknown on the item) = 1;
    /// otherwise 0. Lets us pick the right episode when a series query returns the whole season.
    static func episodeMatchScore(parentIndex: Int?, index: Int?, season: Int, episode: Int) -> Int {
        guard let index, index == episode else { return 0 }
        if let parentIndex { return parentIndex == season ? 2 : 0 }
        return 1
    }
}

// MARK: - Jellyfin provider

/// The original file is retrieved using a single MediaBrowser header on the
/// linked-file route. Only Emby retains its legacy direct transport.
///
/// Lookup: `GET /Items?Recursive=true&IncludeItemTypes=Movie,Episode&Fields=ProviderIds,Path,MediaSources&
/// AnyProviderIdEquals=imdb.{ttId}`. IMPORTANT: `AnyProviderIdEquals` is honored by the server but has a known
/// reliability bug where it can return the WHOLE library instead of the matched item, so we ALWAYS re-filter the
/// returned items client-side on `ProviderIds.Imdb == ttId` and never trust the server-side filter alone. For
/// series we resolve the SERIES by its IMDb id, then query its episodes (`ParentId` + `IncludeItemTypes=Episode`)
/// and pick the SxEy child by `ParentIndexNumber`/`IndexNumber`.
///
actor JellyfinProvider: MediaServerProviding {
    nonisolated let kind: MediaServerKind
    private let base: String
    private let apiKey: String
    private let userId: String
    private let serverId: UUID
    private let serverName: String
    private let session: URLSession

    /// Builds nil from an unusable config so the coordinator can skip it. (The base is pre-normalized.)
    init?(config: MediaServerConfig) {
        guard config.kind == .jellyfin || config.kind == .emby,
              let base = MediaServerResolve.normalizedBase(config.baseURL),
              !config.apiKey.isEmpty,
              config.kind == .emby || (MediaServerAuth.jellyfinHeader(token: config.apiKey) != nil
                  && MediaServerResolve.validID(config.userId)) else { return nil }
        self.kind = config.kind
        self.base = base
        self.apiKey = config.apiKey
        self.userId = config.userId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.serverId = config.id
        self.serverName = MediaServerResolve.label(config.displayName, token: config.apiKey) ?? config.kind.rawValue
        self.session = MediaServerAuth.client
    }

    // MARK: Decodable shapes (only the fields we read)

    /// `GET /Items` envelope.
    private struct ItemsResponse: Decodable {
        let items: [Item]?
        let start, total: Int?
        enum CodingKeys: String, CodingKey {
            case items = "Items", start = "StartIndex", total = "TotalRecordCount"
        }
    }

    private var fileFields: String {
        kind == .jellyfin ? "ProviderIds,Path,MediaSources,Etag,CanDownload,PlayAccess" : "ProviderIds,Path,MediaSources"
    }

    private struct Item: Decodable {
        var completePage = false

        func confirms(_ title: String) -> Bool {
            let provider = title.hasPrefix("tt") ? "imdb" : "tmdb"
            return completePage && providerIds?.keys.filter { $0.lowercased() == provider }.count == 1
        }

        let id: String
        let name: String?
        let type: String?               // "Movie", "Episode", "Series", ...
        let parentIndexNumber: Int?     // season number for an Episode
        let indexNumber: Int?           // episode number for an Episode
        let indexNumberEnd: MediaServerEpisodeEnd?
        let seriesID: String?
        let providerIds: [String: String]?
        let mediaSources: [MediaServerEntry<MediaSource>]?
        let year: Int?
        let partCount, additionalPartCount, hasAdditionalParts, additionalParts: PartField?
        let videoType: String?
        let isPlaceHolder: Bool?
        let playAccess: String?
        let etag: String?
        let sourceCount: Int?
        let canDownload: ServerDownloadPermission?
        enum CodingKeys: String, CodingKey {
            case sourceCount = "MediaSourceCount"
            case id = "Id", name = "Name", type = "Type"
            case additionalPartCount = "AdditionalPartCount", hasAdditionalParts = "HasAdditionalParts", additionalParts = "AdditionalParts"
            case parentIndexNumber = "ParentIndexNumber", indexNumber = "IndexNumber", seriesID = "SeriesId"
            case indexNumberEnd = "IndexNumberEnd", canDownload = "CanDownload"
            case providerIds = "ProviderIds", mediaSources = "MediaSources", year = "ProductionYear"
            case partCount = "PartCount", videoType = "VideoType", isPlaceHolder = "IsPlaceHolder", playAccess = "PlayAccess", etag = "Etag"
        }

        /// A provider id by key, case-insensitively ("Imdb"/"Tmdb" are canonical; be lenient).
        func providerId(_ key: String) -> String? {
            guard let ids = providerIds else { return nil }
            let values = Set(ids.filter { $0.key.lowercased() == key.lowercased() }.values)
            return values.count == 1 ? values.first : nil
        }
        var consistentIDs: Bool {
            guard let providerIds else { return true }
            return ["imdb", "tmdb"].allSatisfy { key in
                Set(providerIds.filter { $0.key.lowercased() == key }.values).count <= 1
            }
        }
    }

    /// Parse a VortX detail id into a Jellyfin `AnyProviderIdEquals` value + a client-side verifier. Supports
    /// imdb (`tt...`) and tmdb (`tmdb:123`). The verifier re-checks the returned item client-side because the
    /// `AnyProviderIdEquals` server filter has a known whole-library bug (never trust the server filter alone).
    private static func providerQuery(for id: String) -> (equals: String, verify: @Sendable (Item) -> Bool)? {
        let s = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("tt") { return ("imdb.\(s)", { $0.providerId("imdb") == s }) }
        if s.hasPrefix("tmdb:") {
            let n = String(s.dropFirst("tmdb:".count))
            guard !n.isEmpty else { return nil }
            return ("tmdb.\(n)", { $0.providerId("tmdb") == n })
        }
        return nil
    }

    /// A malformed part declaration disqualifies only its own item or source.
    /// Never decode the contents of a non-empty list just to reject a split file.
    private enum PartField: Decodable, Equatable {
        case count(Int), flag(Bool), emptyList, invalid

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let count = try? value.decode(Int.self) { self = .count(count) }
            else if let flag = try? value.decode(Bool.self) { self = .flag(flag) }
            else if let parts = try? decoder.unkeyedContainer(), parts.isAtEnd { self = .emptyList }
            else { self = .invalid }
        }

        static func single(_ count: Self?, _ additionalCount: Self?, _ hasAdditional: Self?, _ additional: Self?) -> Bool {
            (count ?? .count(1)) == .count(1) && (additionalCount ?? .count(0)) == .count(0) &&
            (hasAdditional ?? .flag(false)) == .flag(false) && (additional ?? .emptyList) == .emptyList
        }
    }

    private struct MediaSource: Decodable {
        let id, name, container, path, videoType, isoType: String?
        let size, bitrate, ticks: Int64?
        let partCount, additionalPartCount, hasAdditionalParts, additionalParts: PartField?
        let direct, opening, closing: Bool?
        let canDownload: ServerDownloadPermission?
        let requiredHeaders: [String: String]?
        let mediaStreams: [MediaStream]?
        enum CodingKeys: String, CodingKey {
            case id = "Id", name = "Name", container = "Container", path = "Path", size = "Size"
            case additionalPartCount = "AdditionalPartCount", hasAdditionalParts = "HasAdditionalParts", additionalParts = "AdditionalParts"
            case mediaStreams = "MediaStreams", bitrate = "Bitrate", ticks = "RunTimeTicks"
            case videoType = "VideoType", partCount = "PartCount", isoType = "IsoType"
            case canDownload = "CanDownload"
            case direct = "SupportsDirectPlay", opening = "RequiresOpening", closing = "RequiresClosing"
            case requiredHeaders = "RequiredHttpHeaders"
        }
    }
    private struct MediaStream: Decodable {
        let type, range, rangeType, profile: String?
        let width, height: Int?
        let external: Bool?
        let language: ServerEmbeddedTracks.Language?
        var embedded: ServerEmbeddedTracks.Track? {
            guard external == false, let code = language?.code else { return nil }
            if type == "Audio" { return .audio(code) }
            if type == "Subtitle" { return .caption(code) }
            return nil
        }
        enum CodingKeys: String, CodingKey {
            case type = "Type", width = "Width", height = "Height", range = "VideoRange"
            case rangeType = "VideoRangeType", profile = "Profile", external = "IsExternal", language = "Language"
        }
    }

    // MARK: Lookup

    /// Find by a VortX provider id (imdb `tt...` or tmdb `tmdb:123`). The name is kept for the protocol; both
    /// schemes are supported so a tmdb-only detail page still resolves against a tmdb-tagged library.
    func findByImdb(_ ttId: String, season: Int?, episode: Int?) async throws -> MediaServerMatches {
        guard let q = Self.providerQuery(for: ttId) else { return .init() }
        let series = season != nil && episode != nil
        let page = try await queryItems([
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: series ? "Series" : "Movie,Episode"),
            URLQueryItem(name: "Fields", value: series ? "ProviderIds" : fileFields),
            URLQueryItem(name: "AnyProviderIdEquals", value: q.equals),
        ], limit: 50)
        let matches = page.rows.filter { $0.type == (series ? "Series" : "Movie") && $0.consistentIDs && q.verify($0) }
        var result: MediaServerMatches
        if let season, let episode {
            guard matches.count == 1, let show = matches.first else {
                return .init(partial: !page.complete, ambiguous: matches.count > 1)
            }
            result = try await self.episode(inSeries: show.id, season: season, episode: episode,
                                            watchTitle: show.confirms(ttId) ? ttId : nil)
        } else {
            result = hits(for: matches, watchTitle: ttId)
        }
        if !page.complete { result.partial = true }
        return result
    }

    func findByTitle(_ title: String, year: Int?, season: Int?, episode: Int?,
                     expectedID: String?) async throws -> MediaServerMatches {
        let term = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return .init() }
        let series = season != nil && episode != nil
        let type = series ? "Series" : "Movie"
        var query = [
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: type),
            URLQueryItem(name: "Fields", value: series ? "ProviderIds" : fileFields),
            URLQueryItem(name: "SearchTerm", value: term),
        ]
        if let year { query.append(URLQueryItem(name: "Years", value: String(year))) }
        let page = try await queryItems(query, limit: 20)
        guard page.complete else { return .init(partial: true) }
        let matches = page.rows.filter { item in
            guard item.type == type, item.consistentIDs, item.name?.caseInsensitiveCompare(term) == .orderedSame,
                  year == nil || item.year == year else { return false }
            guard let expectedID, let expected = Self.providerQuery(for: expectedID),
                  let namespace = expected.equals.split(separator: ".").first else { return true }
            let hasID = item.providerIds?.keys.contains { $0.lowercased() == namespace } == true
            return !hasID || expected.verify(item)
        }
        guard matches.count <= 1 else { return .init(ambiguous: true) }
        if let season, let episode, let show = matches.first {
            let result = try await self.episode(inSeries: show.id, season: season, episode: episode)
            return result.partial ? .init(partial: true) : result
        }
        return hits(for: matches)
    }

    /// Only the selected show's scoped episode list can supply an omitted
    /// SeriesId. An explicit conflicting parent is never a match.
    private func episode(inSeries seriesId: String, season: Int, episode: Int,
                         watchTitle: String? = nil) async throws -> MediaServerMatches {
        guard MediaServerResolve.validID(seriesId), !seriesId.contains(apiKey) else { return .init(omitted: true) }
        let page = try await queryItems([
            URLQueryItem(name: "ParentId", value: seriesId),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: "Episode"),
            URLQueryItem(name: "Fields", value: fileFields),
        ], limit: 200)
        let matches = page.rows.filter { item in
            guard item.type == "Episode", item.parentIndexNumber == season,
                  item.seriesID == nil || item.seriesID == seriesId, let first = item.indexNumber, first > 0 else { return false }
            return first <= episode && episode <= (item.indexNumberEnd?.value ?? first)
        }
        var result = hits(for: matches, watchTitle: watchTitle, series: seriesId)
        result.matchedSeries = true
        result.partial = !page.complete
        return result
    }

    private func hits(for items: [Item], watchTitle: String? = nil, series: String? = nil) -> MediaServerMatches {
        var matches = MediaServerMatches()
        for item in items {
            matches.record(item.mediaSources, itemID: item.id)
            guard item.isPlaceHolder != true, item.playAccess == nil || item.playAccess == "Full",
                  item.videoType == nil || item.videoType == "VideoFile",
                  PartField.single(item.partCount, item.additionalPartCount, item.hasAdditionalParts, item.additionalParts),
                  let sources = item.mediaSources, !sources.isEmpty else { matches.omitted = true; continue }
            for candidate in sources {
                guard let source = candidate.value else { matches.omitted = true; continue }
                matches.include(hit(item, source)?.withSpan(item.indexNumber, item.indexNumberEnd?.value))
            }
        }
        matches.rejectAmbiguous()
        if kind == .jellyfin, let watchTitle, !matches.omitted, matches.hits.count == 1,
           items.count == 1, let item = items.first, item.completePage,
           series != nil || item.confirms(watchTitle), let version = item.etag, !version.isEmpty,
           item.mediaSources?.count == 1, item.sourceCount ?? 1 == 1,
           item.id == matches.hits[0].editionID, item.playAccess == "Full",
           series == nil || (item.seriesID == series && (item.indexNumberEnd == nil || item.indexNumberEnd?.value == item.indexNumber)) {
            matches.hits[0].watchTitle = watchTitle
            matches.hits[0].watchVersion = version
            matches.hits[0].watchSeries = series
            matches.hits[0].watchSeason = series == nil ? nil : item.parentIndexNumber
            matches.hits[0].watchEpisode = series == nil ? nil : item.indexNumber
        }
        return matches
    }

    private func hit(_ item: Item, _ source: MediaSource) -> MediaServerHit? {
        guard let id = source.id, MediaServerResolve.validID(id),
              source.direct != false, source.opening != true, source.closing != true,
              source.requiredHeaders?.isEmpty != false,
              source.isoType == nil, source.videoType == nil || source.videoType == "VideoFile",
              PartField.single(source.partCount, source.additionalPartCount, source.hasAdditionalParts, source.additionalParts),
              (source.size ?? 1) > 0, (source.bitrate ?? 0) >= 0,
              (source.ticks ?? 0) >= 0, MediaServerResolve.usableContainer(source.container),
              MediaServerResolve.usableContainer(source.path.map { ($0 as NSString).pathExtension })
        else { return nil }
        let container = MediaServerResolve.label(source.container, token: apiKey)
        guard let url = streamURL(itemId: item.id, mediaSourceId: id, container: container) else { return nil }
        let video = source.mediaStreams?.first { $0.type == "Video" }
        let subtitles = source.mediaStreams?.filter { $0.type == "Subtitle" && $0.external == true }.count ?? 0
        let filename = MediaServerResolve.label(source.path.map { ($0 as NSString).lastPathComponent }, token: apiKey)
        return MediaServerHit(kind: kind, itemId: item.id, name: MediaServerResolve.label(item.name, token: apiKey) ?? "",
            type: item.type == "Episode" ? "episode" : "movie", container: container,
            resolution: MediaServerResolve.resolution(video?.width, video?.height), streamURL: url,
            serverId: serverId, serverName: serverName, sizeBytes: source.size, fileName: filename, editionID: id,
            editionName: MediaServerResolve.label(source.name, token: apiKey),
            durationMS: source.ticks.flatMap { $0 >= 10000 ? $0 / 10000 : nil }, externalSubtitleCount: subtitles,
            formatDetails: MediaServerResolve.format(width: video?.width, height: video?.height,
                range: video?.rangeType ?? video?.range, profile: video?.profile, bitrate: source.bitrate,
                subtitles: subtitles, token: apiKey),
            embeddedTracks: ServerEmbeddedTracks(source.mediaStreams?.prefix(128).compactMap(\.embedded) ?? []))
            .boundEdition(token: apiKey, user: userId, part: id, version: item.etag,
                          count: item.mediaSources?.count, ticks: source.ticks,
                          canDownload: item.canDownload?.allowed == true && source.canDownload?.allowed != false)
    }

    /// The Jellyfin locator carries no credential, including before route registration.
    private func streamURL(itemId: String, mediaSourceId: String?, container: String?) -> URL? {
        guard MediaServerResolve.validID(itemId),
              !itemId.contains(apiKey), mediaSourceId?.contains(apiKey) != true,
              var comps = URLComponents(string: "\(base)/Videos/\(itemId)/stream") else { return nil }
        var q = [URLQueryItem(name: "static", value: "true")]
        if let mediaSourceId { q.append(URLQueryItem(name: "mediaSourceId", value: mediaSourceId)) }
        if let container, !container.isEmpty { q.append(URLQueryItem(name: "container", value: container)) }
        if kind == .emby { q.append(URLQueryItem(name: "api_key", value: apiKey)) }
        comps.queryItems = q
        return comps.url
    }

    // MARK: HTTP

    /// Run a `GET /Items` query and return the decoded items (empty on a clean empty result).
    private func queryItems(_ extra: [URLQueryItem], limit: Int) async throws -> MediaServerPages<Item> {
        guard var components = URLComponents(string: "\(base)/Items") else { throw MediaServerError.invalidConfig }
        var query = extra
        if !userId.isEmpty { query.append(URLQueryItem(name: "UserId", value: userId)) }
        query.append(URLQueryItem(name: "EnableTotalRecordCount", value: "true"))
        query.append(URLQueryItem(name: "Limit", value: String(limit)))
        let parent = extra.first { $0.name == "ParentId" }?.value
        let types = extra.first { $0.name == "IncludeItemTypes" }?.value?.components(separatedBy: ",") ?? []
        var proof = kind == .jellyfin
        var pages = MediaServerPages<Item>()
        do {
            while true {
                components.queryItems = query + [URLQueryItem(name: "StartIndex", value: String(pages.rows.count))]
                guard let url = components.url else { throw MediaServerError.invalidConfig }
                let data = try await get(url)
                guard let page = try? JSONDecoder().decode(ItemsResponse.self, from: data), let rows = page.items
                else { throw MediaServerError.providerError("invalid response") }
                // Only a counted, strictly decoded listing can grant a watched-state proof.
                proof = proof && page.total != nil && (try? VortxProfileOverlayWitness.decodeObject(json: data)) != nil
                    && rows.allSatisfy { item in
                        guard let type = item.type, types.contains(type), MediaServerResolve.validID(item.id) else { return false }
                        return parent == nil || (item.parentIndexNumber != nil && item.indexNumber != nil && item.seriesID == parent)
                    }
                if !pages.append(rows, offset: page.start, total: page.total, limit: limit, payload: data, id: { $0.id }) { break }
            }
        } catch { try pages.checkInterruption(error) }
        if proof && pages.complete {
            for index in pages.rows.indices { pages.rows[index].completePage = true }
        }
        return pages
    }

    private func get(_ url: URL) async throws -> Data {
        var req = URLRequest(url: url)
        if kind == .jellyfin {
            guard let header = MediaServerAuth.jellyfinHeader(token: apiKey) else { throw MediaServerError.invalidConfig }
            req.setValue(header, forHTTPHeaderField: "Authorization")
        } else {
            req.setValue("MediaBrowser Token=\"\(apiKey)\", Client=\"VortX\", Device=\"VortX\", Version=\"1\"",
                         forHTTPHeaderField: "Authorization")
            req.setValue(apiKey, forHTTPHeaderField: "X-Emby-Token")
        }
        let (data, code) = try await MediaServerCoordinator.discoveryPage(req, session: session)
        if code == 401 { throw MediaServerError.authFailed }
        if code == 403 { throw MediaServerError.accessDenied }
        guard (200...299).contains(code) else { throw MediaServerError.providerError("HTTP \(code)") }
        return data
    }
}

/// A restored server list, a relink with the same identifiers or an A→B→A
/// profile switch all retire the previous request and cache owner.
struct MediaServerOwner: Hashable, Sendable {
    let target: PlaybackMutationTarget
    let revision: UUID

    @MainActor static var current: Self? {
        let profiles = ProfileStore.shared
        let target = PlaybackMutationTarget.capture(core: .shared)
        guard !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              let profile = profiles.active, !profile.isKids, !ProfileStore.activeIsKids(),
              profile.isOwner || !profile.usesOwnAccount,
              case .native(let binding?) = target, binding.profileID == profile.id,
              target.stillOwnsCurrentContext(core: .shared) else { return nil }
        let store = MediaServerStore.shared
        guard store.isCurrent else { return nil }
        return Self(target: target, revision: store.grantRevision)
    }

    /// A shared adult profile can play linked media without exporting private watch history.
    @MainActor static var watchOwner: Self? {
        guard ProfileStore.shared.active?.isOwner == true else { return nil }
        return current
    }

    @MainActor func allows(_ id: UUID) -> Bool {
        self == Self.current && MediaServerStore.shared.servers.contains { $0.id == id && !$0.needsReauth }
    }

    @MainActor static let credentialRejected = PassthroughSubject<UUID, Never>()

    @MainActor func expired(_ id: UUID) {
        guard allows(id) else { return }
        MediaServerStore.shared.markNeedsReauth(id: id)
        Self.credentialRejected.send(id)
    }
}

// MARK: - Coordinator

/// Builds providers from the user's media-server configs and drives the find-by-imdb/title query. Mirrors
/// `DebridCoordinator`: configs in, providers built per `MediaServerKind`, queried CONCURRENTLY (providers are
/// actors, so the captures are Sendable). With no configs it returns `[]`. Called live by `MediaServerSource`
/// (the source-list contributor) on every title and source refresh.
@MainActor
final class MediaServerCoordinator {
    static let shared = MediaServerCoordinator()

    /// One caller-scoped budget per participating server. Actor reentrancy
    /// cannot spend another title’s allowance or inherit a previous cursor.
    @MainActor private final class Search {
        let current: @MainActor @Sendable () -> Bool
        let deadline = MediaServerCoordinator.discoveryClock() + 15
        var remaining = 12
        var bytes = 8_388_608
        var plexBase: String?
        nonisolated init(_ current: @escaping @MainActor @Sendable () -> Bool) { self.current = current }
    }
    @TaskLocal private static var admission: Search?
    static func requestAllowed() -> Bool { !Task.isCancelled && admission?.current() == true }

    @TaskLocal nonisolated static var discoveryClock: @Sendable () -> TimeInterval = {
        ProcessInfo.processInfo.systemUptime
    }

    private static func reservePage() throws -> (time: TimeInterval, bytes: Int) {
        guard requestAllowed(), let admission else { throw CancellationError() }
        let time = admission.deadline - discoveryClock()
        guard time > 0, admission.remaining > 0, admission.bytes > 0 else { throw MediaServerPageLimit() }
        admission.remaining -= 1
        return (time, min(admission.bytes, 2_097_152))
    }

    private static func received(_ count: Int) throws {
        guard requestAllowed(), let admission else { throw CancellationError() }
        guard discoveryClock() < admission.deadline, count <= admission.bytes else { throw MediaServerPageLimit() }
        admission.bytes -= count
    }

    /// The request timeout is an idle timeout. Also cancel a slow stream
    /// at the absolute lookup deadline, even while bytes continue arriving.
    nonisolated static func discoveryPage(_ input: URLRequest, session: URLSession) async throws -> (Data, Int) {
        let budget = try await reservePage()
        var candidate = input
        candidate.timeoutInterval = min(input.timeoutInterval, budget.time)
        let request = candidate
        let (data, status) = try await withThrowingTaskGroup(of: (Data, Int).self) { group in
            group.addTask {
                try Task.checkCancellation()
                let (stream, response) = try await session.bytes(for: request)
                let task = stream.task
                return try await withTaskCancellationHandler {
                    defer { task.cancel() }
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard (200...299).contains(code) else { return (Data(), code) }
                    var bytes = Data()
                    for try await byte in stream {
                        if bytes.count == budget.bytes { throw MediaServerPageLimit() }
                        if bytes.count.isMultiple(of: 4096) { try Task.checkCancellation() }
                        bytes.append(byte)
                    }
                    return (bytes, code)
                } onCancel: { task.cancel() }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(budget.time * 1_000_000_000))
                throw MediaServerPageLimit()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
        if (200...299).contains(status) { try await received(data.count) }
        return (data, status)
    }

    static var plexBase: String? { admission?.plexBase }
    static func acceptPlexBase(_ base: String) throws {
        guard requestAllowed(), let admission, admission.plexBase == nil || admission.plexBase == base
        else { throw CancellationError() }
        admission.plexBase = base
    }

    private var providers: [(UUID, any MediaServerProviding)] = []
    private var installedConfiguration: [MediaServerConfig] = []
    private var watchSelections: [URL: (MediaServerOwner, MediaServerHit)] = [:]

    func watchSelection(route: URL, owner: MediaServerOwner) -> MediaServerHit? {
        guard let (captured, hit) = watchSelections[route], captured == owner,
              owner.allows(hit.serverId), CommunityStreamGateway.shared.isCurrentJellyfinRoute(route) else { return nil }
        return hit
    }

    /// (Re)build providers from the given configs. Call after a config changes (the future Settings surface
    /// will own the config list, like `DebridKeys` owns debrid keys). Unusable configs are skipped.
    func reload(configs: [MediaServerConfig]) {
        watchSelections.removeAll()
        installedConfiguration = configs
        providers = configs.compactMap { config in
            switch config.kind {
            // The two services share a REST surface but use distinct authentication.
            case .jellyfin, .emby: return JellyfinProvider(config: config).map { (config.id, $0) }
            case .plex: return PlexProvider(config: config).map { (config.id, $0) }
            }
        }
    }

    /// Local configuration publication readback, not remote authentication or reachability.
    func matchesInstalledConfiguration(_ configs: [MediaServerConfig]) -> Bool {
        installedConfiguration == configs && providers.count == configs.count
    }

    var hasAnyProvider: Bool { !providers.isEmpty }

    /// One result belongs to one configured server. Messages never include a URL,
    /// response body, HTTP error text or other private diagnostics.
    enum Stage: Sendable {
        case pending, ready, empty, reconnect, denied, unsupported, incomplete, partial, ambiguous, malformed, unavailable, cancelled

        var message: String? {
            switch self {
            case .pending: return String(localized: "Checking for files…")
            case .ready: return nil
            case .empty: return String(localized: "No matching file.")
            case .reconnect: return String(localized: "Sign in again in Media Servers.")
            case .denied: return String(localized: "This account can’t access these files.")
            case .unsupported: return String(localized: "This server can’t look up these files.")
            case .incomplete: return String(localized: "Some versions are incomplete or unavailable.")
            case .partial: return String(localized: "Couldn’t check all matches.")
            case .ambiguous: return String(localized: "Several titles match. Check the year or title ID.")
            case .malformed: return String(localized: "Couldn’t read the server’s reply.")
            case .unavailable: return String(localized: "Couldn’t reach this server.")
            case .cancelled: return String(localized: "Lookup stopped.")
            }
        }
    }

    struct Notice: Identifiable, Sendable {
        let id = UUID()
        let server: UUID
        let name: String
        private(set) var stage: Stage
        func renewed() -> Notice { Notice(server: server, name: name, stage: stage) }
        @MainActor func current(for owner: MediaServerOwner) -> Notice {
            var result = self
            if !owner.allows(server) { result.stage = .reconnect }
            return result
        }
        var canRetry: Bool { stage == .partial || stage == .malformed || stage == .unavailable || stage == .cancelled }
    }

    private struct Reply: Sendable {
        let id: UUID
        let stage: Stage
        var hits: [MediaServerHit] = []
    }

    /// Keep the complete-result interface for existing callers. A partial is
    /// display-only and includes every previously admitted group in settings order.
    func find(imdb: String?, season: Int?, episode: Int?, title: String?, year: Int?,
              only: UUID? = nil, onProgress: (([MediaServerHit], [Notice]) -> Void)? = nil,
              onOmission: (() -> Void)? = nil) async -> [MediaServerHit] {
        guard let owner = MediaServerOwner.current, !Task.isCancelled,
              (season == nil) == (episode == nil), (season ?? 0) >= 0, (episode ?? 1) > 0 else { return [] }
        let configs = MediaServerStore.shared.configs()
        if installedConfiguration != configs { reload(configs: configs) }
        let snapshot = providers.filter { only == nil || only == $0.0 }
        let records = MediaServerStore.shared.servers
        let labels = records.map { record in
            configs.first { $0.id == record.id }.flatMap {
                MediaServerResolve.label($0.displayName, token: $0.apiKey)
            } ?? record.kind.rawValue.capitalized
        }
        var notices = records.enumerated().compactMap { index, record -> Notice? in
            guard only == nil || only == record.id else { return nil }
            let label = labels[index]
            let siblings = labels.indices.filter { labels[$0] == label }.map { records[$0].id }.sorted { $0.uuidString < $1.uuidString }
            let name = siblings.count > 1 ? "\(label) \((siblings.firstIndex(of: record.id) ?? 0) + 1)" : label
            let stage: Stage = record.needsReauth ? .reconnect :
                (snapshot.contains { $0.0 == record.id } ? .pending : .unsupported)
            return Notice(server: record.id, name: name, stage: stage)
        }
        onProgress?([], notices)
        guard !snapshot.isEmpty else { return [] }
        let lookup = PlexMultipartGrant.beginLookup()
        defer { PlexMultipartGrant.finishLookup(lookup) }
        var received: [UUID: [MediaServerHit]] = [:]
        func currentHits() -> [MediaServerHit] {
            snapshot.flatMap { received[$0.0] ?? [] }.filter {
                owner.allows($0.serverId) && PlexMultipartGrant.accepts($0, owner: owner, serial: lookup)
            }
        }
        await withTaskGroup(of: Reply.self) { group in
            for (server, provider) in snapshot {
                group.addTask {
                    do {
                        let match = try await Self.$admission.withValue(Search { owner.allows(server) }) {
                            guard !Task.isCancelled, await owner.allows(server) else { throw CancellationError() }
                            if let imdb, !imdb.isEmpty {
                                let found = try await provider.findByImdb(imdb, season: season, episode: episode)
                                if found.matched || imdb.hasPrefix("tmdb:") { return found }
                            }
                            guard !Task.isCancelled, await owner.allows(server) else { throw CancellationError() }
                            guard let title, !title.isEmpty else { return MediaServerMatches() }
                            return try await provider.findByTitle(title, year: year, season: season,
                                                                  episode: episode, expectedID: imdb)
                        }
                        return await self.prepare(match, server: server, owner: owner, lookup: lookup)
                    } catch {
                        let stage: Stage
                        switch error {
                        case MediaServerError.authFailed: stage = .reconnect
                        case MediaServerError.accessDenied: stage = .denied
                        case MediaServerError.notFound: stage = .empty
                        case MediaServerError.invalidConfig, MediaServerError.noServer: stage = .unsupported
                        case MediaServerError.providerError(let reason) where reason == "invalid response": stage = .malformed
                        case MediaServerError.providerError(let reason) where ["HTTP 405", "HTTP 501"].contains(reason):
                            stage = .unsupported
                        case is CancellationError: stage = .cancelled
                        case let error as URLError where error.code == .cancelled: stage = .cancelled
                        default: stage = .unavailable
                        }
                        return Reply(id: server, stage: stage)
                    }
                }
            }
            for await reply in group {
                guard !Task.isCancelled, owner == MediaServerOwner.current,
                      let index = notices.firstIndex(where: { $0.server == reply.id }) else { group.cancelAll(); break }
                if reply.stage == .reconnect { owner.expired(reply.id) }
                let stage: Stage = owner.allows(reply.id) ? reply.stage : .reconnect
                notices[index] = Notice(server: reply.id, name: notices[index].name, stage: stage)
                received[reply.id] = reply.hits
                if stage == .incomplete || stage == .partial || stage == .ambiguous { onOmission?() }
                onProgress?(currentHits(), notices)
            }
        }
        guard !Task.isCancelled, owner == MediaServerOwner.current else { return [] }
        let ready = currentHits()
        // A fast first file is not proof of uniqueness. A targeted retry
        // cannot establish it for siblings that did not participate either.
        if ready.count == 1, let hit = ready.first, hit.kind == .jellyfin,
           hit.watchTitle != nil, let route = hit.playbackRoute,
           notices.count == records.count, notices.allSatisfy({ $0.stage == .ready || $0.stage == .empty }) {
            if watchSelections.count >= 256 {
                watchSelections = watchSelections.filter { CommunityStreamGateway.shared.isCurrentJellyfinRoute($0.key) }
            }
            if watchSelections.count < 256 { watchSelections[route] = (owner, hit) }
        }
        return ready
    }

    /// Route registration may itself suspend. A slow server must not block a
    /// different provider's already complete and independently authorised file.
    private func prepare(_ result: MediaServerMatches, server: UUID, owner: MediaServerOwner,
                         lookup: UInt64) async -> Reply {
        guard !Task.isCancelled, owner.allows(server),
              let config = installedConfiguration.first(where: { $0.id == server }) else {
            return Reply(id: server, stage: .cancelled)
        }
        if config.kind == .plex { PlexMultipartGrant.observe(result, server: server, owner: owner, serial: lookup) }
        var ready: [MediaServerHit] = []
        for var hit in result.hits {
            guard !Task.isCancelled, owner.allows(server) else { return Reply(id: server, stage: .cancelled) }
            guard hit.serverId == server, hit.kind == config.kind,
                  PlexMultipartGrant.accepts(hit, owner: owner, serial: lookup) else { continue }
            if hit.multipart != nil {
                guard let route = await PlexMultipartGrant.register(hit, config: config, owner: owner, serial: lookup),
                      owner.allows(server), !Task.isCancelled else { continue }
                hit.playbackRoute = route
            } else if hit.kind == .jellyfin {
                let id = hit.serverId
                guard let root = MediaServerResolve.normalizedBase(config.baseURL),
                      let file = try? await PinnedHTTPClient.jellyfinFile(base: root, itemID: hit.itemId, url: hit.streamURL),
                      owner.allows(id), !Task.isCancelled else { continue }
                let linked = CommunityStreamGateway.LinkedFile(file: file, current: { owner.allows(id) },
                    credential: {
                        guard owner.allows(id), let token = MediaServerStore.shared.token(for: id) else { return nil }
                        return MediaServerAuth.jellyfinHeader(token: token)
                    }, report: { status in
                        if status == 401 { owner.expired(id) }
                    })
                guard let route = try? await CommunityStreamGateway.shared.registerJellyfin(linked),
                      owner.allows(id), !Task.isCancelled else { continue }
                hit.playbackRoute = route
            }
            ready.append(hit)
        }
        if result.partial { return Reply(id: server, stage: .partial, hits: ready) }
        if result.ambiguous { return Reply(id: server, stage: .ambiguous) }
        let incomplete = result.omitted || ready.count != result.hits.count
        return Reply(id: server, stage: incomplete ? .incomplete : (ready.isEmpty ? .empty : .ready), hits: ready)
    }
}

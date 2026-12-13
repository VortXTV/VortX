import Foundation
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
    /// resolved first, then its child episode). Returns nil on a clean no-match; throws `MediaServerError`
    /// on auth/network failure.
    func findByImdb(_ ttId: String, season: Int?, episode: Int?) async throws -> MediaServerHit?

    /// Title+year fallback when no IMDb id is available (or it did not match). For series, `season`/`episode`
    /// resolve the episode within the matched series.
    func findByTitle(_ title: String, year: Int?, season: Int?, episode: Int?) async throws -> MediaServerHit?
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
        self.serverName = MediaServerAuth.safeLabel(config.displayName, token: config.apiKey) ?? config.kind.rawValue
        self.session = MediaServerAuth.client
    }

    // MARK: Decodable shapes (only the fields we read)

    /// `GET /Items` envelope.
    private struct ItemsResponse: Decodable { let items: [Item]?; enum CodingKeys: String, CodingKey { case items = "Items" } }

    private struct Item: Decodable {
        let id: String
        let name: String?
        let type: String?               // "Movie", "Episode", "Series", ...
        let parentIndexNumber: Int?     // season number for an Episode
        let indexNumber: Int?           // episode number for an Episode
        let providerIds: [String: String]?
        let mediaSources: [MediaSource]?
        enum CodingKeys: String, CodingKey {
            case id = "Id", name = "Name", type = "Type"
            case parentIndexNumber = "ParentIndexNumber", indexNumber = "IndexNumber"
            case providerIds = "ProviderIds", mediaSources = "MediaSources"
        }

        /// A provider id by key, case-insensitively ("Imdb"/"Tmdb" are canonical; be lenient).
        func providerId(_ key: String) -> String? {
            guard let ids = providerIds else { return nil }
            for (k, v) in ids where k.lowercased() == key.lowercased() { return v }
            return nil
        }
        var imdbId: String? { providerId("imdb") }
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

    private struct MediaSource: Decodable {
        let id: String?
        let container: String?
        let path: String?
        let size: Int64?
        let mediaStreams: [MediaStream]?
        enum CodingKeys: String, CodingKey {
            case id = "Id", container = "Container", path = "Path", size = "Size", mediaStreams = "MediaStreams"
        }
    }
    private struct MediaStream: Decodable {
        let type: String?   // "Video", "Audio", "Subtitle"
        let height: Int?
        enum CodingKeys: String, CodingKey { case type = "Type", height = "Height" }
    }

    // MARK: Lookup

    /// Find by a VortX provider id (imdb `tt...` or tmdb `tmdb:123`). The name is kept for the protocol; both
    /// schemes are supported so a tmdb-only detail page still resolves against a tmdb-tagged library.
    func findByImdb(_ ttId: String, season: Int?, episode: Int?) async throws -> MediaServerHit? {
        guard let q = Self.providerQuery(for: ttId) else { return nil }

        // Movie / standalone: query Movie+Episode by the provider id and keep only the real match.
        if season == nil || episode == nil {
            let items = try await queryItems([
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "IncludeItemTypes", value: "Movie,Episode"),
                URLQueryItem(name: "Fields", value: "ProviderIds,Path,MediaSources"),
                URLQueryItem(name: "AnyProviderIdEquals", value: q.equals),
                URLQueryItem(name: "Limit", value: "50"),
            ])
            guard let match = items.first(where: q.verify) else { return nil }
            return try hit(for: match)
        }

        // Series: resolve the SERIES by its provider id, then its SxEy episode child.
        let seriesItems = try await queryItems([
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: "Series"),
            URLQueryItem(name: "Fields", value: "ProviderIds"),
            URLQueryItem(name: "AnyProviderIdEquals", value: q.equals),
            URLQueryItem(name: "Limit", value: "50"),
        ])
        guard let series = seriesItems.first(where: q.verify) else { return nil }
        // `self.` disambiguates the episode(inSeries:season:episode:) method from the `episode` Int? param.
        return try await self.episode(inSeries: series.id, season: season!, episode: episode!)
    }

    func findByTitle(_ title: String, year: Int?, season: Int?, episode: Int?) async throws -> MediaServerHit? {
        let term = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return nil }

        if season == nil || episode == nil {
            var q = [
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "IncludeItemTypes", value: "Movie"),
                URLQueryItem(name: "Fields", value: "ProviderIds,Path,MediaSources"),
                URLQueryItem(name: "SearchTerm", value: term),
                URLQueryItem(name: "Limit", value: "20"),
            ]
            if let year { q.append(URLQueryItem(name: "Years", value: String(year))) }
            let items = try await queryItems(q)
            guard let match = items.first else { return nil }   // SearchTerm is server-ranked; take the top
            return try hit(for: match)
        }

        // Series by title -> SxEy episode.
        var q = [
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: "Series"),
            URLQueryItem(name: "Fields", value: "ProviderIds"),
            URLQueryItem(name: "SearchTerm", value: term),
            URLQueryItem(name: "Limit", value: "20"),
        ]
        if let year { q.append(URLQueryItem(name: "Years", value: String(year))) }
        let seriesItems = try await queryItems(q)
        guard let series = seriesItems.first else { return nil }
        return try await self.episode(inSeries: series.id, season: season!, episode: episode!)
    }

    /// Find the SxEy episode inside a resolved series and build its hit.
    private func episode(inSeries seriesId: String, season: Int, episode: Int) async throws -> MediaServerHit? {
        let items = try await queryItems([
            URLQueryItem(name: "ParentId", value: seriesId),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: "Episode"),
            URLQueryItem(name: "Fields", value: "ProviderIds,Path,MediaSources"),
            URLQueryItem(name: "Limit", value: "1000"),
        ])
        let scored = items.compactMap { item -> (Item, Int)? in
            let s = MediaServerResolve.episodeMatchScore(parentIndex: item.parentIndexNumber,
                                                         index: item.indexNumber, season: season, episode: episode)
            return s > 0 ? (item, s) : nil
        }
        guard let best = scored.max(by: { $0.1 < $1.1 })?.0 else { return nil }
        return try hit(for: best)
    }

    // MARK: Hit assembly

    /// Build a `MediaServerHit` from a matched item: read container/resolution off the first MediaSource and
    /// build the static direct-play URL.
    private func hit(for item: Item) throws -> MediaServerHit {
        let source = item.mediaSources?.first
        let container = MediaServerAuth.safeLabel(source?.container, token: apiKey)
        let resolution = source?.mediaStreams?.first(where: { $0.type?.lowercased() == "video" })?.height
        guard let url = streamURL(itemId: item.id, mediaSourceId: source?.id, container: container) else {
            throw MediaServerError.providerError("bad stream url")
        }
        let coarseType = (item.type?.lowercased() == "episode") ? "episode" : "movie"
        // File name from the source Path (last component), so the quality parser sees remux / HDR / codec tags.
        let fileName = MediaServerAuth.safeLabel(source?.path.map { ($0 as NSString).lastPathComponent }, token: apiKey)
        return MediaServerHit(kind: kind, itemId: item.id, name: item.name ?? item.id, type: coarseType,
                              container: container, resolution: resolution, streamURL: url,
                              serverId: serverId, serverName: serverName, sizeBytes: source?.size, fileName: fileName)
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
    private func queryItems(_ extra: [URLQueryItem]) async throws -> [Item] {
        guard var comps = URLComponents(string: "\(base)/Items") else { throw MediaServerError.invalidConfig }
        var q = extra
        // Scope to the user's library when a user id is configured (required by Jellyfin unless the API key
        // grants server-wide access; harmless when present).
        if !userId.isEmpty { q.append(URLQueryItem(name: "UserId", value: userId)) }
        q.append(URLQueryItem(name: "EnableTotalRecordCount", value: "false"))
        comps.queryItems = q
        guard let url = comps.url else { throw MediaServerError.invalidConfig }
        let resp: ItemsResponse = try await get(url)
        guard let items = resp.items else { throw MediaServerError.providerError("missing items") }
        return items
    }

    private func get<T: Decodable>(_ url: URL) async throws -> T {
        var req = URLRequest(url: url)
        if kind == .jellyfin {
            guard let header = MediaServerAuth.jellyfinHeader(token: apiKey) else { throw MediaServerError.invalidConfig }
            req.setValue(header, forHTTPHeaderField: "Authorization")
        } else {
            req.setValue("MediaBrowser Token=\"\(apiKey)\", Client=\"VortX\", Device=\"VortX\", Version=\"1\"",
                         forHTTPHeaderField: "Authorization")
            req.setValue(apiKey, forHTTPHeaderField: "X-Emby-Token")
        }
        guard !Task.isCancelled, await MediaServerCoordinator.requestAllowed() else { throw CancellationError() }
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { throw MediaServerError.authFailed }
        if code == 403 { throw MediaServerError.accessDenied }
        guard (200...299).contains(code) else { throw MediaServerError.providerError("HTTP \(code)") }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw MediaServerError.providerError("decode: \(error.localizedDescription)") }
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

    @TaskLocal private static var admission: (@MainActor @Sendable () -> Bool)?
    static func requestAllowed() -> Bool { admission?() ?? false }

    private var providers: [(UUID, any MediaServerProviding)] = []
    private var installedConfiguration: [MediaServerConfig] = []

    /// (Re)build providers from the given configs. Call after a config changes (the future Settings surface
    /// will own the config list, like `DebridKeys` owns debrid keys). Unusable configs are skipped.
    func reload(configs: [MediaServerConfig]) {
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

    /// Query every configured server concurrently for a title and collect the hits. Tries the IMDb id first
    /// per provider, then falls back to title+year on a clean no-match. Returns `[]` with no providers. Each
    /// provider fails soft: a thrown error from one server is dropped, not propagated, so one bad server can't
    /// sink the others.
    func find(imdb: String?, season: Int?, episode: Int?, title: String?, year: Int?) async -> [MediaServerHit] {
        guard let owner = MediaServerOwner.current else { return [] }
        let configs = MediaServerStore.shared.configs()
        if installedConfiguration != configs { reload(configs: configs) }
        guard !providers.isEmpty else { return [] }
        let snapshot = providers
        let found = await withTaskGroup(of: MediaServerHit?.self) { group in
            for (serverID, provider) in snapshot {
                group.addTask {
                    await Self.$admission.withValue({ owner.allows(serverID) }) {
                        do {
                            if let imdb, !imdb.isEmpty,
                               let hit = try await provider.findByImdb(imdb, season: season, episode: episode) {
                                return hit
                            }
                            guard !Task.isCancelled, await MediaServerOwner.current == owner else { return nil }
                            if let title, !title.isEmpty {
                                return try await provider.findByTitle(title, year: year, season: season, episode: episode)
                            }
                            return nil
                        } catch MediaServerError.authFailed {
                            await owner.expired(serverID)
                            return nil
                        } catch {
                            return nil   // fail soft: a flaky/unreachable server never breaks the others
                        }
                    }
                }
            }
            var hits: [MediaServerHit] = []
            for await hit in group { if let hit { hits.append(hit) } }
            return hits
        }
        var ready: [MediaServerHit] = []
        for var hit in found {
            guard owner == MediaServerOwner.current, !Task.isCancelled else { return [] }
            guard owner.allows(hit.serverId) else { continue }
            if hit.kind == .jellyfin {
                let id = hit.serverId
                guard let config = installedConfiguration.first(where: { $0.id == id && $0.kind == .jellyfin }),
                      let root = MediaServerResolve.normalizedBase(config.baseURL),
                      let file = try? await PinnedHTTPClient.jellyfinFile(base: root, itemID: hit.itemId, url: hit.streamURL),
                      owner == MediaServerOwner.current, !Task.isCancelled else { continue }
                let linked = CommunityStreamGateway.LinkedFile(file: file, current: { owner.allows(id) },
                    credential: {
                        guard owner.allows(id), let token = MediaServerStore.shared.token(for: id) else { return nil }
                        return MediaServerAuth.jellyfinHeader(token: token)
                    }, report: { status in
                        if status == 401 { owner.expired(id) }
                    })
                guard let route = try? await CommunityStreamGateway.shared.registerJellyfin(linked) else { continue }
                hit.playbackRoute = route
            }
            ready.append(hit)
        }
        return owner == MediaServerOwner.current && !Task.isCancelled ? ready : []
    }
}

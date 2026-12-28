import Foundation
import CryptoKit

/// Ordered originals for one Plex media ID. Only the opaque edition route reaches the player.
struct PlexMultipart: Sendable, Equatable {
    struct Segment: Equatable, Sendable {
        let id: String
        let key: String
        let bytes: Int64
        let duration: Int64
        let start: Int64
    }
    let base: String
    let segments: [Segment]
    let duration: Int64
    let digest: String
}

/// Plex Media Server native resolver: turn a VortX detail id (imdb `tt...` or tmdb `tmdb:123`) into a direct
/// file URL from the user's own PMS. Conforms to `MediaServerProviding` alongside the Jellyfin-family core.
///
/// Auth: the per-server access token (from plex.tv resource discovery) is sent as `X-Plex-Token`. Matching:
/// the primary path is the GUID filter `GET {server}/library/all?includeGuids=1&guid=imdb://{tt}` (or
/// `tmdb://{n}`), and, exactly like the Jellyfin `AnyProviderIdEquals` discipline, every returned item is
/// re-verified client-side on its own `Guid[]` (legacy-agent libraries and loose filters can return
/// non-matches). Episodes resolve the show, then `/library/metadata/{ratingKey}/allLeaves` scored on
/// `parentIndex == season && index == episode`. A title+year `/search` is the fallback for libraries where the
/// GUID filter misses. Direct play: `{serverUrl}{Media.Part.key}?X-Plex-Token=<token>` (original file).
///
/// URLs are tried in the discovered order (local -> remote -> relay); the first that answers is remembered for
/// the actor's lifetime. Spec-derived + compile-verified, NOT live-verified; inert until the source path calls it.
actor PlexProvider: MediaServerProviding {
    nonisolated let kind: MediaServerKind = .plex
    private let token: String
    private let userId: String
    private let serverId: UUID
    private let serverName: String
    private let urls: [String]
    private let session: URLSession
    /// The connection URL that last answered, tried first next time (avoids re-probing local/remote/relay).
    private var workingBase: String?

    init?(config: MediaServerConfig) {
        guard config.kind == .plex, !config.apiKey.isEmpty else { return nil }
        let candidates = (config.urls.isEmpty ? [config.baseURL] : config.urls)
            .compactMap { MediaServerResolve.normalizedBase($0) }
        guard !candidates.isEmpty else { return nil }
        self.token = config.apiKey
        self.userId = config.userId
        self.serverId = config.id
        self.serverName = MediaServerResolve.label(config.displayName, token: config.apiKey) ?? "Plex"
        self.urls = candidates
        self.session = MediaServerAuth.client
    }

    // MARK: Decodable shapes (only the fields we read)

    private struct Container: Decodable { let mediaContainer: MC?
        enum CodingKeys: String, CodingKey { case mediaContainer = "MediaContainer" } }
    private struct MC: Decodable {
        var metadata: [Metadatum]?
        let offset, size, totalSize: Int?
        enum CodingKeys: String, CodingKey { case metadata = "Metadata", offset, size, totalSize }
    }
    private struct Metadatum: Decodable {
        var base: String?
        let ratingKey: String?
        let title: String?
        let type: String?           // "movie", "episode", "show", "season"
        let year: Int?
        let indexEnd: MediaServerEpisodeEnd?
        let index: Int?             // episode number for an episode
        let parentIndex: Int?       // season number for an episode
        let grandparentRatingKey: String?
        let scalarGUID: String?
        let guid: [GuidEntry]?
        let editionTitle: String?
        let media: [MediaDeclaration]?
        let canDownload: ServerDownloadPermission?
        enum CodingKeys: String, CodingKey {
            case ratingKey, title, type, year, index, indexEnd, parentIndex, editionTitle
            case canDownload
            case grandparentRatingKey, scalarGUID = "guid", guid = "Guid", media = "Media"
        }
        /// The scalar legacy guid and newer Guid array may coexist. Every
        /// declaration in either supported namespace must agree, even on search.
        func matches(_ expected: String?, allowMissing: Bool) -> Bool {
            var declared = [String: String]()
            var values = (guid ?? []).compactMap { $0.id }
            if let scalarGUID { values.append(scalarGUID) }
            for value in values {
                let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let scheme = text.prefix { $0 != ":" }
                let namespace: String
                switch scheme.lowercased() {
                case "com.plexapp.agents.imdb": namespace = "imdb"
                case "com.plexapp.agents.themoviedb": namespace = "tmdb"
                default: namespace = scheme.lowercased()
                }
                guard namespace == "imdb" || namespace == "tmdb" else { continue }
                let canonical = namespace + String(text.dropFirst(scheme.count))
                if let previous = declared[namespace], previous != canonical { return false }
                declared[namespace] = canonical
            }
            guard let expected, let value = declared[String(expected.prefix { $0 != ":" })] else { return allowMissing }
            return value == expected
        }
    }
    private struct GuidEntry: Decodable { let id: String? }
    /// PMS sends ids as numbers and, in some libraries, decimal strings.
    private struct Identifier: Decodable {
        let raw: String
        init(from decoder: Decoder) throws {
            let box = try decoder.singleValueContainer()
            if let value = try? box.decode(Int64.self), value > 0 { raw = String(value); return }
            let text = try box.decode(String.self)
            guard let value = Int64(text), value > 0, String(value) == text else {
                throw DecodingError.dataCorruptedError(in: box, debugDescription: "Invalid server id")
            }
            raw = text
        }
    }
    /// A rejected split edition still establishes that its component files
    /// must not be offered as separate full-length versions. Read claims
    /// independently of duration, size, visibility and other optional facts.
    private struct MediaDeclaration: Decodable {
        let entry: MediaServerEntry<Media>
        let parts: Set<String>
        private enum Key: String, CodingKey { case part = "Part" }
        private struct Claim: Decodable {
            let ids: Set<String>
            private enum Key: String, CodingKey { case id, key }
            init(from decoder: Decoder) throws {
                var claims = Set<String>()
                if let fields = try? decoder.container(keyedBy: Key.self) {
                    if let id = try? fields.decode(Identifier.self, forKey: .id) { claims.insert(id.raw) }
                    else if let raw = try? fields.decode(String.self, forKey: .id), let number = Int64(raw), number > 0 {
                        claims.insert(String(number))
                    }
                    if let path = try? fields.decode(String.self, forKey: .key), path.hasPrefix("/library/parts/"),
                       let segment = path.dropFirst("/library/parts/".count).split(separator: "/").first,
                       let id = Int64(segment), id > 0 { claims.insert(String(id)) }
                }
                ids = claims
            }
        }
        init(from decoder: Decoder) throws {
            entry = try MediaServerEntry<Media>(from: decoder)
            let box = try? decoder.container(keyedBy: Key.self)
            let claims = (try? box?.decode([Claim].self, forKey: .part)) ?? []
            parts = Set(claims.flatMap { $0.ids })
        }
    }

    private struct Media: Decodable {
        let id: Identifier
        let videoResolution, container: String?
        let width, height: Int?
        let duration, bitrate: Int64?
        let part: [Part]?
        let partCount: Int?
        let canDownload: ServerDownloadPermission?
        enum CodingKeys: String, CodingKey {
            case id, videoResolution, container, width, height, duration, bitrate, partCount, part = "Part"
            case canDownload
        }
    }
    private struct Part: Decodable {
        let id: Identifier?
        let key, file, container: String?
        let size, duration: Int64?
        let accessible, exists: Bool?
        let index: Int?
        let stream: [Track]?
        let canDownload: ServerDownloadPermission?
        enum CodingKeys: String, CodingKey {
            case id, key, file, container, size, duration, accessible, exists, index, stream = "Stream"
            case canDownload
        }
    }
    private struct Track: Decodable {
        let streamType, DOVIProfile: Int?
        let key, colorTrc, profile: String?
        let index: ServerEmbeddedTracks.Index?
        let languageCode: ServerEmbeddedTracks.Language?
        var embedded: ServerEmbeddedTracks.Track? {
            guard key == nil, index?.valid == true, let code = languageCode?.code else { return nil }
            if streamType == 2 { return .audio(code) }
            if streamType == 3 { return .caption(code) }
            return nil
        }
    }

    // MARK: Lookup

    func findByImdb(_ id: String, season: Int?, episode: Int?) async throws -> MediaServerMatches {
        guard let guid = Self.plexGuid(for: id) else { return .init() }
        let page = try await getMetadata(path: "/library/all", query: [
            URLQueryItem(name: "includeGuids", value: "1"),
            URLQueryItem(name: "guid", value: guid),
        ], limit: 50)
        let matches = page.rows.filter { $0.matches(guid, allowMissing: false) }
        var result = try await resolve(matches, season: season, episode: episode)
        if !page.complete { result.partial = true }
        return result
    }

    func findByTitle(_ title: String, year: Int?, season: Int?, episode: Int?,
                     expectedID: String?) async throws -> MediaServerMatches {
        let term = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return .init() }
        let page = try await getMetadata(path: "/search", query: [
            URLQueryItem(name: "includeGuids", value: "1"),
            URLQueryItem(name: "query", value: term),
        ], limit: 20)
        guard page.complete else { return .init(partial: true) }
        let guid = expectedID.flatMap(Self.plexGuid)
        let matches = page.rows.filter { entry in
            guard entry.type == (season == nil ? "movie" : "show"),
                  entry.title?.caseInsensitiveCompare(term) == .orderedSame,
                  year == nil || entry.year == year else { return false }
            return entry.matches(guid, allowMissing: true)
        }
        guard matches.count <= 1 else { return .init(ambiguous: true) }
        let result = try await resolve(matches, season: season, episode: episode)
        return result.partial ? .init(partial: true) : result
    }

    private func resolve(_ items: [Metadatum], season: Int?, episode: Int?) async throws -> MediaServerMatches {
        guard let season, let episode else { return hits(for: items.filter { $0.type == "movie" }) }
        let shows = items.filter { $0.type == "show" }
        guard shows.count <= 1 else { return .init(ambiguous: true) }
        guard let id = shows.first?.ratingKey,
              MediaServerResolve.validID(id), !id.contains(token) else { return .init(omitted: !shows.isEmpty) }
        let leaves = try await getMetadata(path: "/library/metadata/\(id)/allLeaves", query: [], limit: 200)
        var result = hits(for: leaves.rows.filter { item in
            guard item.type == "episode", item.parentIndex == season,
                  item.grandparentRatingKey == nil || item.grandparentRatingKey == id,
                  let first = item.index, first > 0 else { return false }
            return first <= episode && episode <= (item.indexEnd?.value ?? first)
        })
        result.matchedSeries = true
        result.partial = !leaves.complete
        return result
    }

    // MARK: Hit assembly

    private func hits(for items: [Metadatum]) -> MediaServerMatches {
        var matches = MediaServerMatches()
        var claims: [String: Int] = [:]
        for item in items {
            for declaration in item.media ?? [] {
                for part in declaration.parts { claims[part, default: 0] += 1 }
            }
        }
        for item in items {
            guard let id = item.ratingKey, MediaServerResolve.validID(id), !id.contains(token)
            else { matches.omitted = true; continue }
            let versions = item.media ?? []
            // Even an empty Media list supersedes previous versions for this item.
            var declarations = matches.declarations[id] ?? [:]
            for version in versions {
                // A malformed padded ID still collides with its canonical sibling.
                let claimed = Set(version.entry.identifiers.compactMap { Int64($0).map(String.init) })
                for key in claimed { declarations[key, default: 0] += 1 }
            }
            matches.declarations[id] = declarations
            guard !versions.isEmpty else { matches.omitted = true; continue }
            for version in versions {
                guard let media = version.entry.value, let parts = media.part, !parts.isEmpty,
                      media.partCount == nil || media.partCount == parts.count,
                      version.parts.count == parts.count, version.parts.allSatisfy({ claims[$0] == 1 })
                else { matches.omitted = true; continue }
                matches.include(hit(item, id: id, media: media)?.withSpan(item.index, item.indexEnd?.value))
            }
        }
        matches.rejectAmbiguous()
        return matches
    }

    private func hit(_ item: Metadatum, id: String, media: Media) -> MediaServerHit? {
        if let parts = media.part, parts.count > 1 {
            return joinedHit(item, id: id, media: media, parts: parts)
        }
        guard let base = item.base, !media.id.raw.contains(token),
              let parts = media.part, parts.count == 1, let part = parts.first,
              part.accessible != false, part.exists != false, (part.size ?? 1) > 0,
              (media.duration ?? 0) >= 0, (part.duration ?? 0) >= 0, (media.bitrate ?? 0) >= 0,
              MediaServerResolve.usableContainer(media.container),
              MediaServerResolve.usableContainer(part.container),
              MediaServerResolve.usableContainer(part.file.map { ($0 as NSString).pathExtension }),
              let key = part.key, key.hasPrefix("/library/parts/"),
              !key.contains(where: { "?#\\%".contains($0) }),
              MediaServerResolve.usableContainer((key as NSString).pathExtension) else { return nil }
        let components = key.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count >= 5, components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let partNumber = Int64(components[3]), partNumber > 0, String(partNumber) == components[3],
              part.id?.raw == String(partNumber),
              let url = streamURL(base: base, partKey: key) else { return nil }
        let bps = media.bitrate?.multipliedReportingOverflow(by: 1_000)
        guard bps?.overflow != true else { return nil }
        let video = part.stream?.first { $0.streamType == 1 }
        let range: String?
        switch video?.colorTrc {
        case "arib-std-b67": range = "HLG"
        case "smpte2084": range = "PQ"
        default: range = nil
        }
        let profile = video?.DOVIProfile.map { "Dolby Vision profile \($0)" } ?? video?.profile
        let subtitles = part.stream?.filter { $0.streamType == 3 && $0.key?.isEmpty == false }.count ?? 0
        let resolution = MediaServerResolve.resolution(media.width, media.height) ?? Self.plexHeight(media.videoResolution)
        let denied = [item.canDownload, media.canDownload, part.canDownload].contains { $0?.allowed == false }
        return MediaServerHit(kind: kind, itemId: id, name: MediaServerResolve.label(item.title, token: token) ?? "Plex",
            type: item.type == "episode" ? "episode" : "movie",
            container: MediaServerResolve.label(part.container ?? media.container, token: token),
            resolution: resolution, streamURL: url, serverId: serverId, serverName: serverName,
            sizeBytes: part.size, fileName: MediaServerResolve.label(part.file.map { ($0 as NSString).lastPathComponent }, token: token),
            editionID: media.id.raw, editionName: MediaServerResolve.label(item.editionTitle, token: token),
            durationMS: (part.duration ?? media.duration).flatMap { $0 > 0 ? $0 : nil }, externalSubtitleCount: subtitles,
            formatDetails: MediaServerResolve.format(width: media.width, height: media.height,
                range: range, profile: profile, bitrate: bps?.partialValue, subtitles: subtitles, token: token),
            embeddedTracks: ServerEmbeddedTracks(part.stream?.prefix(128).compactMap(\.embedded) ?? []))
            .boundEdition(token: token, user: userId, part: String(partNumber), version: nil,
                          count: item.media?.count, canDownload: denied ? false : nil)
    }

    private func joinedHit(_ item: Metadatum, id: String, media: Media, parts: [Part]) -> MediaServerHit? {
        guard let base = item.base, (2...32).contains(parts.count), !token.isEmpty, !media.id.raw.contains(token),
              let duration = media.duration, duration > 0, duration <= 9_007_199_254_740_991,
              (media.bitrate ?? 0) >= 0, MediaServerResolve.usableContainer(media.container),
              let itemNumber = Int64(id), itemNumber > 0, String(itemNumber) == id else { return nil }
        let initial = parts[0].index
        guard initial == nil || initial == 0 || initial == 1 else { return nil }
        var segments: [PlexMultipart.Segment] = []
        var elapsed: Int64 = 0, total: Int64 = 0
        var fields = ["plex-multipart-v1", serverId.uuidString, base, userId, item.type ?? "", id, media.id.raw]
        var containers = Set<String>()
        for (n, part) in parts.enumerated() {
            guard part.index == initial.map({ $0 + n }), part.accessible != false, part.exists != false,
                  let bytes = part.size, bytes > 0, bytes <= Int64.max - total,
                  let length = part.duration, length > 0, length <= duration - elapsed,
                  let partID = part.id?.raw, let key = part.key, !key.contains(token),
                  MediaServerResolve.usableContainer(part.container),
                  MediaServerResolve.usableContainer(part.file.map { ($0 as NSString).pathExtension }),
                  key.range(of: #"\A/library/parts/[1-9][0-9]*/[1-9][0-9]*/[A-Za-z0-9_-]+\.[A-Za-z0-9]+\z"#,
                            options: .regularExpression) != nil,
                  streamURL(base: base, partKey: key) != nil else { return nil }
            let path = key.split(separator: "/")
            let ext = (key as NSString).pathExtension.lowercased()
            guard path[2] == partID, Int64(path[3]) != nil,
                  ["mkv","mp4","m4v","mov","avi","webm","mpg","mpeg","ts","m2ts"].contains(ext) else { return nil }
            containers.insert(ext)
            segments.append(.init(id: partID, key: key, bytes: bytes, duration: length, start: elapsed))
            fields += [partID, key, String(bytes), String(length)]
            elapsed += length
            total += bytes
        }
        guard elapsed == duration, let manifest = try? JSONEncoder().encode(fields) else { return nil }
        let signature = HMAC<SHA256>.authenticationCode(for: manifest, using: SymmetricKey(data: Data(token.utf8)))
            .map { String(format: "%02x", $0) }.joined()
        let container = containers.count == 1 ? containers.first : nil
        guard let route = URL(string: "vortx-plex://\(UUID().uuidString)/original.\(container ?? "video")") else { return nil }
        return MediaServerHit(kind: kind, itemId: id, name: MediaServerResolve.label(item.title, token: token) ?? "Plex",
            type: item.type == "episode" ? "episode" : "movie", container: container,
            resolution: MediaServerResolve.resolution(media.width, media.height) ?? Self.plexHeight(media.videoResolution),
            streamURL: route, serverId: serverId, serverName: serverName, sizeBytes: total, fileName: nil,
            editionID: media.id.raw, editionName: MediaServerResolve.label(item.editionTitle, token: token),
            durationMS: duration, externalSubtitleCount: 0, formatDetails: [String(localized: "\(parts.count) parts")],
            editionDigest: signature, originalDownloadAllowed: false,
            multipart: .init(base: base, segments: segments, duration: duration, digest: signature))
    }

    private func streamURL(base: String, partKey: String) -> URL? {
        guard partKey.hasPrefix("/"), !partKey.hasPrefix("//"), !partKey.contains(token),
              var comps = URLComponents(string: "\(base)\(partKey)"),
              let root = URL(string: base), let url = comps.url,
              CommunityGatewayTransportPolicy.sameOrigin(root, url),
              url.user == nil, url.password == nil, url.fragment == nil,
              !(comps.queryItems ?? []).contains(where: { $0.name.lowercased() == "x-plex-token" })
        else { return nil }
        var q = comps.queryItems ?? []
        q.append(URLQueryItem(name: "X-Plex-Token", value: token))
        comps.queryItems = q
        return comps.url
    }

    // MARK: HTTP

    private func getMetadata(path: String, query: [URLQueryItem], limit: Int) async throws -> MediaServerPages<Metadatum> {
        var pages = MediaServerPages<Metadatum>()
        do {
            while true {
                let (page, payload) = try await fetchPage(path: path, query: query, start: pages.rows.count, limit: limit)
                let rows = page.metadata ?? []
                guard page.size == nil || page.size == rows.count else {
                    throw MediaServerError.providerError("invalid response")
                }
                if !pages.append(rows, offset: page.offset, total: page.totalSize, limit: limit, payload: payload,
                                 id: { $0.ratingKey.flatMap { Int64($0).map(String.init) } ?? $0.ratingKey }) { break }
            }
        } catch { try pages.checkInterruption(error) }
        return pages
    }

    /// A cursor and a resolved show belong to the connection that returned them.
    private func fetchPage(path: String, query: [URLQueryItem], start: Int, limit: Int) async throws -> (MC, Data) {
        let preferred = workingBase.map { wb in [wb] + urls.filter { $0 != wb } } ?? urls
        let ordered = await MediaServerCoordinator.plexBase.map { [$0] } ?? preferred
        var lastError: MediaServerError = .notFound
        for base in ordered {
            guard var comps = URLComponents(string: "\(base)\(path)") else { continue }
            var q = query
            q.append(URLQueryItem(name: "X-Plex-Token", value: token))
            comps.queryItems = q
            guard let url = comps.url else { continue }
            var req = URLRequest(url: url)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("VortX", forHTTPHeaderField: "X-Plex-Product")
            req.setValue(MediaServerStore.plexClientIdentifier, forHTTPHeaderField: "X-Plex-Client-Identifier")
            req.setValue(String(start), forHTTPHeaderField: "X-Plex-Container-Start")
            req.setValue(String(limit), forHTTPHeaderField: "X-Plex-Container-Size")
            let (data, code): (Data, Int)
            do { (data, code) = try await MediaServerCoordinator.discoveryPage(req, session: session) }
            catch {
                if error is MediaServerPageLimit { throw error }
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                lastError = .providerError("network")
                continue
            }
            guard await MediaServerCoordinator.requestAllowed() else { throw CancellationError() }
            if code == 401 { throw MediaServerError.authFailed }
            if code == 403 { throw MediaServerError.accessDenied }
            guard (200...299).contains(code) else { lastError = .providerError("HTTP \(code)"); continue }
            guard let decoded = try? JSONDecoder().decode(Container.self, from: data),
                  var container = decoded.mediaContainer else { throw MediaServerError.providerError("invalid response") }
            try await MediaServerCoordinator.acceptPlexBase(base)
            workingBase = base
            if var rows = container.metadata {
                for index in rows.indices { rows[index].base = base }
                container.metadata = rows
            }
            return (container, data)
        }
        throw lastError
    }

    // MARK: Helpers

    /// The Plex GUID string for a VortX detail id: `imdb://tt...` or `tmdb://123`.
    private static func plexGuid(for id: String) -> String? {
        let s = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("tt") { return "imdb://\(s)" }
        if s.hasPrefix("tmdb:") {
            let n = String(s.dropFirst("tmdb:".count))
            return n.isEmpty ? nil : "tmdb://\(n)"
        }
        return nil
    }

    /// Map Plex's `videoResolution` string ("4k", "1080", "720", "sd", ...) to a vertical pixel height.
    private static func plexHeight(_ s: String?) -> Int? {
        guard let s = s?.lowercased(), !s.isEmpty else { return nil }
        switch s {
        case "4k": return 2160
        case "2160", "1440", "1080", "720", "576", "540", "480", "360", "240": return Int(s)
        default: return nil
        }
    }
}

import Foundation

/// A process-local candidate. Only the edition digest and local file facts can reach the offline index.
struct ServerOriginal: Sendable {
    let edition: String
    let bytes: Int64
    let container: String
    let metadata: [URLRequest]
    let download: URLRequest
    private let kind: MediaServerKind
    private let item, source, part: String
    private let revision: String?
    private let count: Int
    private let duration: Int64
    private let season, episode: Int?
    private let partKey: String?

    static let formats: Set<String> = ["mkv", "mp4", "m4v", "mov", "avi", "webm", "ts", "wmv"]
    static let metadataLimit = 1_048_576

    // Only these user-scoped item endpoints revalidate download permission and file revision.
    var supportsResume: Bool { kind == .jellyfin || kind == .emby }

    func revisionWitness(_ data: Data) -> String? {
        guard supportsResume, let root = try? OriginalDocument(data),
              let rows = root.objects("Items"), rows.count == 1 else { return nil }
        return rows[0].string("Etag")
    }

    init?(hit: MediaServerHit, config: MediaServerConfig, season: Int?, episode: Int?) {
        guard config.id == hit.serverId, config.kind == hit.kind,
              let header = MediaServerAuth.jellyfinHeader(token: config.apiKey),
              let edition = hit.editionDigest, let part = hit.originalPart,
              let count = hit.originalCount, (1...32).contains(count),
              let bytes = hit.sizeBytes, bytes > 0, bytes <= Int64.max / 2,
              let container = hit.container?.lowercased(), Self.formats.contains(container),
              (season == nil && episode == nil && hit.type == "movie") ||
                ((season ?? -1) >= 0 && (episode ?? 0) > 0 && hit.type == "episode"),
              hit.boundEdition(token: config.apiKey, user: config.userId, part: part,
                               version: hit.originalRevision).editionDigest == edition,
              let location = URLComponents(url: hit.streamURL, resolvingAgainstBaseURL: false),
              location.fragment == nil, let params = location.queryItems else { return nil }
        let item = hit.itemId, source = hit.editionID
        let root: String
        var key: String?
        let kind = config.kind
        let duration: Int64
        if kind == .plex {
            guard hit.originalDownloadAllowed != false, [item, source, part].allSatisfy(Self.positiveID),
                  let ms = hit.durationMS, ms > 0,
                  params == [URLQueryItem(name: "X-Plex-Token", value: config.apiKey)],
                  let base = config.urls.compactMap(Self.safeBase).first(where: {
                      hit.streamURL.absoluteString.hasPrefix("\($0)/library/parts/")
                  }) else { return nil }
            let raw = String(hit.streamURL.absoluteString.dropFirst(base.count).prefix { $0 != "?" })
            let segments = raw.split(separator: "/", omittingEmptySubsequences: false)
            guard segments.count == 6, segments[3] == part, Self.positiveID(String(segments[4])),
                  segments[5].lowercased() == "file.\(container)" else { return nil }
            key = raw
            root = base
            duration = ms
        } else {
            guard let base = Self.safeBase(config.baseURL), hit.originalDownloadAllowed == true,
                  let etag = hit.originalRevision, !etag.isEmpty, etag.utf8.count <= 256,
                  let ticks = hit.originalTicks, ticks > 0, ticks / 10_000 == hit.durationMS,
                  part == source, hit.streamURL.absoluteString.hasPrefix("\(base)/Videos/\(item)/stream?"),
                  params == [URLQueryItem(name: "static", value: "true"),
                             URLQueryItem(name: "mediaSourceId", value: source),
                             URLQueryItem(name: "container", value: hit.container)] +
                    (kind == .emby ? [URLQueryItem(name: "api_key", value: config.apiKey)] : [])
            else { return nil }
            if kind == .jellyfin {
                guard [item, source, config.userId].allSatisfy(Self.guid), count > 1 || source == item else { return nil }
            } else {
                guard count == 1, source == item,
                      [item, config.userId].allSatisfy({ Self.positiveID($0) || Self.guid($0) }) else { return nil }
            }
            root = base
            duration = ticks
        }
        func request(_ suffix: String, json: Bool) -> URLRequest? {
            guard let url = URL(string: root + suffix), url.absoluteString == root + suffix else { return nil }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
            request.httpShouldHandleCookies = false
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            if json { request.setValue("application/json", forHTTPHeaderField: "Accept") }
            if kind == .plex {
                request.setValue(config.apiKey, forHTTPHeaderField: "X-Plex-Token")
            } else {
                request.setValue(header, forHTTPHeaderField: "Authorization")
                if kind == .emby { request.setValue(config.apiKey, forHTTPHeaderField: "X-Emby-Token") }
            }
            return request
        }
        let lookups: [String]
        switch kind {
        case .plex: lookups = ["/library/metadata/\(item)"]
        case .emby: lookups = ["/Users/\(config.userId)/Items?Ids=\(item)&Fields=MediaSources"]
        case .jellyfin:
            // A version is its own Jellyfin item. Confirm membership and then that item's grant.
            lookups = (item == source ? [item] : [item, source]).map {
                "/Items?Ids=\($0)&UserId=\(config.userId)&Fields=MediaSources,Etag,PlayAccess,CanDownload"
            }
        }
        let metadata = lookups.compactMap { request($0, json: true) }
        guard metadata.count == lookups.count,
              let download = request(key.map { $0 + "?download=1" } ?? "/Items/\(source)/Download", json: false)
        else { return nil }
        self.item = item
        self.source = source
        self.part = part
        self.kind = kind
        self.count = count
        self.duration = duration
        self.season = season
        self.episode = episode
        self.partKey = key
        self.edition = edition
        self.bytes = bytes
        self.container = container
        self.revision = hit.originalRevision
        self.metadata = metadata
        self.download = download
    }

    private static func safeBase(_ raw: String) -> String? {
        guard let value = MediaServerResolve.normalizedBase(raw), let url = URL(string: value),
              url.absoluteString == value, !value.contains("%"),
              !url.pathComponents.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return value
    }

    private static func positiveID(_ text: String) -> Bool {
        guard let id = Int64(text), id > 0 else { return false }
        return String(id) == text
    }

    private static func guid(_ text: String) -> Bool {
        let normalized = text.lowercased()
        if let id = UUID(uuidString: text) { return id.uuidString.lowercased() == normalized }
        return normalized.utf8.count == 32 && normalized.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Reject duplicate keys and coercions. A witness must name a single complete, permitted file.
    func matches(_ data: Data, at index: Int) -> Bool {
        guard metadata.indices.contains(index), data.count <= Self.metadataLimit,
              let root = try? OriginalDocument(data) else { return false }
        if kind == .plex {
            guard let raw = root["MediaContainer"], let listing = try? OriginalDocument(raw),
                  let rows = listing.objects("Metadata"), rows.count == 1,
                  listing.absentOr("size", "1") else { return false }
            return matchesPlex(rows[0])
        }
        guard let items = root.objects("Items"), items.count == 1 else { return false }
        let row = items[0]
        guard row.string("Id") == (index == 0 ? item : source),
              row.string("Type") == (episode == nil ? "Movie" : "Episode"),
              let tag = row.string("Etag"), !tag.isEmpty, tag.utf8.count <= 256,
              index != 0 || tag == revision, row.literal("CanDownload") == "true",
              row["PlayAccess"] == nil || row.string("PlayAccess") == "Full",
              row.absentOr("IsFolder", "false"), row.absentOr("IsPlaceHolder", "false"), row.singleFile,
              episode == nil || (row.literal("ParentIndexNumber") == season.map(String.init) &&
                  row.literal("IndexNumber") == episode.map(String.init) &&
                  row.absentOr("IndexNumberEnd", String(episode ?? -1))),
              let files = row.objects("MediaSources"), (1...32).contains(files.count),
              index != 0 || files.count == count, row.absentOr("MediaSourceCount", String(files.count))
        else { return false }
        var keys = Set<String>()
        var selected: OriginalDocument?
        for file in files {
            guard let id = file.string("Id"), kind == .emby || Self.guid(id),
                  keys.insert(id.lowercased().replacingOccurrences(of: "-", with: "")).inserted else { return false }
            if id == source { selected = file }
        }
        guard let file = selected else { return false }
        return file.singleFile && file.absentOr("CanDownload", "true") && file.absentOr("RequiresOpening", "false") &&
            file.absentOr("RequiresClosing", "false") && file.literal("Size") == String(bytes) &&
            file.literal("RunTimeTicks") == String(duration) && file.string("Container")?.lowercased() == container
    }

    private func matchesPlex(_ row: OriginalDocument) -> Bool {
        guard row.identifier("ratingKey") == item, row.string("type") == (episode == nil ? "movie" : "episode"),
              episode == nil || (row.literal("parentIndex") == season.map(String.init) &&
                  row.literal("index") == episode.map(String.init)),
              row.absentOr("canDownload", "true"),
              let versions = row.objects("Media"), versions.count == count else { return false }
        var mediaIDs = Set<String>(), partIDs = Set<String>(), selected = false
        for version in versions {
            guard let id = version.identifier("id"), Self.positiveID(id), mediaIDs.insert(id).inserted,
                  let files = version.objects("Part"), (1...32).contains(files.count) else { return false }
            for file in files {
                guard let number = file.identifier("id"), Self.positiveID(number), partIDs.insert(number).inserted,
                      file["key"] == nil || file.string("key")?.hasPrefix("/library/parts/\(number)/") == true
                else { return false }
                if id != source { continue }
                guard version.absentOr("canDownload", "true"), file.absentOr("canDownload", "true"),
                      files.count == 1, version.absentOr("partCount", "1"), part == number,
                      file.string("key") == partKey, file.literal("size") == String(bytes),
                      (file.literal("duration") ?? version.literal("duration")) == String(duration),
                      (file.string("container") ?? version.string("container"))?.lowercased() == container,
                      ["accessible", "exists"].allSatisfy({ file[$0] == nil || ["true", "1"].contains(file.literal($0)) })
                else { return false }
                selected = true
            }
        }
        return selected
    }
}

private typealias OriginalDocument = OwnerHistoryExactJSON.Object

private extension OriginalDocument {
    func string(_ key: String) -> String? { try? text(key) }
    func literal(_ key: String) -> String? { self[key].map { String(decoding: $0, as: UTF8.self) } }
    func identifier(_ key: String) -> String? { string(key) ?? literal(key) }
    func absentOr(_ key: String, _ value: String) -> Bool { self[key] == nil || literal(key) == value }
    func objects(_ key: String) -> [Self]? { try? OwnerHistoryExactJSON.array(required(key)).map(Self.init) }
    var singleFile: Bool {
        absentOr("PartCount", "1") && absentOr("AdditionalPartCount", "0") &&
        absentOr("HasAdditionalParts", "false") && (self["AdditionalParts"] == nil || objects("AdditionalParts")?.isEmpty == true) &&
        absentOr("SupportsDirectPlay", "true") && (self["VideoType"] == nil || string("VideoType") == "VideoFile")
    }
}

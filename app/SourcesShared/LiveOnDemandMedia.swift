import Foundation

/// Read only the freshly acknowledged rows of the selected installation. An old
/// presentation retained during a new load is never an authorization to play.
@MainActor
struct LiveOnDemandMedia {
    struct Target: Equatable, Identifiable {
        let id: String
        let season: Int?
        let episode: Int?
        let title: String?
    }

    let base: String
    let targets: [Target]
    let streams: [CoreStream]

    static func settled(_ frame: VortxJSON) -> Bool {
        let rows = (frame["metaItems"]?.array ?? []) + (frame["streams"]?.array ?? [])
        return !rows.isEmpty && !rows.contains { $0["content"]?["type"] == .string("Loading") }
    }

    init?(_ frame: VortxJSON, entry: LiveOnDemandIndex.Entry, target: Target?,
          membership: LiveStationMembership, country: String) {
        func matches(_ path: VortxJSON?, _ resource: String, _ id: String) -> Bool {
            path?["resource"] == .string(resource) && path?["type"] == .string(entry.type) &&
                path?["id"] == .string(id)
        }
        guard membership.hasPolicy, !membership.unavailable(entry.source),
              !membership.withholds(entry.titleID, provider: entry.source), entry.canOpen,
              let selected = frame["selected"], selected["liveProvider"] == nil,
              selected["onDemandProvider"] == .string(entry.source),
              matches(selected["metaPath"], "meta", entry.titleID),
              let rows = frame["metaItems"]?.array, rows.count == 1, let item = rows.first,
              let base = item["request"]?["base"]?.stringValue, LiveGuideChannel.digest(base) == entry.source,
              matches(item["request"]?["path"], "meta", entry.titleID),
              item["content"]?["type"] == .string("Ready"), let raw = item["content"]?["content"],
              let title = try? raw.decode(CoreMeta.self), title.type == entry.type, title.id == entry.titleID,
              LiveOnDemandIndex.publicLabel(title.name)?.lowercased() == entry.title.lowercased(),
              LiveViewerLease.permitsOnDemand(title, country: country),
              !title.stationAliases.contains(where: { membership.withholds($0, provider: entry.source) }),
              let details = try? raw.decode(CoreMetaItem.self), !details.indicatesLive, details.permitsAirInventory, details.permitsRelease,
              membership.permitsMetadata(details, from: base) else { return nil }
        let release = LiveOnDemandIndex.release(title)
        guard release.valid, entry.year == nil || release.year == nil || entry.year == release.year else { return nil }
        self.base = base
        let videos = details.videos ?? []
        let rawVideos = raw["videos"]?.array ?? []
        guard videos.count == rawVideos.count else { return nil }
        let ids = Dictionary(grouping: videos, by: \.id)
        let positions = Dictionary(grouping: videos) { [$0.season, $0.episode] }
        var available: [Target] = []
        for video in videos {
            guard ids[video.id]?.count == 1, LiveMultiviewDirect.supportsID(video.id),
                  !membership.withholds(video.id, provider: entry.source), video.permitsAirInventory,
                  video.permitsRelease, video.labelScope.allows(entry.titleID), !video.indicatesLive,
                  video.liveAllowance.permitsOnDemand(in: country),
                  video.released == nil || video.releasedDate.map({ $0 <= Date() }) == true else { continue }
            if entry.type == "series" {
                guard let season = video.season, (0...9999).contains(season),
                      let episode = video.episode, (1...99999).contains(episode),
                      positions[[season, episode]]?.count == 1, video.id != entry.titleID else { continue }
                // A local opaque video ID is valid. A canonical ID must identify this exact episode.
                if video.id.hasPrefix(entry.titleID + ":") || video.id.range(of: #"^tt[0-9]"#, options: .regularExpression) != nil {
                    guard video.id == "\(entry.titleID):\(season):\(episode)" else { continue }
                }
            } else {
                guard video.season == nil && video.episode == nil else { continue }
            }
            available.append(Target(id: video.id, season: video.season, episode: video.episode,
                                    title: video.title.flatMap(LiveOnDemandIndex.publicLabel)))
        }
        if entry.type == "movie" && videos.isEmpty {
            let id = details.behaviorHints?.defaultVideoId ?? entry.titleID
            guard LiveMultiviewDirect.supportsID(id), !membership.withholds(id, provider: entry.source) else { return nil }
            available = [.init(id: id, season: nil, episode: nil, title: nil)]
        }
        targets = available
        guard let target else {
            guard selected["streamPath"] == nil || selected["streamPath"] == .null else { return nil }
            streams = []
            return
        }
        guard available.contains(target), matches(selected["streamPath"], "stream", target.id) else { return nil }
        let groups = (frame["metaStreams"]?.array ?? []) + (frame["streams"]?.array ?? [])
        var result: [(String, CoreStream)] = []
        var blocked = Set<String>()
        for group in groups {
            guard group["request"]?["base"]?.stringValue?.utf8.elementsEqual(base.utf8) == true,
                  matches(group["request"]?["path"], "stream", target.id) else { return nil }
            guard group["content"]?["type"] == .string("Ready"),
                  let items = group["content"]?["content"]?.array else { continue }
            for value in items {
                guard let location = value["url"]?.stringValue, let key = Self.locationKey(location) else { continue }
                guard Self.allowed(value, country: country), let stream = try? value.decode(CoreStream.self),
                      stream.declaredType == nil || stream.declaredType == entry.type,
                      !stream.indicatesLive, stream.archive == nil, stream.ytId == nil, stream.externalUrl == nil,
                      stream.infoHash == nil, stream.nzbUrl == nil, stream.nzbUrls == nil,
                      !stream.isCommunityJavaScriptProvider, !stream.isTorrent, !stream.isUsenet,
                      stream.url == location else { blocked.insert(key); continue }
                if !result.contains(where: { $0.1 == stream }) { result.append((key, stream)) }
            }
        }
        streams = result.compactMap { blocked.contains($0.0) ? nil : $0.1 }
    }

    // One signed URL must not restore a denied copy of the same media path.
    // Keep resource selectors such as a file number distinct.
    private static func locationKey(_ raw: String) -> String? {
        guard raw.utf8.count <= 16_384, var parts = URLComponents(string: raw),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              ["http", "https"].contains(parts.scheme?.lowercased() ?? "") else { return nil }
        parts.host = host.lowercased()
        parts.scheme = parts.scheme?.lowercased()
        parts.fragment = nil
        let selectors = parts.queryItems?.filter { item in
            let name = item.name.lowercased()
            return !name.hasPrefix("x-amz-") && !["auth", "token", "sig", "signature", "key", "expires", "exp",
                "expiry", "auth_token", "access_token", "policy", "key-pair-id"].contains(name)
        }
        parts.queryItems = selectors?.isEmpty == false ? selectors : nil
        return parts.string
    }

    private static func allowed(_ raw: VortxJSON, country: String) -> Bool {
        guard let rights = try? raw.decode(CoreMeta.LiveAllowance.self) else { return false }
        return rights.permitsOnDemand(in: country)
    }
}

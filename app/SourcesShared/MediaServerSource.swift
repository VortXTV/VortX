import Foundation
import CryptoKit
import Combine
import SwiftUI

/// A per-detail-view `@StateObject` that resolves the current title against the user's connected media servers
/// (Plex / Jellyfin / Emby) and publishes the direct-play hits as extra source GROUPS (one per server) to merge
/// into the source list. The media-server analog of `TorBoxSearchSource` / `SourceIndexServeSource`: an
/// `ObservableObject` with a monotonic epoch, fail-soft, session-cached, and DORMANT without configuration.
///
/// DORMANCY (ledger-18 lesson): `refresh` returns synchronously BEFORE any resolver work when no server is
/// connected, so a fresh install with no server makes zero media-server network calls anywhere. One group per
/// server, id `mediaserver:<uuid>`, labelled with the server's display name; every stream carries the server
/// UUID in `CoreStream.vortxProvider` so the ranker tiers it and the player shows the honest direct-play error.
@MainActor
final class MediaServerSource: ObservableObject {
    /// The manual list can show a complete server while a peer is still checking.
    @Published private(set) var groups: [CoreStreamSourceGroup] = [] { didSet { epoch &+= 1 } }
    private(set) var epoch = 0
    /// Sealed page identity for the currently published direct-play groups.
    private var owner: MediaServerOwner?
    private var targetForOwner: SourceIndexIdentity.MediaServerTarget?
    var publishedTarget: SourceIndexIdentity.MediaServerTarget? {
        owner != nil && owner == MediaServerOwner.current ? targetForOwner : nil
    }
    @Published private(set) var settlementEpoch = 0
    private var settlementContentID: String?
    private var settlementActive = false
    private var settlementTerminal = false

    /// The title currently shown (its fetch key). Switching titles resets `groups`.
    private var shownKey: String?
    /// The fetch key in flight, so the paired `.onChange` + `.onAppear` for the same title resolve once.
    private var inFlightKey: String?
    /// Session cache keyed by "id|season|episode|title|year"; a hit re-publishes with no network.
    private var cache: [String: [CoreStreamSourceGroup]] = [:]
    private var hitsByPage: [String: [MediaServerHit]] = [:]
    private var omitted = Set<String>()
    @Published private var notices: [MediaServerCoordinator.Notice] = []
    private var cachedNotices: [String: [MediaServerCoordinator.Notice]] = [:]
    private var retryLookup: ((UUID) -> Void)?
    private var task: Task<Void, Never>?
    private var expiry: AnyCancellable?

    init() {
        // A 401 withdraws only this server, including cached direct links.
        // Other servers can finish the same round without another fetch.
        expiry = MediaServerOwner.credentialRejected.sink { [weak self] id in
            guard let self, let owner = self.owner, owner == MediaServerOwner.current else { return }
            let key = "mediaserver:\(id.uuidString)"
            self.hitsByPage = self.hitsByPage.mapValues { $0.filter { $0.serverId != id } }
            self.cache = self.cache.mapValues { $0.filter { $0.id != key } }
            if let index = self.notices.firstIndex(where: { $0.server == id }) {
                self.notices[index] = self.notices[index].current(for: owner)
            }
            if self.groups.contains(where: { $0.id == key }) {
                self.groups.removeAll { $0.id == key }
            }
        }
    }

    static var staleSelectionMessage: String {
        String(localized: "This server version has changed or expired. Refresh sources and choose it again.")
    }

    func needsVersionChoice(_ stream: CoreStream) -> Bool {
        stream.mediaServerSelectionID != nil && (groups.count > 1 || (groups.first?.streams.count ?? 0) > 1)
    }

    func unavailableMessage(for target: SourceIndexIdentity.MediaServerTarget?) -> String? {
        guard let target, publishedTarget == target, let shownKey, omitted.contains(shownKey) else { return nil }
        return String(localized: "Some server versions are unavailable. Choose a complete playable version.")
    }

    /// A stable edition id is for focus and deduplication only. Authorise
    /// the precise live row again after any wait and before launching it.
    func admits(_ stream: CoreStream, for target: SourceIndexIdentity.MediaServerTarget?, url: URL? = nil) -> Bool {
        guard let route = stream.mediaServerPlaybackURL else {
            return stream.mediaServerSelectionID == nil && stream.url?.hasPrefix("vortx-media://") != true
        }
        guard let target, target == publishedTarget, stream.mediaServerSelectionID != nil,
              let provider = stream.vortxProvider, let id = UUID(uuidString: provider), owner?.allows(id) == true,
              url == nil || route.absoluteString == url?.absoluteString,
              groups.contains(where: { $0.streams.contains(stream) }) else { return false }
        return stream.mediaServerLinkedFile != true || PlexMultipartGrant.admits(route, server: id, digest: stream.mediaServerEditionDigest)
    }

    /// Resolve only the still-published tap. A display label or a cached URL cannot select a download.
    func originalHit(_ stream: CoreStream, for target: SourceIndexIdentity.MediaServerTarget?) -> MediaServerHit? {
        guard admits(stream, for: target), let key = shownKey, let digest = stream.mediaServerEditionDigest,
              let rows = hitsByPage[key], let route = stream.mediaServerPlaybackURL, route.scheme != "vortx-plex" else { return nil }
        let matches = rows.filter {
            $0.editionDigest == digest && $0.serverId.uuidString == stream.vortxProvider &&
                ($0.playbackRoute ?? $0.streamURL) == route
        }
        return matches.count == 1 ? matches.first : nil
    }

    func settlementState(for contentID: String?) -> SourceContributorSettlement {
        guard let contentID, !MediaServerStore.shared.servers.isEmpty, let current = MediaServerOwner.current else { return .inactive }
        guard owner == current, settlementContentID == contentID else { return .pending }
        guard settlementActive else { return .inactive }
        return settlementTerminal ? .terminal : .pending
    }

    func settlementState(for target: SourceIndexIdentity.MediaServerTarget?) -> SourceContributorSettlement {
        settlementState(for: target?.token)
    }

    private func publishSettlement(contentID: String?, active: Bool, terminal: Bool) {
        guard settlementContentID != contentID || settlementActive != active
                || settlementTerminal != terminal else { return }
        settlementContentID = contentID
        settlementActive = active
        settlementTerminal = terminal
        settlementEpoch &+= 1
    }

    /// Resolve the current title on the connected servers, if any. Fail-soft and session-cached. Safe on every
    /// meta change / `.onAppear`. `imdb` is the detail id (imdb `tt...` or tmdb `tmdb:...`); `title`/`year` are
    /// the name+year fallback for GUID-less libraries; `season`/`episode` scope a series to one episode.
    func refresh(imdb: String?, season: Int? = nil, episode: Int? = nil, title: String? = nil,
                 year: Int? = nil, publicationTarget: SourceIndexIdentity.MediaServerTarget? = nil) {
        // DORMANCY GATE (synchronous, before any resolver work): no server -> no network, ever.
        let current = MediaServerOwner.current
        if owner != current {
            invalidateCache()
            owner = current
        }
        guard let current, !MediaServerStore.shared.servers.isEmpty else {
            clearResults(settlementTarget: publicationTarget)
            return
        }
        guard let target = publicationTarget,
              let lookup = target.lookup(imdb: imdb, season: season, episode: episode),
              lookup.providerID != nil || !(title ?? "").isEmpty else {
            clearResults(settlementTarget: publicationTarget)
            return
        }
        let idKey = lookup.providerID ?? ""
        let fetchKey = "\(idKey)|\(season ?? -1)|\(episode ?? -1)|\(title ?? "")|\(year ?? -1)|\(target.token)"
        if fetchKey != shownKey {
            task?.cancel()
            task = nil
            inFlightKey = nil
            shownKey = fetchKey
            targetForOwner = target
            notices = (cachedNotices[fetchKey] ?? []).map { $0.renewed() }
            // A delayed tap on A must not revive after A → B → cached A.
            groups = (cache[fetchKey] ?? []).map { group in
                let streams = group.streams.map { value in
                    var copy = value
                    copy.mediaServerSelectionID = UUID()
                    return copy
                }
                return CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: streams)
            }
            publishSettlement(contentID: target.token, active: true, terminal: cache[fetchKey] != nil)
        }
        retryLookup = { [weak self] server in
            guard let self, self.owner == current, current == MediaServerOwner.current,
                  self.shownKey == fetchKey, self.task == nil else { return }
            self.resolve(owner: current, target: target, fetchKey: fetchKey, imdb: lookup.providerID,
                         season: season, episode: episode, title: title, year: year, only: server)
        }
        if cache[fetchKey] != nil {
            if inFlightKey == nil { publishSettlement(contentID: target.token, active: true, terminal: true) }
            return
        }
        if inFlightKey == fetchKey { return }
        resolve(owner: current, target: target, fetchKey: fetchKey, imdb: lookup.providerID,
                season: season, episode: episode, title: title, year: year)
    }

    /// A delayed tap must still describe this exact failed attempt. Retrying
    /// never contacts or remints the routes of a successful sibling.
    func retry(_ notice: MediaServerCoordinator.Notice, for target: SourceIndexIdentity.MediaServerTarget?) {
        guard let target, target == publishedTarget, settlementTerminal, notice.canRetry,
              notices.contains(where: { $0.id == notice.id }), owner?.allows(notice.server) == true else { return }
        retryLookup?(notice.server)
    }

    func messages(for target: SourceIndexIdentity.MediaServerTarget?) -> [MediaServerCoordinator.Notice] {
        guard let target, target == publishedTarget, let owner else { return [] }
        // A different page can revoke access during this lookup or while this page is cached.
        return notices.map { $0.current(for: owner) }.filter { $0.stage.message != nil }
    }

    /// Successor and deadline-based consumers must never promote a provisional copy.
    var settledGroups: [CoreStreamSourceGroup] { settlementTerminal && publishedTarget != nil ? groups : [] }

    private func resolve(owner current: MediaServerOwner, target: SourceIndexIdentity.MediaServerTarget,
                         fetchKey: String, imdb: String?, season: Int?, episode: Int?, title: String?,
                         year: Int?, only: UUID? = nil) {
        task?.cancel()
        inFlightKey = fetchKey
        publishSettlement(contentID: target.token, active: true, terminal: false)
        let retained = only == nil ? [] : (hitsByPage[fetchKey] ?? []).filter { $0.serverId != only }
        task = Task { [weak self] in
            guard !Task.isCancelled, current == MediaServerOwner.current else { return }
            var unavailable = false
            let hits = await MediaServerCoordinator.shared.find(imdb: imdb, season: season, episode: episode,
                title: title, year: year, only: only, onProgress: { [weak self] progress, states in
                    guard let self, !Task.isCancelled, current == MediaServerOwner.current,
                          self.shownKey == fetchKey, self.inFlightKey == fetchKey else { return }
                    if let only, let status = states.first(where: { $0.server == only }),
                       let index = self.notices.firstIndex(where: { $0.server == only }) {
                        self.notices[index] = status
                    } else if only == nil {
                        self.notices = states
                    }
                    self.publish(retained + progress, owner: current, key: fetchKey, terminal: false)
                }, onOmission: { unavailable = true })
            guard !Task.isCancelled, let self,
                  self.shownKey == fetchKey, self.inFlightKey == fetchKey else { return }
            guard current == MediaServerOwner.current else {
                self.invalidateCache()
                return
            }
            self.inFlightKey = nil
            self.task = nil
            self.publish(retained + hits, owner: current, key: fetchKey, terminal: true)
            if unavailable { self.omitted.insert(fetchKey) }
            self.cache[fetchKey] = self.groups
            self.cachedNotices[fetchKey] = self.notices
            self.publishSettlement(contentID: target.token, active: true, terminal: true)
        }
    }

    private func publish(_ hits: [MediaServerHit], owner: MediaServerOwner, key: String, terminal: Bool) {
        let admitted = hits.filter { owner.allows($0.serverId) }
        guard terminal || !admitted.isEmpty || !groups.isEmpty else { return }
        let byServer = Dictionary(grouping: admitted, by: \.serverId)
        let ordered = notices.isEmpty ? admitted : notices.flatMap { byServer[$0.server] ?? [] }
        let previous = hitsByPage[key] ?? []
        if previous == ordered, !groups.isEmpty { return }
        hitsByPage[key] = ordered
        // A fresh UUID is authority for a new tap. Keep the actual row and
        // token when another server finishes during an explicit selection.
        let prior = Dictionary(grouping: previous, by: \.serverId)
        let built = Self.buildGroups(from: ordered, revision: owner.revision, names: notices).map { group in
            guard let existing = groups.first(where: { $0.id == group.id }),
                  let server = group.streams.first?.vortxProvider.flatMap(UUID.init(uuidString:)),
                  prior[server] == byServer[server] else { return group }
            return existing
        }
        if built != groups { groups = built }
    }

    #if SOURCE_INDEX_IDENTITY_TESTING
    var ownerStateForTesting: (shownKey: String?, inFlightKey: String?, hasTask: Bool) {
        (shownKey: shownKey, inFlightKey: inFlightKey, hasTask: task != nil)
    }
    #endif

    /// Empty the published groups without touching the session cache (for an owner that reuses one instance
    /// across titles). A title that cannot resolve (no server / no id) must see it EMPTY.
    func clearResults() {
        clearResults(settlementTarget: nil)
    }

    /// Re-find sources: drop the SESSION cache so the next `refresh` re-resolves the title on the connected
    /// servers instead of re-publishing the cached hits, then blank the published groups via `clearResults`.
    /// The whole store is emptied because this source is a per-detail-view `@StateObject` (its cache only ever
    /// holds this one screen's title/episodes), and the dormancy gate (no server -> no network) and every
    /// other protection are untouched. Only the per-title result cache is invalidated.
    func invalidateCache() {
        hitsByPage.removeAll()
        cache.removeAll()
        cachedNotices.removeAll()
        omitted.removeAll()
        clearResults()
    }

    private func clearResults(settlementTarget: SourceIndexIdentity.MediaServerTarget?) {
        task?.cancel()
        task = nil
        inFlightKey = nil
        shownKey = nil
        targetForOwner = nil
        notices = []
        retryLookup = nil
        publishSettlement(contentID: settlementTarget?.token, active: false, terminal: true)
        if !groups.isEmpty { groups = [] }
    }

    // MARK: Mapping (pure, off-main-safe)

    /// One `CoreStreamSourceGroup` per server from the hits. `nonisolated` so it can run off the main actor.
    private nonisolated static func buildGroups(from hits: [MediaServerHit], revision: UUID,
                                                  names labels: [MediaServerCoordinator.Notice]) -> [CoreStreamSourceGroup] {
        var seen = Set<UUID>()
        let order = hits.map(\.serverId).filter { seen.insert($0).inserted }
        let byServer = Dictionary(grouping: hits, by: \.serverId)
        let names = Dictionary(grouping: order, by: { byServer[$0]?.first?.serverName ?? "" })
        return order.compactMap { id in
            guard let copies = byServer[id], let first = copies.first else { return nil }
            var name = first.serverName.isEmpty ? "My Server" : first.serverName
            if let label = labels.first(where: { $0.server == id }) { name = label.name }
            else if let siblings = names[first.serverName], siblings.count > 1,
               let index = siblings.sorted(by: { $0.uuidString < $1.uuidString }).firstIndex(of: id) {
                name += " \(index + 1)"
            }
            let streams = copies.sorted { $0.editionKey < $1.editionKey }.enumerated().compactMap { index, hit in
                var labels = [name]
                if copies.count > 1 { labels.append(String(localized: "Version \(index + 1)")) }
                if let cut = hit.editionName { labels.append(cut) }
                return synthetic(from: hit, label: labels.joined(separator: " · "), revision: revision)
            }
            guard !streams.isEmpty else { return nil }
            return CoreStreamSourceGroup(id: "mediaserver:\(id.uuidString)", addon: name, streams: streams)
        }
    }

    /// Map a hit to a synthetic `CoreStream` via JSON round-trip (mirrors `TorBoxSearch.make`, so it tracks the
    /// struct's optional field set with no manual memberwise init). Sets the `vortxProvider` provenance marker.
    private nonisolated static func synthetic(from hit: MediaServerHit, label: String, revision: UUID) -> CoreStream? {
        var descParts = ["Direct Play"]
        if let f = hit.fileName, !f.isEmpty { descParts.append(f) }
        if let c = hit.container, !c.isEmpty { descParts.append(c) }
        if let r = hit.resolution { descParts.append("\(r)p") }
        if let s = hit.sizeBytes { descParts.append(byteSize(s)) }
        descParts.append(contentsOf: hit.formatDetails)
        var behaviorHints: [String: Any] = ["bingeGroup": "vortx-ms-\(hit.serverId.uuidString)"]
        if let f = hit.fileName, !f.isEmpty { behaviorHints["filename"] = f }
        if let bytes = hit.sizeBytes { behaviorHints["videoSize"] = String(bytes) }
        // Keep both credentials and the temporary loopback capability out of stable
        // identity, persistence and the JSON round-trip. Only playback needs them.
        let digest = SHA256.hash(data: Data(hit.editionKey.utf8)).map { String(format: "%02x", $0) }.joined()
        let identity = "vortx-media://\(hit.serverId.uuidString)/\(digest)"
        let json: [String: Any] = [
            "url": identity,
            "name": label,
            "description": descParts.joined(separator: " · "),
            "vortxProvider": hit.serverId.uuidString,
            "behaviorHints": behaviorHints,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        guard var stream = try? JSONDecoder().decode(CoreStream.self, from: data) else { return nil }
        stream.mediaServerSelectionID = UUID()
        stream.mediaServerEditionDigest = hit.editionDigest
        stream.mediaServerGrantRevision = revision
        stream.mediaServerLinkedFile = hit.playbackRoute != nil
        stream.mediaServerPlaybackURL = hit.playbackRoute ?? hit.streamURL
        return stream
    }

    private nonisolated static func byteSize(_ bytes: Int64) -> String {
        let fmt = ByteCountFormatter()
        fmt.countStyle = .binary
        return fmt.string(fromByteCount: bytes)
    }

    // MARK: Merge

    /// Merge only with the typed media-server capability proving the published token matches the page token.
    nonisolated static func merge(
        authorizedBy authorization: SourceIndexIdentity.MediaServerMergeAuthorization?,
        _ extra: [CoreStreamSourceGroup],
        into groups: [CoreStreamSourceGroup]
    ) -> [CoreStreamSourceGroup] {
        guard authorization != nil else { return groups }
        guard !extra.isEmpty else { return groups }
        var seenURLs: Set<String> = []
        for g in groups { for s in g.streams { if let u = s.url { seenURLs.insert(u) } } }
        let fresh = extra.compactMap { g -> CoreStreamSourceGroup? in
            let streams = g.streams.filter { s in s.url.map { !seenURLs.contains($0) } ?? true }
            guard !streams.isEmpty else { return nil }
            return CoreStreamSourceGroup(id: g.id, addon: g.addon, streams: streams)
        }
        guard !fresh.isEmpty else { return groups }
        return groups + fresh
    }
}

struct MediaServerSourceNotices: View {
    @ObservedObject var source: MediaServerSource
    let target: SourceIndexIdentity.MediaServerTarget?

    var body: some View {
        ForEach(source.messages(for: target)) { notice in
            if let message = notice.stage.message {
                HStack {
                    Text(verbatim: "\(notice.name) · \(message)")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if notice.canRetry && source.settlementState(for: target) == .terminal {
                        Button("Retry") { source.retry(notice, for: target) }
                            .accessibilityLabel(Text("Retry \(notice.name)"))
                    }
                }
            }
        }
    }
}

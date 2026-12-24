import SwiftUI

/// "Recently added on <server>": Home/Discover rails of the newest movies and shows on the user's connected
/// media servers (Plex / Jellyfin / Emby), rendered as ordinary catalog cards that open the normal detail page
/// by IMDb id. Show server titles first. Optional poster lookups carry only the public id and media type.
///
/// DORMANT with no server (ledger-18): `refresh` returns before any network when the store is empty, and the
/// heavy fetch + JSON decode run in a `nonisolated static` off the main actor (the PR #128 flowOn discipline:
/// never parse library-sized responses on the main thread). Throttled to a 30 min TTL plus manual refresh.
@MainActor
final class MediaServerCatalogsModel: ObservableObject {
    /// One rail per (server, kind). `id` is stable so SwiftUI diffing is cheap.
    struct Rail: Identifiable, Equatable {
        let id: String
        let serverID: UUID
        let title: String
        var items: [MetaPreview]
    }

    enum State: Error, Sendable {
        case empty, denied, reconnect, unavailable, unsupported, noMatchingCards

        var message: String {
            switch self {
            case .empty: return String(localized: "No recent items.")
            case .denied: return String(localized: "Access denied by the server.")
            case .reconnect: return String(localized: "Sign in again in Media servers.")
            case .unavailable: return String(localized: "Could not load recent items.")
            case .unsupported: return String(localized: "This server does not support recently added items.")
            case .noMatchingCards: return String(localized: "No matching title cards.")
            }
        }
    }

    struct Notice: Identifiable, Sendable {
        let id: UUID
        let name: String
        let state: State
    }

    private struct Shelf: Sendable {
        var rails: [Rail] = []
        var notices: [Notice] = []
    }

    @Published private var shelf = Shelf()
    private var owner: MediaServerOwner?
    private var posterRevision: UUID?
    var rails: [Rail] {
        guard posterRevision == MediaServerStore.shared.homePosterRevision else { return [] }
        return shelf.rails.filter { owner?.allows($0.serverID) == true }
    }
    var notices: [Notice] {
        guard let owner, owner == MediaServerOwner.current else { return [] }
        let reconnect = MediaServerStore.shared.servers.filter(\.needsReauth).map {
            Notice(id: $0.id, name: $0.kind.rawValue.capitalized, state: .reconnect)
        }
        let ids = Set(reconnect.map(\.id))
        return reconnect + shelf.notices.filter { !ids.contains($0.id) }
    }
    private var requestID = UUID()

    private nonisolated static let maxItems = 25
    private static let refreshInterval: TimeInterval = 30 * 60
    private var lastRefresh: Date?
    private var loadTask: Task<Void, Never>?

    deinit { loadTask?.cancel() }

    #if MEDIA_SERVER_FIXTURES
    func expireFixtureCache() { lastRefresh = nil }
    var fixtureRefresh: Task<Void, Never>? { loadTask }
    #endif

    /// The per-server auth snapshot the off-main fetch needs, captured on the main actor (Keychain read here).
    private struct ServerAuth: Sendable {
        let owner: MediaServerOwner
        let id: UUID
        let kind: MediaServerKind
        let name: String
        let base: String
        let token: String
        let userId: String
    }

    func refresh() {
        let store = MediaServerStore.shared
        guard !store.servers.isEmpty, let current = MediaServerOwner.current else { clear(); return }
        let revision = store.homePosterRevision
        if owner != current || posterRevision != revision {
            clear()
            owner = current
            posterRevision = revision
        }
        if let last = lastRefresh, Date().timeIntervalSince(last) < Self.refreshInterval { return }
        guard loadTask == nil else { return }
        var missing: [Notice] = []
        let auth: [ServerAuth] = store.servers.compactMap { r in
            let token = store.token(for: r.id) ?? ""
            let name = MediaServerAuth.safeLabel(r.name, token: token) ?? r.kind.rawValue
            guard !r.needsReauth, !token.isEmpty else {
                missing.append(Notice(id: r.id, name: name, state: .reconnect))
                return nil
            }
            guard let first = r.urls.first, let base = MediaServerResolve.normalizedBase(first) else {
                missing.append(Notice(id: r.id, name: name, state: .unavailable))
                return nil
            }
            return ServerAuth(owner: current, id: r.id, kind: r.kind, name: name, base: base, token: token, userId: r.userId)
        }
        let request = UUID()
        requestID = request
        loadTask = Task { [weak self] in
            defer { if self?.requestID == request { self?.loadTask = nil } }
            let firstLoad = auth.count > 1 && self?.shelf.rails.isEmpty == true
            var built = await Self.fetchAll(auth, owner: current, onTitles: { [weak self] rows in
                guard firstLoad, let self, !Task.isCancelled, self.requestID == request,
                      self.owner == current, current == MediaServerOwner.current,
                      store.homePosterRevision == revision else { return }
                self.shelf.rails = rows.filter { current.allows($0.serverID) }
            }) { [weak self] notice in
                // The previous shelf stays visible during refresh. Withdraw just this server
                // before waiting for the next one, even if it never returns.
                guard let self, !Task.isCancelled, self.requestID == request,
                      self.owner == current, current.allows(notice.id) else { return }
                self.shelf = Shelf(rails: self.shelf.rails.filter { $0.serverID != notice.id },
                                   notices: self.shelf.notices.filter { $0.id != notice.id } + [notice])
                if notice.state == .reconnect { current.expired(notice.id) }
            }
            guard !Task.isCancelled, self?.requestID == request, self?.owner == current,
                  current == MediaServerOwner.current, store.homePosterRevision == revision else { return }
            built.rails.removeAll { !current.allows($0.serverID) }
            built.notices += missing
            self?.lastRefresh = Date()
            self?.shelf = built
            guard store.showHomePosters else { return }
            for rail in built.rails {
                guard !Task.isCancelled, self?.requestID == request,
                      revision == store.homePosterRevision, current == MediaServerOwner.current else { return }
                guard current.allows(rail.serverID) else { continue }
                let items = await Self.addPosters(to: rail, owner: current, revision: revision)
                guard let self, !Task.isCancelled, self.requestID == request, revision == store.homePosterRevision,
                      current.allows(rail.serverID), items != rail.items,
                      let index = self.shelf.rails.firstIndex(where: { $0.id == rail.id }) else { continue }
                self.shelf.rails[index].items = items
            }
        }
    }

    func clear() {
        requestID = UUID()
        loadTask?.cancel(); loadTask = nil
        owner = nil
        posterRevision = nil
        shelf = Shelf()
        lastRefresh = nil
    }

    private nonisolated static func fetchAll(_ auth: [ServerAuth], owner: MediaServerOwner,
                                             onTitles: @MainActor @Sendable ([Rail]) -> Void,
                                             onRefusal: @MainActor @Sendable (Notice) -> Void) async -> Shelf {
        var out = Shelf()
        for a in auth {
            guard !Task.isCancelled, await MediaServerOwner.current == owner else { break }
            do {
                let (movies, shows) = try await recentlyAdded(a)
                guard !Task.isCancelled, await owner.allows(a.id) else { continue }
                let count = out.rails.count
                if let rail = rail(server: a, kind: "movie", seeds: movies, suffix: "Movies") { out.rails.append(rail) }
                if let rail = rail(server: a, kind: "series", seeds: shows, suffix: "Shows") { out.rails.append(rail) }
                if count == out.rails.count { throw movies.isEmpty && shows.isEmpty ? State.empty : State.noMatchingCards }
                await onTitles(out.rails)
            } catch {
                let notice = Notice(id: a.id, name: a.name, state: error as? State ?? .unavailable)
                if notice.state == .denied || notice.state == .reconnect { await onRefusal(notice) }
                out.notices.append(notice)
            }
        }
        return out
    }

    private nonisolated static func rail(server a: ServerAuth, kind: String,
                                         seeds: [(imdb: String, title: String)], suffix: String) -> Rail? {
        var seen = Set<String>()
        var items: [MetaPreview] = []
        for (id, title) in seeds {
            guard (7...14).contains(id.utf8.count), id.hasPrefix("tt"),
                  id.utf8.dropFirst(2).allSatisfy({ (48...57).contains($0) }),
                  !id.contains(a.token), seen.insert(id).inserted else { continue }
            let name = MediaServerResolve.label(title, token: a.token).flatMap {
                // Do not display a private filename while waiting for artwork or when lookups are off.
                let privateLabel = #"\.(mkv|mp4|m4v|avi|mov|ts|m2ts|mts|webm|wmv|flv|mpg|mpeg|ogv|3gp|vob|divx|iso|strm)\s*($|[?#])|[?&#][^ ]*=|%2f|%5c"#
                return $0.range(of: privateLabel, options: [.regularExpression, .caseInsensitive]) == nil ? $0 : nil
            }
            items.append(MetaPreview(id: id, type: kind, name: name ?? id, poster: nil,
                                     posterShape: nil, popularity: nil))
            if items.count == maxItems { break }
        }
        guard !items.isEmpty else { return nil }
        return Rail(id: "mediaserver:\(a.id.uuidString):\(kind)",
                    serverID: a.id, title: "Recently added on \(a.name) · \(suffix)", items: items)
    }

    private nonisolated static func addPosters(to rail: Rail, owner: MediaServerOwner,
                                                revision: UUID) async -> [MetaPreview] {
        await withTaskGroup(of: (Int, MetaPreview?).self) { group in
            var items = rail.items
            var next = 0
            func schedule(_ index: Int) {
                let seed = rail.items[index]
                group.addTask {
                    guard !Task.isCancelled, await owner.allows(rail.serverID),
                          await MediaServerStore.shared.homePosterRevision == revision else { return (index, nil) }
                    let card = await CinemetaPreviewResolver.preview(imdb: seed.id, type: seed.type,
                                                                   fallbackTitle: "", requireMatch: true)
                    guard let card, card.id == seed.id, card.type == seed.type else { return (index, nil) }
                    return (index, card)
                }
            }
            while next < min(items.count, 4) { schedule(next); next += 1 }
            while let (index, card) = await group.next() {
                guard !Task.isCancelled, await owner.allows(rail.serverID),
                      await MediaServerStore.shared.homePosterRevision == revision else {
                    group.cancelAll()
                    break
                }
                if let card { items[index] = card }
                if next < items.count { schedule(next); next += 1 }
            }
            return items
        }
    }

    private nonisolated static func recentlyAdded(_ a: ServerAuth) async throws -> (movies: [(imdb: String, title: String)], shows: [(imdb: String, title: String)]) {
        switch a.kind {
        case .plex:            return try await plexRecentlyAdded(a)
        case .jellyfin, .emby: return try await jellyfinRecentlyAdded(a)
        }
    }

    // MARK: Jellyfin / Emby

    private nonisolated static func jellyfinRecentlyAdded(_ a: ServerAuth) async throws -> (movies: [(imdb: String, title: String)], shows: [(imdb: String, title: String)]) {
        // Remember compatibility only for this server and this refresh.
        var legacy = a.kind == .emby
        func latest(_ type: String) async throws -> [(imdb: String, title: String)] {
            do {
                return try await jellyfinLatest(a, includeType: type, legacy: legacy)
            } catch State.unsupported where !legacy {
                legacy = true
                return try await jellyfinLatest(a, includeType: type, legacy: true)
            }
        }
        let movies = try await latest("Movie")
        try Task.checkCancellation()
        let shows = try await latest("Series")
        return (movies, shows)
    }

    private nonisolated static func jellyfinLatest(_ a: ServerAuth, includeType: String, legacy: Bool) async throws -> [(imdb: String, title: String)] {
        guard MediaServerResolve.validID(a.userId) else { throw State.unavailable }
        let scope = legacy ? "/Users/\(a.userId)" : ""
        guard var comps = URLComponents(string: "\(a.base)\(scope)/Items/Latest") else { throw State.unavailable }
        let viewer = legacy ? [] : [URLQueryItem(name: "userId", value: a.userId)]
        comps.queryItems = viewer + [
            URLQueryItem(name: "IncludeItemTypes", value: includeType),
            URLQueryItem(name: "Fields", value: "ProviderIds"),
            URLQueryItem(name: "Limit", value: String(maxItems)),
        ]
        guard let url = comps.url else { throw State.unavailable }
        var req = URLRequest(url: url)
        if a.kind == .jellyfin {
            guard let header = MediaServerAuth.jellyfinHeader(token: a.token) else { throw State.reconnect }
            req.setValue(header, forHTTPHeaderField: "Authorization")
        } else {
            req.setValue(a.token, forHTTPHeaderField: "X-Emby-Token")
        }
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        // Latest returns a bare array of items.
        struct Item: Decodable {
            let name: String?; let type: String?; let providerIds: [String: String]?
            enum CodingKeys: String, CodingKey { case name = "Name", type = "Type", providerIds = "ProviderIds" }
            var imdb: String? { providerIds?.first(where: { $0.key.lowercased() == "imdb" })?.value }
        }
        guard !Task.isCancelled, await a.owner.allows(a.id) else { throw CancellationError() }
        let data = try await fetch(req, latest: true)
        guard let items = try? JSONDecoder().decode([Item].self, from: data) else { throw State.unavailable }
        return items.compactMap { item in
            guard item.type == nil || item.type == includeType else { return nil }
            return item.imdb.map { ($0, item.name ?? "") }
        }
    }

    // MARK: Plex

    private nonisolated static func plexRecentlyAdded(_ a: ServerAuth) async throws -> (movies: [(imdb: String, title: String)], shows: [(imdb: String, title: String)]) {
        guard var comps = URLComponents(string: "\(a.base)/library/recentlyAdded") else { throw State.unavailable }
        comps.queryItems = [URLQueryItem(name: "includeGuids", value: "1"),
                            URLQueryItem(name: "X-Plex-Token", value: a.token)]
        guard let url = comps.url else { throw State.unavailable }
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        struct Container: Decodable { let mediaContainer: MC?
            enum CodingKeys: String, CodingKey { case mediaContainer = "MediaContainer" } }
        struct MC: Decodable { let metadata: [M]?
            enum CodingKeys: String, CodingKey { case metadata = "Metadata" } }
        struct M: Decodable { let title: String?; let type: String?; let guid: [G]?
            enum CodingKeys: String, CodingKey { case title, type, guid = "Guid" } }
        struct G: Decodable { let id: String? }
        guard !Task.isCancelled, await a.owner.allows(a.id) else { throw CancellationError() }
        let data = try await fetch(req)
        guard let decoded = try? JSONDecoder().decode(Container.self, from: data), decoded.mediaContainer != nil else { throw State.unavailable }
        var movies: [(String, String)] = []
        var shows: [(String, String)] = []
        for m in decoded.mediaContainer?.metadata ?? [] {
            guard let imdb = (m.guid ?? []).compactMap({ $0.id }).first(where: { $0.hasPrefix("imdb://") })?
                .replacingOccurrences(of: "imdb://", with: "") else { continue }
            let entry = (imdb, m.title ?? "")
            if m.type == "movie" { movies.append(entry) }
            // A season or episode GUID is never the parent show's detail identity.
            else if m.type == "show" { shows.append(entry) }
        }
        return (movies, shows)
    }

    // MARK: Shared helpers

    private nonisolated static func fetch(_ request: URLRequest, latest: Bool = false) async throws -> Data {
        let (stream, response) = try await MediaServerAuth.client.bytes(for: request)
        let task = stream.task
        defer { task.cancel() }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200:
            return try await withTaskCancellationHandler {
                var data = Data()
                for try await byte in stream {
                    guard data.count < 1_048_576 else { throw State.unavailable }
                    if data.count.isMultiple(of: 4096) { try Task.checkCancellation() }
                    data.append(byte)
                }
                try Task.checkCancellation()
                return data
            } onCancel: { task.cancel() }
        case 401: throw State.reconnect
        case 403: throw State.denied
        case 404, 405: throw latest ? State.unsupported : State.unavailable
        default: throw State.unavailable
        }
    }
}

/// The title remains on the card when labels are hidden and artwork is still loading or disabled.
struct ServerTitleArt: View {
    let title: String
    let type: String
    let accent: Color
    let showTitle: Bool

    var body: some View {
        LinearGradient(colors: [accent.opacity(0.10), accent.opacity(0.24)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: type == "movie" ? "film" : "tv").foregroundStyle(accent)
                        .accessibilityHidden(true)
                    if showTitle {
                        Text(verbatim: title).font(.headline).multilineTextAlignment(.center)
                            .foregroundStyle(.primary).lineLimit(4).minimumScaleFactor(0.72)
                    }
                }
                .padding(8)
            }
    }
}

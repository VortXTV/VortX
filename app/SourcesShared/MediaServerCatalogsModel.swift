import SwiftUI

/// "Recently added on <server>": Home/Discover rails of the newest movies and shows on the user's connected
/// media servers (Plex / Jellyfin / Emby), rendered as ordinary catalog cards that open the normal detail page
/// by IMDb id. The media-server analog of `TraktRailsModel`: client-side only, ZERO engine writes, poster and
/// name resolved through Cinemeta (so the art matches the rest of the app and no server token rides in an image
/// URL), items without an IMDb-resolvable id skipped in v1 (the detail page is provider-id keyed).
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
        let items: [MetaPreview]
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
    var rails: [Rail] { shelf.rails.filter { owner?.allows($0.serverID) == true } }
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
        if owner != current { clear(); owner = current }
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
            var built = await Self.fetchAll(auth, owner: current) { [weak self] notice in
                // The previous shelf stays visible during refresh. Withdraw just this server
                // before waiting for the next one, even if it never returns.
                guard let self, !Task.isCancelled, self.requestID == request,
                      self.owner == current, current.allows(notice.id) else { return }
                self.shelf = Shelf(rails: self.shelf.rails.filter { $0.serverID != notice.id },
                                   notices: self.shelf.notices.filter { $0.id != notice.id } + [notice])
                if notice.state == .reconnect { current.expired(notice.id) }
            }
            guard let self, !Task.isCancelled, self.requestID == request,
                  self.owner == current, current == MediaServerOwner.current else { return }
            built.rails.removeAll { !current.allows($0.serverID) }
            built.notices += missing
            self.lastRefresh = Date()
            self.shelf = built
        }
    }

    func clear() {
        requestID = UUID()
        loadTask?.cancel(); loadTask = nil
        owner = nil
        shelf = Shelf()
        lastRefresh = nil
    }

    private nonisolated static func fetchAll(_ auth: [ServerAuth], owner: MediaServerOwner,
                                             onRefusal: @MainActor @Sendable (Notice) -> Void) async -> Shelf {
        var out = Shelf()
        for a in auth {
            guard !Task.isCancelled, await MediaServerOwner.current == owner else { break }
            do {
                let (movies, shows) = try await recentlyAdded(a)
                guard !Task.isCancelled, await owner.allows(a.id) else { continue }
                let count = out.rails.count
                if let rail = await rail(server: a, kind: "movie", seeds: movies, suffix: "Movies") { out.rails.append(rail) }
                guard !Task.isCancelled, await owner.allows(a.id) else { continue }
                if let rail = await rail(server: a, kind: "series", seeds: shows, suffix: "Shows") { out.rails.append(rail) }
                if count == out.rails.count { throw movies.isEmpty && shows.isEmpty ? State.empty : State.noMatchingCards }
            } catch {
                let notice = Notice(id: a.id, name: a.name, state: error as? State ?? .unavailable)
                if notice.state == .denied || notice.state == .reconnect { await onRefusal(notice) }
                out.notices.append(notice)
            }
        }
        return out
    }

    /// Resolve one rail's seeds to Cinemeta cards; nil when nothing resolved (so the rail is hidden).
    private nonisolated static func rail(server a: ServerAuth, kind: String,
                                         seeds: [(imdb: String, title: String)], suffix: String) async -> Rail? {
        guard !seeds.isEmpty else { return nil }
        let capped = Array(seeds.filter {
            $0.imdb.range(of: #"^tt[0-9]{5,12}$"#, options: .regularExpression) != nil && !$0.imdb.contains(a.token)
        }.prefix(maxItems))
        let resolved: [(Int, MetaPreview)] = await withTaskGroup(of: (Int, MetaPreview?).self) { group in
            for (i, seed) in capped.enumerated() {
                group.addTask {
                    guard !Task.isCancelled, await a.owner.allows(a.id),
                          let card = await CinemetaPreviewResolver.preview(imdb: seed.imdb, type: kind,
                              fallbackTitle: MediaServerAuth.safeLabel(seed.title, token: a.token) ?? ""),
                          !Task.isCancelled, await a.owner.allows(a.id),
                          card.id == seed.imdb, card.type == kind else { return (i, nil) }
                    return (i, card)
                }
            }
            var acc: [(Int, MetaPreview)] = []
            for await (i, p) in group { if let p { acc.append((i, p)) } }
            return acc
        }
        let items = resolved.sorted { $0.0 < $1.0 }.map(\.1)
        guard !items.isEmpty else { return nil }
        return Rail(id: "mediaserver:\(a.id.uuidString):\(kind)",
                    serverID: a.id, title: "Recently added on \(a.name) · \(suffix)", items: items)
    }

    /// A refusal, a malformed payload and a valid empty list are distinct outcomes.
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
            let name: String?; let providerIds: [String: String]?
            enum CodingKeys: String, CodingKey { case name = "Name", providerIds = "ProviderIds" }
            var imdb: String? { providerIds?.first(where: { $0.key.lowercased() == "imdb" })?.value }
        }
        guard !Task.isCancelled, await a.owner.allows(a.id) else { throw CancellationError() }
        let data = try await fetch(req, latest: true)
        guard let items = try? JSONDecoder().decode([Item].self, from: data) else { throw State.unavailable }
        return items.compactMap { item in item.imdb.map { ($0, item.name ?? "") } }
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
            else if m.type == "show" || m.type == "season" || m.type == "episode" { shows.append(entry) }
        }
        return (movies, shows)
    }

    // MARK: Shared helpers

    private nonisolated static func fetch(_ request: URLRequest, latest: Bool = false) async throws -> Data {
        let (data, response) = try await MediaServerAuth.client.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return data
        case 401: throw State.reconnect
        case 403: throw State.denied
        case 404, 405: throw latest ? State.unsupported : State.unavailable
        default: throw State.unavailable
        }
    }
}

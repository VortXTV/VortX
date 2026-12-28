import Foundation
import Combine

/// Deliberately session-only. No catalogue text, search strings, watch flags or
/// credentials enter shared storage. Never read another viewer's known titles.
@MainActor final class ServerLibraryMemory: ObservableObject {
    static let shared = ServerLibraryMemory()
    struct Position: Equatable {
        var offset = 0
        var anchor: String?
    }
    private struct Shelf: Hashable {
        let server: UUID
        let kind: ServerLibrary.Kind
    }
    private struct Proof {
        let shelf: Shelf
        let offset: Int
        let order: ServerLibrary.Order
        let search: UUID?
        let ids: Set<ServerLibrary.Credit>
    }
    private var owner: MediaServerOwner?
    private var positions = [Shelf: Position]()
    @Published private var pages = [Proof]()

    func lastKind(_ owner: MediaServerOwner, _ server: UUID) -> ServerLibrary.Kind {
        guard self.owner == owner, ServerLibraryChoice.current(owner, server) else { return .movie }
        return pages.last { $0.shelf.server == server && $0.search == nil && $0.order == .title }?.shelf.kind ?? .movie
    }

    func position(_ owner: MediaServerOwner, _ server: UUID, kind: ServerLibrary.Kind) -> Position {
        guard self.owner == owner, ServerLibraryChoice.current(owner, server) else { return Position() }
        return positions[Shelf(server: server, kind: kind)] ?? Position()
    }

    func credits(_ owner: MediaServerOwner, _ server: UUID) -> Set<ServerLibrary.Credit> {
        guard self.owner == owner, ServerLibraryChoice.current(owner, server) else { return [] }
        return pages.reduce(into: []) { result, page in
            if page.shelf.server == server { result.formUnion(page.ids) }
        }
    }

    func withdraw(_ owner: MediaServerOwner, _ server: UUID) {
        guard self.owner == owner else { return }
        pages.removeAll { $0.shelf.server == server }
        positions = positions.filter { $0.key.server != server }
    }

    func accept(_ page: ServerLibrary.Page, owner: MediaServerOwner, server: UUID, query: ServerLibrary.Query,
                search: UUID?) {
        guard ServerLibraryChoice.current(owner, server) else { return }
        if self.owner != owner {
            positions.removeAll()
            pages.removeAll()
            self.owner = owner
        }
        let shelf = Shelf(server: server, kind: query.kind)
        let offset = query.search.isEmpty && query.order == .title ? query.offset : nil
        if let offset, positions[shelf]?.offset != offset { positions[shelf] = Position(offset: offset) }
        // Retain only bounded, returned evidence. A refreshed page replaces its
        // previous facts. Searches never move the shelf's saved position.
        let proof = Proof(shelf: shelf, offset: query.offset, order: query.order, search: search,
                          ids: Set(page.rows.flatMap(\.credits)))
        var updated = pages.filter {
            $0.shelf != shelf || $0.offset != query.offset || $0.order != query.order || $0.search != search
        }
        if updated.count >= 128 { updated.removeFirst() }
        pages = updated + [proof]
    }

    func remember(_ anchor: String, owner: MediaServerOwner, server: UUID, query: ServerLibrary.Query) {
        guard self.owner == owner, ServerLibraryChoice.current(owner, server), query.search.isEmpty, query.order == .title else { return }
        positions[Shelf(server: server, kind: query.kind)] = Position(offset: query.offset, anchor: anchor)
    }
}

/// One explicit action loads one page. The server is never inferred from its
/// display name, and a delayed response cannot publish under a different grant.
@MainActor final class ServerLibrarySession: ObservableObject {
    let owner: MediaServerOwner
    let server: UUID
    private let memory: ServerLibraryMemory
    @Published private var result: ServerLibrary.Page?
    @Published private(set) var query = ServerLibrary.Query()
    @Published private(set) var loading = false
    @Published private(set) var failure: MediaServerCatalogsModel.State?
    private var serial = UUID()
    private var request: Task<Void, Never>?
    private var watchAccess = false
    private var searchID: UUID?
    private var previous = [Int]()
    private var lastIDs = [String]()

    init(owner: MediaServerOwner, server: UUID, memory: ServerLibraryMemory = .shared) {
        self.owner = owner
        self.server = server
        self.memory = memory
    }

    deinit { request?.cancel() }

    var current: Bool { ServerLibraryChoice.current(owner, server) }
    var page: ServerLibrary.Page? {
        guard current, !watchAccess || owner == MediaServerOwner.watchOwner else { return nil }
        return result
    }

    var position: ServerLibraryMemory.Position { memory.position(owner, server, kind: query.kind) }

    func remember(_ id: String) {
        guard page?.rows.contains(where: { $0.id == id }) == true else { return }
        memory.remember(id, owner: owner, server: server, query: query)
    }

    func cancel() {
        serial = UUID()
        request?.cancel()
        request = nil
        loading = false
    }

    func close() {
        cancel()
        result = nil
        failure = nil
        query = .init()
        watchAccess = false
        searchID = nil
        previous.removeAll()
        lastIDs.removeAll()
    }

    func open(_ selection: ServerLibrary.Kind? = nil) {
        let kind = selection ?? memory.lastKind(owner, server)
        let saved = memory.position(owner, server, kind: kind)
        load(.init(kind: kind, offset: saved.offset))
    }

    var previousOffset: Int { previous.last ?? max(0, query.offset - ServerLibrary.limit) }

    func load(_ next: ServerLibrary.Query) {
        cancel()
        if query.kind != next.kind || query.search != next.search || query.order != next.order {
            searchID = next.search.isEmpty ? nil : UUID()
            previous.removeAll()
            lastIDs.removeAll()
        } else if next.offset != query.offset {
            if next.offset == page?.next {
                previous.append(query.offset)
                lastIDs = page?.rows.map(\.id) ?? []
            } else {
                if previous.last == next.offset { previous.removeLast() } else { previous.removeAll() }
                lastIDs.removeAll()
            }
        }
        query = next
        result = nil
        failure = nil
        guard current, let record = MediaServerStore.shared.servers.first(where: { $0.id == server }),
              let base = record.urls.first.flatMap(MediaServerResolve.normalizedBase),
              let token = MediaServerStore.shared.token(for: server), !token.isEmpty else {
            failure = .reconnect
            return
        }
        loading = true
        watchAccess = owner == MediaServerOwner.watchOwner
        let attempt = serial
        request = Task { [weak self, owner, server, watchAccess] in
            defer {
                if self?.serial == attempt {
                    self?.loading = false
                    self?.request = nil
                }
            }
            do {
                let page = try await Self.fetch(base: base, token: token, kind: record.kind, user: record.userId,
                                                machine: record.machineId, query: next, owner: owner, server: server, watchAccess: watchAccess)
                guard !Task.isCancelled, let self, serial == attempt, current,
                      !watchAccess || MediaServerOwner.watchOwner == owner else { return }
                guard lastIDs.isEmpty || page.rows.map(\.id) != lastIDs else { throw ServerLibrary.Failure.invalidPage }
                result = page
                memory.accept(page, owner: owner, server: server, query: next, search: searchID)
            } catch {
                guard !Task.isCancelled, let self, serial == attempt, current else { return }
                let state = error as? MediaServerCatalogsModel.State ?? .unavailable
                failure = state
                if state == .reconnect || state == .denied {
                    memory.withdraw(owner, server)
                    if state == .reconnect { owner.expired(server) }
                }
            }
        }
    }

    private nonisolated static func fetch(base: String, token: String, kind: MediaServerKind, user: String,
                                          machine: String?, query: ServerLibrary.Query, owner: MediaServerOwner, server: UUID,
                                          watchAccess: Bool) async throws -> ServerLibrary.Page {
        guard (0...Int(Int32.max) - ServerLibrary.limit).contains(query.offset), query.search.utf8.count <= 384,
              query.search.rangeOfCharacter(from: .controlCharacters) == nil, !query.search.contains(token),
              token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ServerLibrary.Failure.invalidPage }
        let search = query.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let plex = kind == .plex
        let path = plex ? (search.isEmpty ? "/library/all" : "/search") : "/Items"
        guard var location = URLComponents(string: base + path) else { throw ServerLibrary.Failure.invalidPage }
        let movie = query.kind == .movie
        var fields: [URLQueryItem]
        if plex {
            fields = [.init(name: "includeGuids", value: "1"), .init(name: "type", value: movie ? "1" : "2")]
            if !search.isEmpty {
                fields.append(.init(name: "query", value: search))
            } else {
                let sort = switch query.order {
                case .title: "titleSort:asc"
                case .added: "addedAt:desc"
                case .released: "originallyAvailableAt:desc"
                }
                fields.append(.init(name: "sort", value: sort))
            }
        } else {
            guard MediaServerResolve.validID(user) else { throw ServerLibrary.Failure.invalidPage }
            let sort = switch query.order {
            case .title: "SortName"
            case .added: "DateCreated"
            case .released: "PremiereDate"
            }
            fields = [
                .init(name: "UserId", value: user),
                .init(name: "Recursive", value: "true"),
                .init(name: "IncludeItemTypes", value: movie ? "Movie" : "Series"),
                .init(name: "Fields", value: kind == .jellyfin ? "ProviderIds,Genres,DateCreated,PlayAccess" : "ProviderIds,Genres,DateCreated"),
                .init(name: "SortBy", value: sort),
                .init(name: "SortOrder", value: query.order == .title ? "Ascending" : "Descending"),
                .init(name: "EnableUserData", value: String(watchAccess)),
                .init(name: "EnableImages", value: "false"),
                .init(name: "EnableTotalRecordCount", value: "true"),
                .init(name: "StartIndex", value: String(query.offset)),
                .init(name: "Limit", value: String(ServerLibrary.limit))
            ]
            if !search.isEmpty { fields.append(.init(name: "SearchTerm", value: search)) }
        }
        location.queryItems = fields
        location.percentEncodedQuery = location.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = location.url else { throw ServerLibrary.Failure.invalidPage }
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        switch kind {
        case .plex:
            req.setValue(token, forHTTPHeaderField: "X-Plex-Token")
            req.setValue("VortX", forHTTPHeaderField: "X-Plex-Product")
            req.setValue(MediaServerStore.plexClientIdentifier, forHTTPHeaderField: "X-Plex-Client-Identifier")
            req.setValue(String(query.offset), forHTTPHeaderField: "X-Plex-Container-Start")
            req.setValue(String(ServerLibrary.limit), forHTTPHeaderField: "X-Plex-Container-Size")
        case .jellyfin:
            guard let header = MediaServerAuth.jellyfinHeader(token: token) else { throw MediaServerCatalogsModel.State.reconnect }
            req.setValue(header, forHTTPHeaderField: "Authorization")
        case .emby:
            req.setValue(token, forHTTPHeaderField: "X-Emby-Token")
        }
        guard !Task.isCancelled, await ServerLibraryChoice.current(owner, server) else { throw CancellationError() }
        let data = try await MediaServerCatalogsModel.fetch(req)
        guard !Task.isCancelled, await ServerLibraryChoice.current(owner, server) else { throw CancellationError() }
        return try ServerLibrary.decode(data, plex: plex, query: query, watchAccess: watchAccess,
                                        token: token, user: user, machine: machine)
    }
}

struct ServerLibraryChoice: Identifiable, Hashable {
    let owner: MediaServerOwner
    let id: UUID
    let name: String

    @MainActor static func current(_ owner: MediaServerOwner, _ server: UUID) -> Bool {
        owner.allows(server) && MediaServerStore.shared.servers.lazy.filter { $0.id == server }.prefix(2).count == 1
    }

    @MainActor func known(in memory: ServerLibraryMemory) -> Set<ServerLibrary.Credit> {
        memory.credits(owner, id)
    }

    @MainActor static func options() -> [Self] {
        guard let owner = MediaServerOwner.current else { return [] }
        let store = MediaServerStore.shared
        let entries: [(UUID, String)] = store.servers.compactMap { server in
            guard current(owner, server.id), let token = store.token(for: server.id), !token.isEmpty else { return nil }
            let label = ServerLibrary.label(server.name, token: token) ?? server.kind.rawValue.capitalized
            return (server.id, label)
        }
        return entries.map { id, name in
            let siblings = entries.filter { $0.1 == name }.map(\.0).sorted { $0.uuidString < $1.uuidString }
            let suffix = siblings.count > 1 ? " \((siblings.firstIndex(of: id) ?? 0) + 1)" : ""
            return Self(owner: owner, id: id, name: name + suffix)
        }
    }
}


struct ServerLibraryRole: Equatable {
    let server: ServerLibraryChoice
    let credit: ServerLibrary.Credit

    @MainActor func current(in memory: ServerLibraryMemory) -> Bool {
        server.known(in: memory).contains(credit)
    }
}

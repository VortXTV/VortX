import Combine
import Foundation

/// A single Login Flow v2 approval. No shared cookie jar, saved share, background
/// retry or generic playback grant. The only URL displayed as a QR is the login.
@MainActor
final class NextcloudTVSession: ObservableObject {
    struct Listing {
        let id = UUID()
        let entries: [NetworkShareEntry]
        let choosing: Bool
        let canGoUp: Bool
        let title: String
    }

    enum Phase {
        case entry, working, scan(String), approved, listing(Listing), failed, expired, retired
    }

    enum Action { case open(NetworkShareEntry), up, refresh, choose }

    struct Reply: Sendable {
        let url: URL
        let status: Int
        let data: Data
    }

    typealias Send = @Sendable (URLRequest, Int) async throws -> Reply
    private struct Challenge: Decodable {
        struct Poll: Decodable { let token: String; let endpoint: String }
        let login: String
        let poll: Poll
    }
    private struct Grant: Decodable { let server: String; let loginName: String; let appPassword: String }
    private struct Identity: Decodable {
        struct OCS: Decodable {
            struct Meta: Decodable { let status: String; let statuscode: Int }
            struct User: Decodable { let id: String }
            let meta: Meta
            let data: User
        }
        let ocs: OCS
    }
    // Denials can be HTTP 200 with an OCS error and an empty array instead of user data.
    private struct Status: Decodable {
        struct OCS: Decodable { let meta: Identity.OCS.Meta }
        let ocs: OCS
    }
    private enum Failure: Error { case refused, expired }

    enum Notice { case storage, saved, forgotten, revoked, unconfirmed }
    @Published private(set) var phase: Phase = .entry
    @Published private(set) var notice: Notice?
    @Published private var savedID: UUID?
    private let access: NextcloudTVAccess?
    private var grant: NextcloudTVAccess.Item?
    private var approval: NextcloudTVAccess.Vacancy?
    var remembered: Bool { savedID != nil }
    var canRemember: Bool { access != nil && grant != nil && !remembered && operation == nil }
    var canRevoke: Bool { access != nil && (remembered || grant != nil) && operation == nil }

    private let admitted: () -> Bool
    private let send: Send
    private let now: () -> ContinuousClock.Instant
    private let pause: @MainActor () async throws -> Void
    private var deadline: ContinuousClock.Instant?
    @Published private var operation: Task<Void, Never>?
    private var generation = UUID()
    private var root: URL?
    private var trail: [URL] = []
    private var choosing = true
    private var remaining = 0

    init(admitted: @escaping () -> Bool, access: NextcloudTVAccess? = nil,
         send: @escaping Send = { try await NextcloudTVWire.send($0, limit: $1) },
         now: @escaping () -> ContinuousClock.Instant = { .now },
         pause: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }) {
        self.admitted = admitted
        self.send = send
        self.now = now
        self.pause = pause
        self.access = access
        guard admitted() else { phase = .retired; return }
        do { savedID = try access?.saved()?.id }
        catch { notice = .storage }
    }

    /// Require an unambiguous HTTPS instance, not a login, DAV or redirected address.
    nonisolated static func instance(_ address: String) -> String? {
        let raw = address.hasSuffix("/") ? String(address.dropLast()) : address
        guard raw.utf8.count <= 512, raw.hasPrefix("https://"),
              let parts = URLComponents(string: raw), let host = parts.host,
              host.utf8.count <= 253, parts.port.map({ (1...65535).contains($0) }) ?? true,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  (1...63).contains($0.count) && !$0.hasPrefix("-") && !$0.hasSuffix("-")
                      && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }) else { return nil }
        let port = parts.port.map { ":\($0)" } ?? ""
        let path = parts.percentEncodedPath
        guard raw == "https://\(host)\(port)\(path)",
              path.isEmpty || path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
                      && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-._~".contains($0)) }
              }) else { return nil }
        return "https://\(host.lowercased())\(port)\(path)"
    }

    func retire() {
        clear(.retired)
        savedID = nil
        notice = nil
    }

    /// Saving requires a *second*, explicit TV action after the provider has proved the UID.
    @discardableResult
    func remember() -> Bool {
        checkLifetime()
        guard canRemember, let access, let grant else { return false }
        do {
            try access.change(nil, to: grant, approval: approval)
            approval = nil
            savedID = grant.id
            notice = .saved
            return true
        } catch {
            notice = .storage
            return false
        }
    }

    private func recalled() throws -> NextcloudTVAccess.Item {
        guard let savedID, let item = try access?.saved(), item.id == savedID else {
            throw NextcloudTVAccess.Failure.unavailable
        }
        return item
    }

    @discardableResult
    func reconnect() -> Task<Void, Never>? {
        switch phase {
        case .entry, .failed, .expired: break
        default: return nil
        }
        guard admitted() else { retire(); return nil }
        guard remembered else { return nil }
        do {
            let item = try recalled()
            guard Self.segment(item.uid) else { throw Failure.refused }
            notice = nil
            deadline = now().advanced(by: .seconds(20))
            return run { [self] id in
                try await identify(server: item.server, login: item.loginName, password: item.appPassword,
                                   expected: item, id: id)
            }
        } catch {
            notice = .storage
            return nil
        }
    }

    private func removeSaved() throws {
        guard admitted(), let savedID, let access else { throw NextcloudTVAccess.Failure.unavailable }
        try access.change(savedID, to: nil)
        self.savedID = nil
    }

    @discardableResult
    func forget() -> Bool {
        guard admitted() else { retire(); return false }
        guard remembered else { return false }
        clear(.entry)
        do {
            try removeSaved()
            notice = .forgotten
            return true
        } catch {
            notice = .storage
            return false
        }
    }

    /// Remove local authority first. A failed or interrupted server response never restores
    /// a credential and never reports success. No automatic DELETE on close, expiry or sign-out.
    @discardableResult
    func revoke() -> Task<Void, Never>? {
        checkLifetime()
        guard canRevoke, let access else { return nil }
        do {
            let item = try remembered ? recalled() : grant
            guard let item, let auth = Self.authorization(item.server, item.loginName, item.appPassword),
                  let endpoint = URL(string: item.server + "/ocs/v2.php/core/apppassword") else { throw Failure.refused }
            let vacant: NextcloudTVAccess.Vacancy
            if remembered {
                try removeSaved()
                vacant = try access.vacancy()
            } else {
                guard let approval, try access.vacancy() == approval else { throw NextcloudTVAccess.Failure.unavailable }
                vacant = approval
            }
            clear(.entry)
            deadline = now().advanced(by: .seconds(20))
            notice = .unconfirmed
            return run { [self] id in
                let confirmed = try await access.revoke(vacant) {
                    let reply = try await request(endpoint, method: "DELETE", id: id, login: auth)
                    let meta = try? JSONDecoder().decode(Status.self, from: reply.data).ocs.meta
                    return reply.status == 200 && meta?.status == "ok" && meta?.statuscode == 200
                }
                try check(id)
                clear(.entry)
                if confirmed { notice = .revoked }
            }
        } catch {
            clear(.failed)
            notice = .storage
            return nil
        }
    }

    func checkLifetime() {
        guard admitted() else { retire(); return }
        if let deadline, now() >= deadline { clear(.expired) }
    }

    private func clear(_ next: Phase) {
        generation = UUID()
        operation?.cancel()
        operation = nil
        deadline = nil
        grant = nil
        approval = nil
        root = nil
        trail = []
        choosing = true
        remaining = 0
        phase = next
    }

    private func check(_ id: UUID) throws {
        guard generation == id, !Task.isCancelled, admitted() else { throw Failure.refused }
        guard let deadline, now() < deadline else { throw Failure.expired }
        if remembered { _ = try recalled() }
        if let approval, try access?.vacancy() != approval { throw NextcloudTVAccess.Failure.unavailable }
    }

    private func run(_ work: @escaping @MainActor (UUID) async throws -> Void) -> Task<Void, Never> {
        let id = UUID()
        generation = id
        phase = .working
        let task = Task { @MainActor [self] in
            do {
                try check(id)
                try await work(id)
                if generation == id { operation = nil }
            } catch {
                guard generation == id else { return }
                if !admitted() { retire() }
                else if case Failure.expired = error { clear(.expired) }
                else {
                    if error is NextcloudTVAccess.Failure { notice = .storage }
                    clear(.failed)
                }
            }
        }
        operation = task
        return task
    }

    @discardableResult
    func connect(_ address: String) -> Task<Void, Never>? {
        switch phase {
        case .entry, .failed, .expired: break
        default: return nil
        }
        guard admitted() else { retire(); return nil }
        guard !remembered else { return nil }
        notice = nil
        guard let base = Self.instance(address) else { clear(.failed); return nil }
        do { approval = try access?.vacancy() }
        catch { notice = .storage; return nil }
        deadline = now().advanced(by: .seconds(300))
        return run { [self] id in try await approve(base, id: id) }
    }

    private func request(_ url: URL, method: String, id: UUID, body: Data? = nil,
                         login: String? = nil) async throws -> Reply {
        let dav = method == "PROPFIND"
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpShouldHandleCookies = false
        request.httpMethod = method
        request.httpBody = body
        request.setValue("VortX for Apple TV", forHTTPHeaderField: "User-Agent")
        request.setValue(dav ? "application/xml" : "application/json", forHTTPHeaderField: "Accept")
        request.setValue(login, forHTTPHeaderField: "Authorization")
        if dav {
            request.setValue("1", forHTTPHeaderField: "Depth")
            request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        } else if method == "GET" || method == "DELETE" {
            request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        } else {
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        let limit = dav ? 1_048_576 : 32_768
        try check(id)
        let response = try await send(request, limit)
        try check(id)
        guard response.url.absoluteString == url.absoluteString, response.data.count <= limit else { throw Failure.refused }
        let nested = method == "GET" ? try? JSONDecoder().decode(Status.self, from: response.data).ocs.meta.statuscode : nil
        if remembered, login != nil, response.status == 401 || response.status == 403 || nested == 401 || nested == 403 {
            try removeSaved()
            notice = .forgotten
            throw Failure.refused
        }
        return response
    }

    private func approve(_ base: String, id: UUID) async throws {
        guard let start = URL(string: base + "/index.php/login/v2") else { throw Failure.refused }
        let initial = try await request(start, method: "POST", id: id)
        guard initial.status == 200 else { throw Failure.refused }
        let challenge = try JSONDecoder().decode(Challenge.self, from: initial.data)
        let routes = [base + "/login/v2/", base + "/index.php/login/v2/"]
        func isToken(_ value: String) -> Bool {
            (32...512).contains(value.utf8.count)
                && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
        let token = challenge.poll.token
        guard isToken(token), !challenge.login.contains(token),
              routes.contains(where: { challenge.poll.endpoint == $0 + "poll" }),
              routes.contains(where: { route in
                  let prefix = route + "flow/"
                  return challenge.login.hasPrefix(prefix) && isToken(String(challenge.login.dropFirst(prefix.count)))
              }), let poll = URL(string: challenge.poll.endpoint) else { throw Failure.refused }
        phase = .scan(challenge.login)
        for attempt in 0..<300 {
            if attempt > 0 {
                try check(id)
                try await pause()
                try check(id)
            }
            let response = try await request(poll, method: "POST", id: id, body: Data("token=\(token)".utf8))
            if response.status == 404 { continue }
            guard response.status == 200 else { throw Failure.refused }
            phase = .working
            let grant = try JSONDecoder().decode(Grant.self, from: response.data)
            guard Self.instance(grant.server) == base else { throw Failure.refused }
            try await identify(server: base, login: grant.loginName, password: grant.appPassword, expected: nil, id: id)
            return
        }
        throw Failure.expired
    }

    private static func authorization(_ base: String, _ login: String, _ password: String) -> String? {
        guard instance(base) == base, !login.contains(":"),
              [login, password].allSatisfy({
                  (1...1024).contains($0.utf8.count) && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      && $0.rangeOfCharacter(from: .controlCharacters) == nil
              }) else { return nil }
        return NetworkSharePolicy.authorization(username: login, password: password)
    }

    private func identify(server: String, login: String, password: String, expected: NextcloudTVAccess.Item?,
                          id: UUID) async throws {
        guard let auth = Self.authorization(server, login, password),
              let me = URL(string: server + "/ocs/v1.php/cloud/user") else { throw Failure.refused }
        // Login can be an email address. The DAV home belongs to the actual account UID.
        let user = try await request(me, method: "GET", id: id, login: auth)
        guard user.status == 200 else { throw Failure.refused }
        let account = try JSONDecoder().decode(Identity.self, from: user.data).ocs
        let uid = account.data.id
        guard account.meta.status == "ok", account.meta.statuscode == 100, Self.segment(uid),
              !uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let dav = URL(string: server + "/remote.php/dav/files/") else { throw Failure.refused }
        try check(id)
        if let expected, !uid.utf8.elementsEqual(expected.uid.utf8) {
            try removeSaved()
            notice = .forgotten
            throw Failure.refused
        }
        root = dav.appendingPathComponent(uid, isDirectory: true)
        grant = expected ?? .init(id: UUID(), server: server, loginName: login, appPassword: password, uid: uid)
        deadline = now().advanced(by: .seconds(900))
        remaining = 200
        phase = .approved
    }

    private static func segment(_ text: String) -> Bool {
        (1...255).contains(text.utf8.count) && text != "." && text != ".."
            && text.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\%?#;"))) == nil
    }

    @discardableResult
    func chooseFolder() -> Task<Void, Never>? {
        guard case .approved = phase, let root else { return nil }
        return list([root])
    }

    @discardableResult
    func browse(_ action: Action, listing: UUID) -> Task<Void, Never>? {
        guard case .listing(let current) = phase, listing == current.id, let directory = trail.last else { return nil }
        switch action {
        case .open(let entry):
            guard entry.isFolder, current.entries.contains(entry), trail.count < 24 else { return nil }
            return list(trail + [entry.url])
        case .up:
            guard trail.count > 1 else { return nil }
            return list(Array(trail.dropLast()))
        case .refresh:
            return list(trail)
        case .choose:
            guard choosing else { return nil }
            choosing = false
            root = directory
            return list([directory])
        }
    }

    private func list(_ path: [URL]) -> Task<Void, Never> {
        run { [self] id in
            guard let root, let directory = path.last, let grant, remaining > 0,
                  let authorization = Self.authorization(grant.server, grant.loginName, grant.appPassword),
                  directory.absoluteString.hasPrefix(root.absoluteString) else { throw Failure.refused }
            remaining -= 1
            let reply = try await request(directory, method: "PROPFIND", id: id,
                                          body: NetworkSharePolicy.propfindBody, login: authorization)
            guard reply.status == 207,
                  let rows = NetworkSharePolicy.parseWebDAV(reply.data, directory: directory, root: root),
                  rows.count <= 1000 else { throw Failure.refused }
            var seen = Set<String>()
            let valid = rows.filter { row in
                guard let parts = URLComponents(url: row.url, resolvingAgainstBaseURL: false),
                      parts.query == nil, parts.fragment == nil, row.url.absoluteString.utf8.count <= 4096,
                      row.url.absoluteString.hasPrefix(directory.absoluteString),
                      row.name.utf8.count <= 512 else { return false }
                var child = String(row.url.absoluteString.dropFirst(directory.absoluteString.count))
                if row.isFolder && child.hasSuffix("/") { child.removeLast() }
                guard let name = child.removingPercentEncoding, Self.segment(name) else { return false }
                return seen.insert(row.id).inserted
            }
            let entries = NetworkSharePolicy.visible(valid, matchingSubtitles: false)
            try check(id)
            trail = path
            phase = .listing(.init(entries: entries, choosing: choosing, canGoUp: path.count > 1,
                                   title: path.count == 1 ? (choosing ? "My files" : "Selected folder") : directory.lastPathComponent))
        }
    }
}

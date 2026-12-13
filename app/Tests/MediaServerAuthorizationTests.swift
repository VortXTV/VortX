// Build with -D MEDIA_SERVER_FIXTURES. Real server clients, owner checks, catalogue,
// linked-file registration, pinned request bytes and response forwarding. No sockets,
// credentials, defaults, DNS, engine, listeners or accounts are used by this test.
import SwiftUI

@MainActor final class CoreBridge: ObservableObject {
    static let shared = CoreBridge()
    var generation = UUID()
}

@MainActor final class ProfileStore: ObservableObject {
    static let shared = ProfileStore()
    struct Profile {
        var id = UUID()
        var isOwner = true
        var isKids = false
        var usesOwnAccount = false
    }
    var active: Profile? = Profile()
    var needsPicker = false
    var pinChallenge: UUID?
    func pickerPresentation() -> ProfileStore { self }
    static func activeIsKids() -> Bool { false }
}

enum PlaybackMutationTarget: Hashable, Sendable {
    struct Binding: Hashable { let profileID: UUID; let epoch: UUID }
    case native(Binding?)
    @MainActor static func capture(core: CoreBridge) -> Self {
        .native(ProfileStore.shared.active.map { Binding(profileID: $0.id, epoch: core.generation) })
    }
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { self == Self.capture(core: core) }
}

struct MediaServerRecord: Identifiable, Equatable {
    var id = UUID()
    var name: String
    var kind: MediaServerKind
    var urls: [String]
    var userId: String
    var machineId: String?
    var needsReauth = false
}

@MainActor final class MediaServerStore: ObservableObject {
    static let shared = MediaServerStore()
    nonisolated static let deviceId = "fixture-device"
    nonisolated static let plexClientIdentifier = "fixture-client"
    var syncLogins = false
    var grantRevision = UUID()
    var isCurrent = true
    var servers: [MediaServerRecord] = []
    var key: String?
    func token(for id: UUID) -> String? { key }
    func configs() -> [MediaServerConfig] {
        servers.compactMap { r in
            guard !r.needsReauth, let key else { return nil }
            return MediaServerConfig(kind: r.kind, baseURL: r.urls[0], apiKey: key, userId: r.userId,
                                     id: r.id, displayName: r.name)
        }
    }
    @discardableResult func add(_ record: MediaServerRecord, token: String, plexAccountToken: String? = nil) -> Bool {
        servers = [record]; key = token
        grantRevision = UUID()
        MediaServerCoordinator.shared.reload(configs: configs())
        return true
    }
    func remove(id: UUID) { servers = []; grantRevision = UUID() }
    func markNeedsReauth(id: UUID) {
        guard let index = servers.firstIndex(where: { $0.id == id }) else { return }
        servers[index].needsReauth = true
        MediaServerCoordinator.shared.reload(configs: configs())
    }
}

struct MetaPreview: Equatable, Sendable { let id: String; let type: String }
enum CinemetaPreviewResolver {
    static func preview(imdb: String, type: String, fallbackTitle: String) async -> MetaPreview? {
        MetaPreview(id: imdb, type: type)
    }
}
enum DiagnosticsLog { static func log(_ category: String, _ message: String) { fatalError("unexpected log") } }
struct CoreStream {
    let isCommunityJavaScriptProvider: Bool
    let requestHeaders: [String: String]?
    let vortxProvider: String?
}

// Only the app's theme and optional QR decoration are replaced for the Settings typecheck.
enum Theme {
    enum Palette {
        static let accent = Color.blue, textSecondary = Color.gray, textPrimary = Color.primary
        static let textTertiary = Color.gray, danger = Color.red, canvas = Color.black
    }
    enum Space { static let lg: CGFloat = 20, md: CGFloat = 14, sm: CGFloat = 10, xs: CGFloat = 4, xl: CGFloat = 24, screenInset: CGFloat = 20 }
    enum Typography { static let label = Font.body, body = Font.body, cardTitle = Font.title }
}
enum QRCodeImage { static func make(_ value: String) -> CGImage? { nil } }
struct ChipButtonStyle: ButtonStyle {
    var selected: Bool
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
typealias PrimaryActionStyle = PlainButtonStyle
extension View {
    func onValueChange<T: Equatable>(of value: T, perform: @escaping (T) -> Void) -> some View { self }
    func screenTitleStyle() -> some View { self }
    func vortxSettingsCard() -> some View { self }
}

final class ServerFixture: URLProtocol, @unchecked Sendable {
    static let token = "synthetic-secret-token"
    static let lock = NSLock()
    struct State {
        var status = 200
        var payload: String?
        var requests = [URLRequest]()
        var wire = [String]()
        var hold = false
        var held: ServerFixture?
        var revokeOnChunk = false
        var approved: Bool?
        var networkError = false
    }
    nonisolated(unsafe) private static var state = State()
    static func edit<T>(_ body: (inout State) -> T) -> T { lock.withLock { body(&state) } }
    static func reset() { edit { $0 = State() } }
    static func addresses(_ host: String) throws -> [NumericAddress] {
        switch host {
        case "media.fixture.invalid": return [NumericAddress.parse("192.168.1.23")!]
        case "mixed.fixture.invalid": return [NumericAddress.parse("10.0.0.1")!, NumericAddress.parse("8.8.8.8")!]
        default: return [NumericAddress.parse("127.0.0.1")!]
        }
    }
    static func stream(_ req: PinnedHTTPClient.Request, wire: Data,
                       onHead: @escaping @Sendable (PinnedHTTPClient.ResponseHead) async throws -> Void,
                       onBody: @escaping @Sendable (Data) async throws -> Void) async throws {
        let snap = edit { $0.wire.append(String(decoding: wire, as: UTF8.self)); return $0 }
        let seek = req.headers["Range"] == "bytes=2-4"
        let status = snap.status == 200 && seek ? 206 : snap.status
        var headers = ["content-type": "video/mp4", "location": "https://other.fixture.invalid/",
                       "set-cookie": token, "etag": token, "content-length": seek ? "3" : "6"]
        if seek { headers["content-range"] = "bytes 2-4/6" }
        try await onHead(.init(statusCode: status, headers: headers))
        if snap.revokeOnChunk { await MainActor.run { CoreBridge.shared.generation = UUID() } }
        try await onBody(Data((seek ? "cde" : "abcdef").utf8))
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let snap = Self.edit { state in
            state.requests.append(request)
            if state.hold { state.held = self }
            return state
        }
        guard !snap.hold else { return }
        if snap.networkError { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        respond(snap)
    }
    override func stopLoading() {}
    func respond(_ snap: State) {
        let url = request.url!
        let item = #"{"Id":"item1","Name":"Fixture","Type":"Movie","ProviderIds":{"Imdb":"tt1234567"},"MediaSources":[{"Id":"file1","Container":"mp4","Path":"fixture.mp4"}]}"#
        let body: String
        switch url.lastPathComponent {
        case "AuthenticateByName", "AuthenticateWithQuickConnect": body = #"{"AccessToken":"synthetic-secret-token","User":{"Id":"user1"}}"#
        case "Public": body = #"{"ServerName":"Fixture"}"#
        case "Enabled": body = "true"
        case "Initiate": body = #"{"Secret":"pairing-secret","Code":"123456"}"#
        case "Connect": body = snap.approved.map { #"{"Authenticated":\#($0)}"# } ?? "{}"
        case "Latest": body = url.query?.contains("IncludeItemTypes=Series") == true ? "[]" : "[\(item)]"
        case "recentlyAdded": body = #"{"MediaContainer":{"Metadata":[]}}"#
        case "Items": body = #"{"Items":[\#(item)]}"#
        default: body = "{}"
        }
        let code = url.path.contains("/expired/") ? 401 : url.path.contains("/denied/") ? 403 : snap.status
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((snap.payload ?? body).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main @MainActor enum MediaServerAuthorizationTests {
    static let base = "https://media.fixture.invalid/home"
    static let store = MediaServerStore.shared
    static let token = ServerFixture.token
    static var checks = 0
    static var pending = 0

    static func check(_ condition: Bool, _ name: String) {
        guard condition else { fatalError("FAIL \(name)") }
        checks += 1
        print("PASS \(name)")
    }

    static func wait(_ ready: @MainActor () -> Bool) async throws {
        for _ in 0..<500 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw URLError(.timedOut)
    }

    static func single(_ req: URLRequest, token expected: Bool = true) -> Bool {
        guard let entry = req.value(forHTTPHeaderField: "Authorization"),
              entry.hasPrefix("MediaBrowser "), entry.contains("DeviceId=\"fixture-device\""),
              req.value(forHTTPHeaderField: "X-Emby-Token") == nil,
              req.value(forHTTPHeaderField: "X-Emby-Authorization") == nil,
              req.url?.absoluteString.contains(token) == false else { return false }
        return entry.components(separatedBy: token).count == (expected ? 2 : 1)
    }

    static func link() async throws {
        ServerFixture.reset()
        check(MediaServerAuth.jellyfinHeader(token: "value\", Token=\"other") == nil &&
              MediaServerAuth.jellyfinHeader(token: "a\r\nb") == nil, "reject forged token fields")
        check(MediaServerAuth.safeLabel("ApiKey=hidden", token: token) == nil &&
              MediaServerAuth.safeLabel("Film \(token)", token: token) == nil &&
              MediaServerAuth.safeLabel("api_key=hidden", token: token) == nil, "redact both spellings and token echoes")
        check([base+"?api_key=x", base+"#ApiKey=x", "https://user@media.fixture.invalid"].allSatisfy {
            MediaServerResolve.normalizedBase($0) == nil
        }, "reject credential-bearing roots")
        let result = try await MediaServerAuth.jellyfinAuthByPassword(base: base, username: "viewer", password: "fixture")
        check(result.userId == "user1" && result.accessToken == token &&
              ServerFixture.edit { single($0.requests[0], token: false) }, "Jellyfin sign-in has one client identity")
        ServerFixture.reset()
        _ = try await MediaServerAuth.embyAuthByPassword(base: base, username: "viewer", password: "fixture")
        check(ServerFixture.edit { $0.requests[0].value(forHTTPHeaderField: "X-Emby-Authorization") != nil &&
            $0.requests[0].value(forHTTPHeaderField: "Authorization") == nil }, "Emby sign-in retains its own header")
        ServerFixture.reset()
        let pair = try await MediaServerAuth.jellyfinInitiateQuickConnect(base: base)
        ServerFixture.edit { $0.approved = false }
        _ = try await MediaServerAuth.jellyfinAwaitQuickConnect(base: base, secret: pair.secret, interval: 1) {
            pending += 1
            ServerFixture.edit { $0.approved = true }
        }
        check(pending == 1 && ServerFixture.edit { $0.requests.dropLast().allSatisfy { single($0, token: false) } },
              "only an explicit pending Quick Connect response shows approval status")
        for status in [403, 200] {
            ServerFixture.reset()
            ServerFixture.edit { $0.status = status }
            do {
                _ = try await MediaServerAuth.jellyfinAwaitQuickConnect(base: base, secret: pair.secret) { pending += 1 }
                check(false, "malformed or denied link authenticated")
            } catch let error as MediaServerAuthError {
                check(error == (status == 403 ? .http(403) : .decode) && pending == 1 &&
                      ServerFixture.edit { $0.requests.count == 1 }, "no pending state or retry after denial or malformed response")
            }
        }
        let destination = URLRequest(url: URL(string: "https://other.fixture.invalid/")!)
        let response = HTTPURLResponse(url: URL(string: base)!, statusCode: 307, httpVersion: nil, headerFields: nil)!
        let task = MediaServerAuth.client.dataTask(with: destination)
        defer { task.cancel() }
        let refused = await withCheckedContinuation { continuation in
            MediaServerAuth.NoRedirect().urlSession(MediaServerAuth.client, task: task,
                willPerformHTTPRedirection: response, newRequest: destination) {
                    continuation.resume(returning: $0 == nil)
                }
        }
        check(refused && MediaServerAuth.client.delegate is MediaServerAuth.NoRedirect, "credentials never follow a redirect")
    }

    static func catalogue(_ record: MediaServerRecord) async throws {
        let profiles = ProfileStore.shared
        check(MediaServerOwner.current != nil, "settled owner allowed")
        profiles.active?.isOwner = false
        check(MediaServerOwner.current != nil, "shared adult profile keeps main account grants")
        profiles.active?.usesOwnAccount = true
        check(MediaServerOwner.current == nil, "independent account cannot borrow the main account grant")
        profiles.active?.isOwner = true
        check(MediaServerOwner.current != nil, "canonical owner takes precedence over an old independent flag")
        let model = MediaServerCatalogsModel()
        profiles.active?.isKids = true
        ServerFixture.reset()
        model.refresh()
        check(MediaServerOwner.current == nil && ServerFixture.edit { $0.requests.isEmpty }, "no requests for Kids")
        profiles.active?.isKids = false
        profiles.pinChallenge = UUID()
        check(MediaServerOwner.current == nil, "pending PIN blocks access")
        profiles.pinChallenge = nil
        store.add(record, token: token)
        model.refresh()
        try await wait { model.rails.count == 1 }
        check(model.rails[0].items.map(\.id) == ["tt1234567"] &&
              ServerFixture.edit { $0.requests.count == 2 && $0.requests.allSatisfy { single($0) } },
              "only returned catalogue IDs with one current carrier each")
        CoreBridge.shared.generation = UUID()
        check(model.rails.isEmpty, "previous owner hidden immediately without a refresh")
        ServerFixture.reset()
        ServerFixture.edit { $0.hold = true }
        model.refresh()
        try await wait { ServerFixture.edit { $0.held != nil } }
        let held = ServerFixture.edit { $0 }
        CoreBridge.shared.generation = UUID()
        ServerFixture.reset()
        ServerFixture.edit { $0.status = 403 }
        model.refresh()
        try await wait { model.notices.first?.state == .denied }
        held.held?.respond(held)
        try await Task.sleep(for: .milliseconds(20))
        check(model.rails.isEmpty && model.notices.first?.state == .denied && !store.servers[0].needsReauth,
              "late old response cannot overwrite a successor denial or require login")
        for (status, payload, state) in [(200, "[]", MediaServerCatalogsModel.State.empty),
                                           (200, "{}", .unavailable), (502, "[]", .unavailable),
                                           (401, "[]", .reconnect)] {
            ServerFixture.reset()
            ServerFixture.edit { $0.status = status; $0.payload = payload }
            store.add(record, token: token)
            model.refresh()
            try await wait { model.notices.first?.state == state }
            check(model.rails.isEmpty && store.servers[0].needsReauth == (status == 401), "catalogue state \(state) clears stale rows")
        }
        check(ServerFixture.edit { $0.requests.count == 1 } && store.configs().isEmpty, "no expired credential retry")
        for kind in [MediaServerKind.plex, .emby] {
            var other = record
            other.kind = kind
            ServerFixture.reset()
            if kind == .emby { ServerFixture.edit { $0.payload = "[]" } }
            store.add(other, token: token)
            model.refresh()
            try await wait { model.notices.first?.state == .empty }
            check(ServerFixture.edit {
                kind == .plex ? $0.requests[0].url?.query?.contains("X-Plex-Token=") == true :
                    $0.requests[0].value(forHTTPHeaderField: "X-Emby-Token") == token
            }, "retained \(kind) catalogue transport")
        }
    }

    static func concurrent(_ record: MediaServerRecord) async throws {
        let expired = MediaServerRecord(name: "Expired", kind: .jellyfin, urls: [base + "/expired"], userId: "stale")
        let denied = MediaServerRecord(name: "Denied", kind: .jellyfin, urls: [base + "/denied"], userId: "forbidden")
        ServerFixture.reset()
        store.add(expired, token: token)
        store.servers += [denied, record]
        let model = MediaServerCatalogsModel()
        model.refresh()
        try await wait { model.rails.count == 1 && model.notices.count == 2 }
        check(model.rails.first?.serverID == record.id && model.notices.contains { $0.state == .denied } &&
              ServerFixture.edit { $0.requests.count == 4 }, "401 plus 403 preserves a sibling catalogue with zero denied retries")
        ServerFixture.reset()
        store.add(expired, token: token)
        store.servers.append(record)
        let found = await find()
        check(found.count == 1 && found[0].serverId == record.id && store.servers[0].needsReauth &&
              ServerFixture.edit { $0.requests.count == 2 }, "one expired credential leaves a sibling detail result playable")
        ServerFixture.reset()
        store.add(record, token: token)
        ServerFixture.edit { $0.hold = true }
        let search = Task {
            await MediaServerCoordinator.shared.find(imdb: "tt1234567", season: 1, episode: 1, title: "Show", year: nil)
        }
        try await wait { ServerFixture.edit { $0.held != nil } }
        let old = ServerFixture.edit { state in state.hold = false; return state }
        CoreBridge.shared.generation = UUID()
        old.held?.respond(old)
        check(await search.value.isEmpty && ServerFixture.edit { $0.requests.count == 1 },
              "a held series lookup cannot fetch an episode after owner replacement")
    }

    actor Output {
        var data = Data()
        var head: PinnedHTTPClient.ResponseHead?
        func accept(_ value: PinnedHTTPClient.ResponseHead) { head = value }
        func append(_ value: Data) { data.append(value) }
    }

    static func find() async -> [MediaServerHit] {
        await MediaServerCoordinator.shared.find(imdb: "tt1234567", season: nil, episode: nil, title: "Fixture", year: 2026)
    }

    static func play(_ record: MediaServerRecord) async throws {
        ServerFixture.reset()
        var other = record
        other.kind = .emby
        store.add(other, token: token)
        check(await find().first?.streamURL.query?.contains("api_key=") == true, "Emby direct file retains legacy transport")
        store.add(record, token: token)
        ServerFixture.reset()
        ServerFixture.edit { $0.status = 403 }
        check(await find().isEmpty && ServerFixture.edit { $0.requests.count == 1 } && !store.servers[0].needsReauth,
              "denial does not retry a different title or account")
        ServerFixture.reset()
        let hits = await find()
        guard let hit = hits.first, let local = hit.playbackRoute,
              let file = CommunityStreamGateway.shared.linkedFileForFixture(local) else { throw URLError(.badURL) }
        check(ServerFixture.edit { $0.requests.count == 1 && single($0.requests[0]) } &&
              !hit.streamURL.absoluteString.contains(token) && !local.absoluteString.contains(token) &&
              local.host == "127.0.0.1" && local.query == nil, "detail and local ticket contain no server credential")
        let message = MediaServerResolve.playbackFailure(selected: local, active: local)
        check(message != nil && ![token, local.host!, local.lastPathComponent, "format", "codec"].contains {
            message!.lowercased().contains($0.lowercased())
        }, "an explicit server failure names no host, ticket, credential or unproven codec problem")
        check(MediaServerResolve.playbackFailure(selected: nil, active: local) == nil &&
              MediaServerResolve.playbackFailure(selected: local, active: nil) == nil &&
              MediaServerResolve.playbackFailure(selected: local, active: local.appendingPathComponent("other")) == nil,
              "unrelated same-host requests and stale selections cannot claim a server failure")
        for (method, range) in [("GET", nil), ("HEAD", nil), ("GET", "bytes=2-4")] {
            let output = Output()
            try await file.forward(method: method, range: range, live: { true },
                onHead: { await output.accept($0) }, onBody: { await output.append($0) })
            let head = await output.head
            let body = await output.data
            check(head?.statusCode == (range == nil ? 200 : 206) &&
                  head?.headers["location"] == nil && head?.headers["etag"] == nil &&
                  head?.headers["cache-control"] == "no-store" &&
                  body == Data((method == "HEAD" ? "" : range == nil ? "abcdef" : "cde").utf8),
                  "bounded \(method) response and seek bytes")
        }
        check(ServerFixture.edit { $0.wire.count == 3 && $0.wire.allSatisfy {
            $0.components(separatedBy: token).count == 2 && $0.contains("Authorization: MediaBrowser ") &&
            !$0.contains("api_key=") && !$0.contains("ApiKey=") && !$0.contains("X-Emby")
        } && $0.wire.last?.contains("Range: bytes=2-4") == true }, "play and seek send exactly one credential and preserve range")
        for host in ["mixed.fixture.invalid", "loopback.fixture.invalid", "other.fixture.invalid"] {
            let replaced = hit.streamURL.absoluteString.replacingOccurrences(of: "media.fixture.invalid", with: host)
            let root = host == "other.fixture.invalid" ? base : base.replacingOccurrences(of: "media.fixture.invalid", with: host)
            let invalid = try? await PinnedHTTPClient.jellyfinFile(base: root, itemID: hit.itemId, url: URL(string: replaced)!)
            check(invalid == nil, "reject mixed peers, loopback or mismatched origin")
        }
        for status in [307, 403, 401] {
            ServerFixture.reset()
            ServerFixture.edit { $0.status = status }
            do {
                try await file.forward(method: "GET", range: nil, live: { true },
                    onHead: { _ in fatalError("unsafe head") }, onBody: { _ in fatalError("unsafe body") })
                check(false, "unexpected transport success")
            } catch {
                check(ServerFixture.edit { $0.wire.count == 1 } && store.servers[0].needsReauth == (status == 401),
                      "single refused response \(status) with no forwarded credentials or bytes")
            }
        }
        ServerFixture.reset()
        store.add(record, token: "replacement-key")
        do {
            try await file.forward(method: "GET", range: nil, live: { true }, onHead: { _ in }, onBody: { _ in })
            check(false, "retired route inherited replacement credentials")
        } catch { check(ServerFixture.edit { $0.wire.isEmpty }, "same-ID relink retires the old ticket") }
        store.add(record, token: token)
        guard let route = await find().first?.playbackRoute,
              let renewed = CommunityStreamGateway.shared.linkedFileForFixture(route) else { throw URLError(.badURL) }
        ServerFixture.edit { $0.revokeOnChunk = true }
        do {
            try await renewed.forward(method: "GET", range: nil, live: { true },
                onHead: { _ in }, onBody: { _ in fatalError("revoked body") })
            check(false, "retired route continued")
        } catch { check(true, "profile switch stops an in-flight body") }
    }

    static func main() async throws {
        let record = MediaServerRecord(name: "Fixture", kind: .jellyfin, urls: [base], userId: "user1")
        try await link()
        try await catalogue(record)
        try await concurrent(record)
        try await play(record)
        print("PASS all \(checks) server checks")
    }
}

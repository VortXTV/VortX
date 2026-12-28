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
    var showHomePosters = true { didSet { homePosterRevision = UUID() } }
    var homePosterRevision = UUID()
    var grantRevision = UUID()
    var isCurrent = true
    var servers: [MediaServerRecord] = []
    var key: String?
    func token(for id: UUID) -> String? { key }
    func watchKey(_ record: MediaServerRecord, profile: UUID) -> String? { nil }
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

struct MetaPreview: Equatable, Sendable {
    let id: String
    let type: String
    let name: String
    let poster: String?
    let posterShape: String?
    let popularity: Double?
}
enum CinemetaPreviewResolver {
    static func preview(imdb: String, type: String, fallbackTitle: String, requireMatch: Bool = false) async -> MetaPreview? {
        let expire = ServerFixture.edit { state in
            state.previewTypes.append(type)
            state.previews.append(imdb)
            state.active += 1
            state.peak = max(state.peak, state.active)
            return state.expireAfterPreview
        }
        defer { ServerFixture.edit { $0.active -= 1 } }
        while !Task.isCancelled && ServerFixture.edit({ $0.holdPosters }) {
            try? await Task.sleep(for: .milliseconds(4))
        }
        if let expire {
            await MainActor.run {
                if let owner = MediaServerOwner.current { owner.expired(expire) }
            }
        }
        if imdb == "tt1000002" { return nil }
        return MetaPreview(id: imdb == "tt1000001" ? "tt9876543" : imdb, type: type, name: "Online",
                           poster: requireMatch ? "https://image.invalid/cover" : nil,
                           posterShape: nil, popularity: nil)
    }
}
enum DiagnosticsLog { static func log(_ category: String, _ message: String) { fatalError("unexpected log") } }
#if MEDIA_SERVER_SOURCE_FIXTURES
enum SourceContributorSettlement: Equatable { case inactive, pending, terminal }
struct CoreStreamSourceGroup: Equatable, Sendable {
    let id: String
    let addon: String
    let streams: [CoreStream]
}
struct CoreStream: Decodable, Equatable, Sendable {
    var communityPlaybackGrant: UUID?
    var isCommunityJavaScriptProvider: Bool { false }
    var requestHeaders: [String: String]?
    var vortxProvider: String?
    var url: String?
    var name: String?
    var mediaServerSelectionID: UUID?
    var mediaServerEditionDigest: String?
    var mediaServerGrantRevision: UUID?
    var mediaServerLinkedFile: Bool?
    var mediaServerPlaybackURL: URL?
}
#else
struct CoreStream {
    var communityPlaybackGrant: UUID?
    let isCommunityJavaScriptProvider: Bool
    let requestHeaders: [String: String]?
    let vortxProvider: String?
}
#endif

// The separate playback ledger harness exercises the device opt-in.
struct ServerEditionPlayback {
    static let shared = Self()
    let available = false
    func enabled(_ owner: MediaServerOwner) -> Bool { false }
    func setEnabled(_ enabled: Bool, for owner: MediaServerOwner) -> Bool { false }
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
#if SERVER_LIBRARY_FIXTURES
// Only the downstream detail destination and its button styling are out of scope.
struct DetailView: View {
    let type, id: String
    let suppressPreferenceAutoPlay: Bool
    var body: some View { Text(id) }
}
struct iOSDetailView: View {
    let id, type, title: String
    var body: some View { Text(id) }
}
extension View {
    func vortxCardButton() -> some View { self }
    func macBackAffordance() -> some View { self }
}
#else
struct ServerLibraryLinks: View { var body: some View { EmptyView() } }
#endif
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
        var pages: [(Int, String)] = []
        var requests = [URLRequest]()
        var wire = [String]()
        var hold = false
        var waitingFor: Set<String> = []
        var waiting: [String: ServerFixture] = [:]
        var holdLatestUser: String?
        var latestStatus: [String: Int] = [:]
        var previewTypes: [String] = []
        var previews: [String] = []
        var active = 0
        var peak = 0
        var holdPosters = false
        var expireAfterPreview: UUID?
        var held: ServerFixture?
        var revokeOnChunk = false
        var partEntity = "edition-1"
        var wrongTotal = false
        var partType = "video/mp4"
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
        if req.url.path.contains("/library/parts/") {
            var headers = ["content-type": snap.partType, "etag": snap.partEntity, "set-cookie": token,
                           "content-length": seek ? "3" : "17"]
            if seek { headers["content-range"] = snap.wrongTotal ? "bytes 2-4/18" : "bytes 2-4/17" }
            try await onHead(.init(statusCode: snap.status == 200 && seek ? 206 : snap.status, headers: headers))
            if snap.revokeOnChunk { await MainActor.run { CoreBridge.shared.generation = UUID() } }
            try await onBody(Data(repeating: 88, count: seek ? 3 : 17))
            return
        }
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
    private func isLatest(for user: String) -> Bool {
        guard let url = request.url else { return false }
        if url.path == "/home/Users/\(user)/Items/Latest" { return true }
        return url.path == "/home/Items/Latest" && URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.contains(URLQueryItem(name: "userId", value: user)) == true
    }
    override func startLoading() {
        let snap = Self.edit { state in
            state.requests.append(request)
            if let path = request.url?.path, state.waitingFor.contains(path) {
                state.waiting[path] = self
            }
            if state.hold || state.holdLatestUser.map({ isLatest(for: $0) }) == true { state.held = self }
            return state
        }
        guard snap.held !== self else { return }
        guard !snap.waiting.values.contains(where: { $0 === self }) else { return }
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
        case "all":
            body = #"{"MediaContainer":{"Metadata":[{"ratingKey":"41","type":"show","guid":"IMDB://tt1234567"}]}}"#
        case "allLeaves":
            body = #"{"MediaContainer":{"Metadata":[{"ratingKey":"101","type":"episode","parentIndex":1,"index":1,"grandparentRatingKey":"42","Media":[{"id":"3","Part":[{"id":"30","key":"/library/parts/30/1/file.mp4"}]}]},{"ratingKey":"102","type":"episode","parentIndex":1,"index":1,"grandparentRatingKey":"41","Media":[{"id":"4","Part":[{"id":"40","key":"/library/parts/40/1/file.mp4"}]}]}]}}"#
        case "Items" where url.query?.contains("IncludeItemTypes=Series") == true:
            body = #"{"Items":[{"Id":"show1","Type":"Series","ProviderIds":{"Imdb":"tt1234567"}}]}"#
        case "Items" where url.query?.contains("IncludeItemTypes=Episode") == true:
            body = #"{"Items":[{"Id":"wrong","Type":"Episode","ParentIndexNumber":2,"IndexNumber":1,"MediaSources":[{"Id":"wrong"}]},{"Id":"unknown","Type":"Episode","IndexNumber":1,"MediaSources":[{"Id":"maybe"}]},{"Id":"wrongShow","SeriesId":"show2","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1,"MediaSources":[{"Id":"wrongShowFile"}]},{"Id":"right","SeriesId":"show1","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1,"MediaSources":[{"Id":"v2"},{"Id":"v1"}]}]}"#
        case "Items": body = #"{"Items":[\#(item)]}"#
        default: body = "{}"
        }
        let latestStatus = snap.latestStatus.first { isLatest(for: $0.key) }?.value
        let page = Self.edit { $0.pages.isEmpty ? nil : $0.pages.removeFirst() }
        let code = url.path.contains("/expired/") ? 401 : url.path.contains("/denied/") ? 403 : (page?.0 ?? latestStatus ?? snap.status)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((page?.1 ?? snap.payload ?? body).utf8))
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
        check(MediaServerOwner.current != nil && MediaServerOwner.watchOwner != nil, "settled owner allowed")
        profiles.active?.isOwner = false
        check(MediaServerOwner.current != nil && MediaServerOwner.watchOwner == nil,
              "shared adult profile can play without linking private history")
        profiles.active?.usesOwnAccount = true
        check(MediaServerOwner.current == nil && MediaServerOwner.watchOwner == nil,
              "independent account cannot borrow the main account grant")
        profiles.active?.isOwner = true
        check(MediaServerOwner.current != nil, "canonical owner takes precedence over an old independent flag")
        let model = MediaServerCatalogsModel()
        profiles.active?.isKids = true
        ServerFixture.reset()
        model.refresh()
        check(MediaServerOwner.watchOwner == nil && MediaServerOwner.current == nil && ServerFixture.edit { $0.requests.isEmpty }, "no requests for Kids")
        profiles.active?.isKids = false
        profiles.pinChallenge = UUID()
        check(MediaServerOwner.current == nil && MediaServerOwner.watchOwner == nil, "pending PIN blocks access")
        profiles.pinChallenge = nil
        store.add(record, token: token)
        model.refresh()
        try await wait { model.rails.count == 1 }
        check(model.rails[0].items.map(\.id) == ["tt1234567"] &&
              ServerFixture.edit { $0.requests.count == 2 && $0.requests.allSatisfy { single($0) } },
              "only returned catalogue IDs with one current carrier each")
        check(ServerFixture.edit { $0.requests.allSatisfy { req in
            guard let url = req.url, url.path == "/home/Items/Latest",
                  let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
            return query.filter { $0.name == "userId" } == [URLQueryItem(name: "userId", value: record.userId)]
                && query.contains(URLQueryItem(name: "Limit", value: "25"))
        } }, "Jellyfin requests the supported operation with the current viewer and original prefix")
        for status in [404, 405] {
            let legacy = MediaServerCatalogsModel()
            ServerFixture.reset()
            ServerFixture.edit { $0.pages = [(status, "{}"), (200, "[]"), (200, "[]")] }
            legacy.refresh()
            await legacy.fixtureRefresh?.value
            let requests = ServerFixture.edit { $0.requests }
            check(legacy.notices.first?.state == .empty && requests.count == 3 &&
                  requests.map { $0.url?.path } == ["/home/Items/Latest", "/home/Users/user1/Items/Latest",
                      "/home/Users/user1/Items/Latest"] && requests.allSatisfy { single($0) },
                  "unsupported Jellyfin operation \(status) uses legacy for this server only")
        }
        for status in [400, 403, 429, 500] {
            let unavailable = MediaServerCatalogsModel()
            ServerFixture.reset()
            ServerFixture.edit { $0.status = status }
            unavailable.refresh()
            await unavailable.fixtureRefresh?.value
            check(ServerFixture.edit { $0.requests.count == 1 } && unavailable.rails.isEmpty,
                  "Jellyfin HTTP \(status) never tries a different operation")
        }
        let oldServer = MediaServerCatalogsModel()
        ServerFixture.reset()
        ServerFixture.edit { $0.status = 404 }
        oldServer.refresh()
        await oldServer.fixtureRefresh?.value
        check(oldServer.notices.first?.state == .unsupported && ServerFixture.edit { $0.requests.count == 2 },
              "two unsupported operations stop and stay distinct from an empty library")
        let retired = MediaServerCatalogsModel()
        ServerFixture.reset()
        ServerFixture.edit { $0.hold = true; $0.status = 405 }
        retired.refresh()
        try await wait { ServerFixture.edit { $0.held != nil } }
        let rejected = ServerFixture.edit { s in s.hold = false; return s }
        CoreBridge.shared.generation = UUID()
        rejected.held?.respond(rejected)
        await retired.fixtureRefresh?.value
        check(ServerFixture.edit { $0.requests.count == 1 } && retired.rails.isEmpty,
              "an obsolete user cannot request the fallback route")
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
                    $0.requests[0].value(forHTTPHeaderField: "X-Emby-Token") == token &&
                    $0.requests.allSatisfy { $0.url?.path == "/home/Users/user1/Items/Latest" }
            }, "retained \(kind) catalogue transport")
        }
    }

    static func boundedRecentlyAdded(_ record: MediaServerRecord) async {
        let original = store.showHomePosters
        store.showHomePosters = false
        defer { store.showHomePosters = original }
        for kind in [MediaServerKind.jellyfin, .emby, .plex] {
            var server = record
            server.kind = kind
            store.add(server, token: token)
            let shelf = MediaServerCatalogsModel()
            let card = kind == .plex
                ? #"{"MediaContainer":{"Metadata":[{"type":"movie","Guid":[{"id":"imdb://tt1234567"}]}]}}"#
                : #"[{"Type":"Movie","ProviderIds":{"Imdb":"tt1234567"}}]"#
            let page = card + String(repeating: " ", count: 1_048_576 - card.utf8.count)
            ServerFixture.reset()
            ServerFixture.edit { $0.pages = [(200, page)] }
            shelf.refresh()
            await shelf.fixtureRefresh?.value
            check(shelf.rails.flatMap(\.items).map(\.id) == ["tt1234567"],
                  "\(kind) admits a complete recent page at the decoded byte limit")

            ServerFixture.reset()
            ServerFixture.edit { $0.pages = [(200, page + " ")] }
            shelf.expireFixtureCache()
            shelf.refresh()
            await shelf.fixtureRefresh?.value
            check(shelf.rails.isEmpty && shelf.notices.first?.state == .unavailable &&
                  !store.servers[0].needsReauth && ServerFixture.edit { $0.requests.count == 1 },
                  "\(kind) rejects one excess byte without a length, stale card, retry or refusal")
        }
    }

    static func posterAdmission(_ record: MediaServerRecord) async throws {
        store.add(record, token: token)
        ServerFixture.reset()
        let model = MediaServerCatalogsModel()
        var rows = (0..<32).map { i in
            ["Type": "Movie", "Name": "Title \(i)", "ProviderIds": ["Imdb": "tt\(1000000 + i)"]] as [String: Any]
        }
        rows[3]["Name"] = "/private/local-name.mkv"
        rows[4]["Name"] = "private-name.mkv"
        rows[5]["Name"] = token
        let privateNames = ["Clip.mts", "Clip.ogv", "Clip.3GP", "Clip.vob", "Clip.divx", "Clip.mkv?download=1",
                            "Title?session=private", "folder%2Fclip", "authorization: private", "Name#key=private"]
        for (index, name) in privateNames.enumerated() { rows[index + 6]["Name"] = name }
        rows[16]["Name"] = "Who Framed Roger Rabbit?"
        rows[17]["Name"] = "Love & Thunder"
        rows[18]["Name"] = "Private link.STRM"
        rows.insert(rows[0], at: 1)
        rows.insert(["Type": "Episode", "Name": "Wrong kind", "ProviderIds": ["Imdb": "tt9876543"]], at: 0)
        rows.insert(["Name": "Unroutable"], at: 0)
        let movies = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
        ServerFixture.edit {
            $0.pages = [(200, movies), (200, "[]")]
            $0.holdPosters = true
        }
        model.refresh()
        try await wait { ServerFixture.edit { $0.active >= 4 } }
        let ids = (0..<25).map { "tt\(1000000 + $0)" }
        check(model.rails.first?.items.map(\.id) == ids, "ordered server titles precede even the first poster")
        let initial = model.rails[0].items
        check(initial[18].name == initial[18].id, "server link files stay private")
        check(initial[0].name == "Title 0" && initial[3...15].allSatisfy { $0.name == $0.id } &&
              initial[16].name == "Who Framed Roger Rabbit?" && initial[17].name == "Love & Thunder" &&
              initial.allSatisfy { $0.poster == nil }, "server fallback excludes paths, file names and secrets")
        ServerFixture.edit { $0.holdPosters = false }
        await model.fixtureRefresh?.value
        check(ServerFixture.edit { $0.peak == 4 && $0.previews.count == 25 && Set($0.previews) == Set(ids) },
              "bounded unique artwork requests stay inside the server cap")
        let cards = model.rails.first?.items ?? []
        check(cards.map(\.id) == ids && cards[0].poster != nil && cards[1] == initial[1] && cards[2] == initial[2],
              "missing or mismatched artwork cannot erase or replace a title")
        ServerFixture.reset()
        ServerFixture.edit { $0.pages = [(200, movies), (200, "[]")]; $0.holdPosters = true }
        model.expireFixtureCache()
        model.refresh()
        try await wait { ServerFixture.edit { $0.active == 4 } }
        store.showHomePosters = false
        ServerFixture.edit { $0.holdPosters = false }
        await model.fixtureRefresh?.value
        check(model.rails.isEmpty && ServerFixture.edit { $0.previews.count == 4 },
              "a changed artwork preference retires the old results and pending requests")
        ServerFixture.reset()
        ServerFixture.edit { $0.pages = [(200, movies), (200, "[]")] }
        model.refresh()
        await model.fixtureRefresh?.value
        check(model.rails.first?.items == initial && ServerFixture.edit { $0.previews.isEmpty },
              "server titles work with online artwork disabled")
        let plex = MediaServerRecord(name: "Living room", kind: .plex, urls: [base], userId: "")
        store.add(plex, token: token)
        ServerFixture.reset()
        ServerFixture.edit {
            $0.payload = #"""
            {"MediaContainer":{"Metadata":[
              {"type":"episode","title":"Episode","Guid":[{"id":"imdb://tt1234561"}]},
              {"type":"season","title":"Season","Guid":[{"id":"imdb://tt1234562"}]},
              {"type":"show","title":"Show","Guid":[{"id":"imdb://tt1234563"}]},
              {"type":"movie","title":"Movie","Guid":[{"id":"imdb://tt1234564"}]}
            ]}}
            """#
        }
        model.refresh()
        await model.fixtureRefresh?.value
        check(model.rails.flatMap(\.items).map(\.id) == ["tt1234564", "tt1234563"],
              "Plex seasons and episodes never lend their own identity to a series")
        store.add(record, token: token)
        store.showHomePosters = true
        ServerFixture.reset()
        ServerFixture.edit { $0.holdPosters = true }
        model.refresh()
        try await wait { ServerFixture.edit { $0.active == 1 } }
        store.remove(id: record.id)
        ServerFixture.edit { $0.holdPosters = false }
        await model.fixtureRefresh?.value
        check(model.rails.isEmpty, "removed server stays hidden even after the poster arrives")

        store.add(record, token: token)
        ServerFixture.reset()
        ServerFixture.edit { $0.pages = [(200, movies), (200, "[]")]; $0.holdPosters = true }
        var leaving: MediaServerCatalogsModel? = MediaServerCatalogsModel()
        let wasReleased = { [weak leaving] in leaving == nil }
        leaving?.refresh()
        let task = leaving?.fixtureRefresh
        try await wait { ServerFixture.edit { $0.active == 4 } }
        leaving = nil
        let released = wasReleased()
        ServerFixture.edit { $0.holdPosters = false }
        await task?.value
        check(released && ServerFixture.edit { $0.previews.count == 4 },
              "leaving Home releases the shelf and retires pending poster lookups")
    }

    static func cachedRefusals(_ record: MediaServerRecord) async throws {
        let sibling = MediaServerRecord(name: "Sibling", kind: .jellyfin, urls: [base], userId: "sibling")
        for status in [401, 403] {
            ServerFixture.reset()
            store.add(record, token: token)
            store.servers.append(sibling)
            let model = MediaServerCatalogsModel()
            model.refresh()
            await model.fixtureRefresh?.value
            check(model.rails.map(\.serverID) == [record.id, sibling.id], "both recent rails visible before refresh")
            let owner = MediaServerOwner.current
            ServerFixture.reset()
            ServerFixture.edit {
                $0.latestStatus[record.userId] = status
                $0.holdLatestUser = sibling.userId
            }
            model.expireFixtureCache()
            model.refresh()
            try await wait { ServerFixture.edit { $0.held != nil } }
            let pending = ServerFixture.edit { state in state.holdLatestUser = nil; return state }
            let expected: MediaServerCatalogsModel.State = status == 401 ? .reconnect : .denied
            check(model.rails.map(\.serverID) == [sibling.id] && model.notices.count == 1 &&
                  model.notices.first?.id == record.id && model.notices.first?.state == expected,
                  "cached refused rail withdrawn before held sibling returns (\(status))")
            check(owner == MediaServerOwner.current && owner?.allows(sibling.id) == true &&
                  store.servers.first?.needsReauth == (status == 401) && pending.requests.count == 2,
                  "only an expired login requires reconnection, sibling grant remains current")
            pending.held?.respond(pending)
            await model.fixtureRefresh?.value
            check(model.rails.map(\.serverID) == [sibling.id] && model.notices.count == 1 &&
                  model.notices.first?.state == expected && ServerFixture.edit { $0.requests.count == 3 },
                  "final shelf retains denial and refreshed sibling without retry")
        }

        // Deliver the same old denial after a viewer, a grant, or just the request was replaced.
        for replacement in ["viewer", "grant", "request"] {
            ServerFixture.reset()
            store.add(record, token: token)
            let model = MediaServerCatalogsModel()
            ServerFixture.edit { $0.hold = true; $0.status = 401 }
            model.refresh()
            let oldTask = model.fixtureRefresh
            try await wait { ServerFixture.edit { $0.held != nil } }
            let old = ServerFixture.edit { $0 }
            ServerFixture.reset()
            switch replacement {
            case "viewer": CoreBridge.shared.generation = UUID()
            case "grant": store.add(record, token: token)
            default: model.clear()
            }
            if replacement != "request" {
                old.held?.respond(old)
                await oldTask?.value
                check(store.servers.first?.needsReauth == false, "old refusal cannot revoke a replacement \(replacement)")
            }
            model.refresh()
            await model.fixtureRefresh?.value
            if replacement == "request" {
                old.held?.respond(old)
                await oldTask?.value
            }
            check(model.rails.map(\.serverID) == [record.id] && model.notices.isEmpty &&
                  store.servers.first?.needsReauth == false, "stale denial cannot clear successor shelf (\(replacement))")
        }

        ServerFixture.reset()
        store.add(record, token: token)
        let model = MediaServerCatalogsModel()
        ServerFixture.edit {
            $0.payload = #"[{"Name":"Movie or series","ProviderIds":{"Imdb":"tt1234567"}}]"#
            $0.expireAfterPreview = record.id
        }
        model.refresh()
        await model.fixtureRefresh?.value
        check(ServerFixture.edit { $0.previewTypes == ["movie"] } && model.rails.isEmpty &&
              model.notices.first?.state == .reconnect, "revoked movie lookup cannot publish or request series metadata")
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

    static func pagedLookup(_ original: MediaServerRecord) async throws {
        for kind in [MediaServerKind.jellyfin, .emby, .plex] {
            var record = original
            record.kind = kind
            let plex = kind == .plex
            func page(_ start: Int, _ total: Int, _ rows: [String]) -> String {
                let items = rows.joined(separator: ",")
                if plex {
                    return #"{"MediaContainer":{"offset":\#(start),"totalSize":\#(total),"size":\#(rows.count),"Metadata":[\#(items)]}}"#
                }
                return #"{"StartIndex":\#(start),"TotalRecordCount":\#(total),"Items":[\#(items)]}"#
            }
            func item(_ id: Int, _ type: String, _ guid: String = "tt123", year: Int = 2024, extra: String = "") -> String {
                let imdb = guid.hasPrefix("tt")
                if plex {
                    let tag = imdb ? "imdb" : "tmdb"
                    let kind = type == "Series" ? "show" : type.lowercased()
                    return #"{"ratingKey":"\#(id)","type":"\#(kind)","title":"Fixture","year":\#(year),"guid":"\#(tag)://\#(guid)","Media":[{"id":\#(id),"Part":[{"id":\#(id)0,"key":"/library/parts/\#(id)0/1/file.mp4"}]}]\#(extra)}"#
                }
                let tag = imdb ? "Imdb" : "Tmdb"
                return #"{"Id":"\#(id)","Type":"\#(type)","Name":"Fixture","ProductionYear":\#(year),"ProviderIds":{"\#(tag)":"\#(guid)"},"MediaSources":[{"Id":"\#(id)","Size":8192,"RunTimeTicks":1000000000}],"PlayAccess":"Full","CanDownload":true,"Etag":"v"\#(extra)}"#
            }
            func leaf(_ id: Int, _ number: Int, _ end: Int, parent: String = "41", season: Int = 0) -> String {
                let fields = plex
                    ? #","grandparentRatingKey":"\#(parent)","parentIndex":\#(season),"index":\#(number),"indexEnd":\#(end)"#
                    : #","SeriesId":"\#(parent)","ParentIndexNumber":\#(season),"IndexNumber":\#(number),"IndexNumberEnd":\#(end)"#
                return item(id, "Episode", extra: fields)
            }
            func load(_ pages: [String], id: String? = "tt123", year: Int? = 2024, number: Int? = nil,
                      lastStatus: Int = 200) async -> (rows: [MediaServerHit], offsets: [Int], incomplete: Bool) {
                store.add(record, token: token)
                ServerFixture.reset()
                ServerFixture.edit {
                    $0.pages = pages.enumerated().map { ($0.offset == pages.count - 1 ? lastStatus : 200, $0.element) }
                }
                var incomplete = false
                let hits = await MediaServerCoordinator.shared.find(imdb: id, season: number == nil ? nil : 0, episode: number,
                    title: "Fixture", year: year, onOmission: { incomplete = true })
                let offsets = ServerFixture.edit { state in state.requests.map { request in
                    let start = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                        .queryItems?.first { $0.name == "StartIndex" }?.value
                    return Int((plex ? request.value(forHTTPHeaderField: "X-Plex-Container-Start") : start) ?? "0") ?? -1
                } }
                return (hits, offsets, incomplete)
            }
            for seed in 0..<30 {
                let guid = seed.isMultiple(of: 2) ? "tt123" : "123"
                let result = await load([
                    page(0, 3, [item(12, "Movie", "tt999", year: 1999)]),
                    page(1, 3, [item(13, "Movie", guid), item(15 + seed, "Movie", guid)])
                ], id: seed.isMultiple(of: 2) ? "tt123" : "tmdb:123")
                check(result.offsets == [0, 1] && Set(result.rows.map(\.itemId)) == ["13", String(15 + seed)],
                      "\(kind) typed result with both editions on a later page \(seed)")
            }
            let conflict = plex
                ? item(12, "Movie", extra: #","Guid":[{"id":"tmdb://12"},{"id":"com.plexapp.agents.themoviedb://13"}]"#)
                : item(12, "Movie").replacingOccurrences(of: #""Imdb":"tt123""#,
                    with: #""Imdb":"tt123","Tmdb":"12","TMDB":"13""#)
            let contradictory = page(0, 1, [conflict])
            let conflictedID = await load([contradictory, contradictory])
            let conflictedTitle = await load([contradictory], id: nil)
            check(conflictedID.rows.isEmpty && conflictedTitle.rows.isEmpty,
                  "\(kind) conflicting secondary aliases exclude both discovery paths")
            let remakes = [page(0, 2, [item(12, "Movie", year: 1999)]), page(1, 2, [item(13, "Movie")])]
            let known = await load(remakes, id: nil)
            let unknown = await load(remakes, id: nil, year: nil)
            check(known.rows.map(\.itemId) == ["13"] && unknown.rows.isEmpty && unknown.offsets == [0, 1],
                  "\(kind) never choose the first remake without the year")
            for number in 3...5 {
                let result = await load([
                    page(0, 1, [item(41, "Series")]),
                    page(0, 4, [leaf(10, number, number, parent: "42"), leaf(11, number, number, season: 1),
                                leaf(12, number, number - 1)]),
                    page(3, 4, [leaf(13, 3, 5)])
                ], number: number)
                check(result.rows.map(\.itemId) == ["13"] && result.offsets == [0, 0, 3]
                        && result.rows[0].watchTitle == nil && result.rows[0].originalDownloadAllowed != true
                        && result.rows[0].editionName?.contains("3–5") == true,
                      "\(kind) inclusive multi-episode special requires a proven parent and no single-episode grant \(number)")
            }
            let numberField = plex ? "indexEnd" : "IndexNumberEnd"
            let invalid = leaf(12, 3, 5).replacingOccurrences(of: "\"\(numberField)\":5", with: "\"\(numberField)\":\"invalid\"")
            let decimal = leaf(15, 3, 5).replacingOccurrences(of: "\"\(numberField)\":5", with: "\"\(numberField)\":\"5\"")
            let sparse = await load([
                page(0, 1, [item(41, "Series")]), page(0, 3, [invalid, leaf(14, 4, 4), decimal])
            ], number: 4)
            check(Set(sparse.rows.map(\.itemId)) == ["14", "15"],
                  "\(kind) invalid end fields cannot suppress complete neighbouring files")
            let duplicate = await load([
                page(0, 1, [item(41, "Series")]),
                page(0, 3, [leaf(12, 3, 3), leaf(12, 3, 3, season: 1), leaf(15, 3, 3)])
            ], number: 3)
            check(duplicate.rows.map(\.itemId) == ["15"] && duplicate.rows[0].watchTitle == nil && duplicate.incomplete,
                  "\(kind) repeated item across seasons cannot hide behind the episode filter")
            let sameTitle = await load([page(0, 2, [item(12, "Movie"), item(12, "Movie", year: 1999)])], id: nil)
            check(sameTitle.rows.isEmpty && sameTitle.incomplete, "\(kind) conflicting repeated item across years")
            let sameItem = await load([page(0, 2, [item(12, "Movie"), item(12, "Series", "tt999")])])
            check(sameItem.rows.isEmpty && sameItem.incomplete, "\(kind) conflicting repeated item across types")
            var deep = [page(0, 1, [item(41, "Series")])]
            for offset in stride(from: 0, to: 1002, by: 200) {
                deep.append(page(offset, 1002, (offset..<min(1002, offset + 200)).map {
                    leaf($0 + 50, $0 + 1, $0 + 1)
                }))
            }
            let deepResult = await load(deep, number: 1002)
            check(deepResult.rows.map(\.itemId) == ["1051"] && deepResult.offsets == [0, 0, 200, 400, 600, 800, 1000],
                  "\(kind) exact episode past the former thousand-item cap")
            let timed = await MediaServerCoordinator.$discoveryClock.withValue({
                ServerFixture.edit { Double($0.requests.count) * 8 }
            }) {
                await load((0..<3).map { page($0, 3, [item(13 + $0, "Movie")]) })
            }
            check(timed.incomplete && timed.rows.map(\.itemId) == ["13"] && timed.rows[0].watchTitle == nil &&
                    ServerFixture.edit { $0.requests.map(\.timeoutInterval) } == [15, 7],
                  "\(kind) two eight-second responses cannot reset the fifteen-second deadline")
            if kind == .jellyfin {
                let padding = String(repeating: " ", count: 1_900_000)
                let bounded = await load((0..<6).map { page($0, 6, [item(13 + $0, "Movie")]) + padding })
                check(bounded.incomplete && bounded.rows.count == 4 && bounded.offsets == [0, 1, 2, 3, 4],
                      "decoded-byte budget spans every page")
            }
            let large = String(repeating: " ", count: 2_097_153)
            let tooLarge = await load([page(0, 1, [item(13, "Movie")]) + large])
            check(tooLarge.incomplete && tooLarge.rows.isEmpty && tooLarge.offsets == [0],
                  "\(kind) decoded page cap applies before admitting a first title")
            let hugeContinuation = await load([page(0, 2, [item(13, "Movie")]), page(1, 2, [item(14, "Movie")]) + large])
            let timeouts = ServerFixture.edit { $0.requests.map(\.timeoutInterval) }
            check(hugeContinuation.incomplete && hugeContinuation.rows.map(\.itemId) == ["13"] &&
                    timeouts.count == 2 && timeouts[1] < timeouts[0] && timeouts[0] <= 15,
                  "\(kind) later body cap preserves only earlier typed files and uses the remaining time")
            let firstPage = page(0, 3, [item(13, "Movie")])
            for status in [200, 503, 401, 403] {
                let result = await load([firstPage, firstPage], lastStatus: status)
                let retained = status == 200 || status == 503
                check(result.offsets == [0, 1] && result.rows.count == (retained ? 1 : 0)
                    && (!retained || (result.incomplete && result.rows[0].watchTitle == nil)),
                    "\(kind) partial response \(status) never grants unproved history or access")
            }
            let failed = await load([page(0, 2, [item(11, "Movie", "tt999")]), ""], lastStatus: 503)
            check(failed.rows.isEmpty && failed.offsets == [0, 1] && failed.incomplete,
                  "\(kind) incomplete typed search cannot become a name match")
            let changed = await load([firstPage, page(1, 2, [item(14, "Movie")])])
            check(changed.rows.map(\.itemId) == ["13"] && changed.incomplete,
                  "\(kind) conflicting total stops without merging the changed page")
            let alias = await load([firstPage, page(1, 3, [item(13, "Movie", "tt999")])])
            check(alias.rows.isEmpty && alias.incomplete, "\(kind) duplicate identity on a fresh page revokes the item")
            let unnumbered = await load(["tt123", "tt999"].map {
                page(0, 2, [item(13, "Movie", $0)]).replacingOccurrences(of: plex ? #""offset":0,"# : #""StartIndex":0,"#, with: "")
            })
            check(unnumbered.rows.isEmpty && unnumbered.incomplete && unnumbered.offsets == [0, 1],
                  "\(kind) changed item without returned cursor cannot masquerade as an identical repeat")
            let title = await load([firstPage, firstPage], id: nil)
            check(title.rows.isEmpty && title.offsets == [0, 1] && title.incomplete,
                  "\(kind) incomplete title search cannot select a remake")
            let overBudget = await load((0..<2).map { page($0, 2, [item(20 + $0, "Movie", "tt999")]) }
                + (0..<12).map { page($0, 300_000, [item(40 + $0, "Movie", "tt999")]) })
            check(overBudget.rows.isEmpty && overBudget.offsets.count == 12 && overBudget.incomplete,
                  "\(kind) external ID and title share one finite page budget")

            store.add(record, token: token)
            ServerFixture.reset()
            ServerFixture.edit { $0.hold = true; $0.pages = [(200, firstPage)] }
            let stale = Task {
                await MediaServerCoordinator.shared.find(imdb: "tt123", season: nil, episode: nil, title: "Fixture", year: nil)
            }
            try await wait { ServerFixture.edit { $0.held != nil } }
            let held = ServerFixture.edit { $0 }
            store.grantRevision = UUID()
            held.held?.respond(held)
            let retired = await stale.value
            check(retired.isEmpty && ServerFixture.edit { $0.requests.count == 1 },
                  "\(kind) retiring the viewer cancels at the current page")
            ServerFixture.reset()
            ServerFixture.edit { $0.hold = true }
            let blocked = Task {
                await MediaServerCoordinator.shared.find(imdb: "tt123", season: nil, episode: nil, title: "Fixture", year: nil)
            }
            try await wait { ServerFixture.edit { $0.held != nil } }
            let start = ProcessInfo.processInfo.systemUptime
            blocked.cancel()
            let cancelled = await blocked.value
            check(cancelled.isEmpty && ServerFixture.edit { $0.requests.count == 1 } &&
                    ProcessInfo.processInfo.systemUptime - start < 1, "\(kind) caller cancellation interrupts the page")
        }
        store.add(original, token: token)
        ServerFixture.reset()
    }

    static func editions(_ record: MediaServerRecord) async throws {
        let a = #"{"Id":"v1","Name":"Cinema","Container":"mp4","Size":9876543,"Bitrate":2000000,"RunTimeTicks":72000000000,"MediaStreams":[{"Type":"Video","Width":1920,"Height":800,"VideoRangeType":"HLG","Profile":"Main 10"},{"Type":"Subtitle","IsExternal":true}]}"#
        let b = #"{"Id":"v2","Name":"Longer","Container":"mp4","MediaStreams":[{"Type":"Video","Height":1080}]}"#
        let unavailable = #"{"Id":"no","Name":"Unavailable","SupportsDirectPlay":false}"#
        func item(_ versions: [String], extra: String = "") -> String {
            #"{"TotalRecordCount":1,"Items":[{"Id":"movie1","Name":"Fixture","Type":"Movie","ProviderIds":{"Imdb":"tt1234567"},"MediaSources":[\#(versions.joined(separator: ","))]\#(extra)}]}"#
        }
        func load(_ payload: String, requests: Int = 1) async -> ([MediaServerHit], Bool) {
            ServerFixture.reset()
            ServerFixture.edit { $0.payload = payload }
            var omitted = false
            let hits = await MediaServerCoordinator.shared.find(imdb: "tt1234567", season: nil, episode: nil,
                title: "Fixture", year: 2026, onOmission: { omitted = true })
            check(ServerFixture.edit { $0.requests.count == requests && (requests == 1 ||
                $0.requests.last?.url?.query?.contains("StartIndex=1") == true) }, "only declared edition pages are requested")
            return (hits, omitted)
        }
        store.add(record, token: token)
        ServerFixture.reset()
        let episode = await MediaServerCoordinator.shared.find(imdb: "tt1234567", season: 1, episode: 1, title: "Show", year: nil)
        check(episode.map(\.editionID) == ["v1", "v2"] && episode.allSatisfy { $0.itemId == "right" } &&
              ServerFixture.edit { $0.requests.count == 2 }, "all exact episode versions, no wrong series or unproved season")
        let missing = await MediaServerCoordinator.shared.find(imdb: "tt1234567", season: 4, episode: 9, title: "Show", year: nil)
        check(missing.isEmpty && ServerFixture.edit { $0.requests.count == 4 },
              "verified series missing a child cannot fall through to a second title search")
        let single = #"{"Id":"movie1","Size":9876543,"RunTimeTicks":72000000000,"Container":"mp4"}"#
        let evidence = #","PlayAccess":"Full","Etag":"verified""#
        func checkParts() async {
            let whole = #","PartCount":1,"AdditionalPartCount":0,"HasAdditionalParts":false,"AdditionalParts":[]"#
            let valid = #"{"Id":"movie1"\#(whole)}"#
            let (complete, skipped) = await load(item([valid], extra: evidence + whole))
            check(!skipped && complete.map(\.editionID) == ["movie1"], "explicitly complete file remains playable")
            let partial = #"{"Id":"movie1","PartCount":1,"HasAdditionalParts":false,"AdditionalParts":[{}]}"#
            let (lone, denied) = await load(item([partial], extra: evidence))
            check(lone.isEmpty && denied, "contradictory source cannot play or obtain a watched grant")
            let (duplicate, _) = await load(item([valid, partial, b]))
            check(duplicate.map(\.editionID) == ["v2"], "a split duplicate cannot authorise its matching edition")
            let broken = #"{"Id":"movie1","Type":"Movie","ProviderIds":{"Imdb":"tt1234567"},"PartCount":{},"MediaSources":[\#(valid)]}"#
            let sibling = #"{"Id":"movie2","Type":"Movie","ProviderIds":{"Imdb":"tt1234567"},"MediaSources":[\#(b)]}"#
            let (items, dropped) = await load(#"{"TotalRecordCount":2,"Items":[\#(broken),\#(sibling)]}"#)
            check(dropped && items.map(\.itemId) == ["movie2"], "a malformed item keeps its independent sibling playable")
            for fields in [
                #","AdditionalPartCount":1"#, #","HasAdditionalParts":true"#, #","AdditionalParts":[{"Id":"part2"}]"#,
                #","PartCount":1,"AdditionalPartCount":1"#, #","PartCount":1,"HasAdditionalParts":true"#,
                #","PartCount":1,"AdditionalParts":["part2"]"#, #","PartCount":0"#, #","PartCount":"bad""#,
                #","AdditionalPartCount":false"#, #","AdditionalPartCount":-1"#, #","HasAdditionalParts":0"#,
                #","HasAdditionalParts":"false""#, #","AdditionalParts":{}"#
            ] {
                let bad = #"{"Id":"movie1"\#(fields)}"#
                let (blocked, refused) = await load(item([valid], extra: evidence + fields))
                check(blocked.isEmpty && refused, "reject incomplete item \(fields)")
                let (cuts, omitted) = await load(item([bad, b], extra: evidence + whole))
                check(omitted && cuts.map(\.editionID) == ["v2"] && cuts.first?.watchTitle == nil,
                      "reject incomplete source but retain independent edition \(fields)")
            }
        }
        await checkParts()
        let (unique, _) = await load(item([single], extra: evidence))
        guard let picked = unique.first?.playbackRoute, let owner = MediaServerOwner.current else { throw URLError(.badURL) }
        check(MediaServerCoordinator.shared.watchSelection(route: picked, owner: owner)?.watchTitle == "tt1234567",
              "exact provider match carries one file proof on its authenticated route")
        let complete = item([single], extra: evidence)
        for (index, unproved) in [
            complete.replacingOccurrences(of: #""TotalRecordCount":1"#, with: #""TotalRecordCount":2"#),
            complete.replacingOccurrences(of: #""TotalRecordCount":1"#, with: #""TotalRecordCount":1,"StartIndex":1"#),
            complete.replacingOccurrences(of: #""TotalRecordCount":1,"#, with: ""),
            complete.replacingOccurrences(of: #""Imdb":"tt1234567""#, with: #""Imdb":"tt1234567","Imdb":"tt1234567""#),
            complete.replacingOccurrences(of: #""Imdb":"tt1234567""#, with: #""Imdb":"tt1234567","IMDb":"tt1234567""#)
        ].enumerated() {
            let (unproven, _) = await load(unproved, requests: index == 0 ? 2 : 1)
            check(unproven.count == 1 && unproven.first?.watchTitle == nil,
                  "incomplete or ambiguous source evidence keeps playback without a watch grant")
        }
        let (watchSplit, _) = await load(item([single, b], extra: evidence))
        check(watchSplit.count == 2 && watchSplit.allSatisfy { $0.watchTitle == nil }, "multiple editions stay playable without a watch grant")
        let (noVersion, _) = await load(item([single]))
        check(noVersion.first?.watchTitle == nil, "unversioned item cannot sync history")
        store.grantRevision = UUID()
        check(MediaServerCoordinator.shared.watchSelection(route: picked, owner: owner) == nil,
              "stale route cannot sync after server grants rotate")
        let (first, omitted) = await load(item([unavailable, b, a]))
        let fields = ServerFixture.edit { $0.requests.last?.url }.flatMap {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "Fields" }?.value
        }
        check(["Etag", "CanDownload", "PlayAccess"].allSatisfy { fields?.contains($0) == true },
              "Jellyfin must request the revision and separate download policy before offering a server original")
        check(first.map(\.editionID) == ["v1", "v2"] && omitted, "unavailable first copy leaves both versions")
        guard let cinema = first.first, let route = cinema.playbackRoute,
              let linked = CommunityStreamGateway.shared.linkedFileForFixture(route) else { throw URLError(.badURL) }
        check(cinema.editionDigest?.count == 64 && first[1].editionDigest == nil,
              "a missing file size or duration cannot establish a resume proof")
        let eligible = await load(item([a, b], extra: #","Etag":"revision","CanDownload":true"#))
        check(eligible.0.first?.originalDownloadAllowed == true && eligible.0.first?.originalCount == 2 &&
              eligible.0.first?.originalTicks == 72000000000 && eligible.0.first?.originalRevision == "revision",
              "file proof carries the declared version, bytes and exact permission")
        let denied = a.replacingOccurrences(of: #""Id":"v1""#, with: #""Id":"v1","CanDownload":false"#)
        check((await load(item([denied], extra: #","Etag":"revision","CanDownload":true"#))).0.first?.originalDownloadAllowed == false,
              "a per-source refusal survives a title-wide permission")
        check((await load(item([a], extra: #","Etag":"revision","CanDownload":"true""#))).0.first?.originalDownloadAllowed == false,
              "string-valued permissions cannot enable download")
        let changedRevision = await load(item([a], extra: #","Etag":"revision-2""#))
        check(changedRevision.0.first?.editionDigest != cinema.editionDigest, "server revision changes the file witness")
        check(cinema.resolution == 1080 && cinema.formatDetails.contains("HLG") &&
              cinema.formatDetails.contains("Main 10") && cinema.sizeBytes == 9876543 &&
              cinema.durationMS == 7200000 && cinema.externalSubtitleCount == 1,
              "cropped cut retains its range, profile, size, duration and external subtitle count")
        let gateway = CommunityStreamGateway.shared
        check(gateway.isCurrentJellyfinRoute(route) &&
              !gateway.isCurrentJellyfinRoute(route, now: Date().addingTimeInterval(1_801)) &&
              !gateway.isCurrentJellyfinRoute(route.appendingPathComponent(route.lastPathComponent)) &&
              gateway.isCurrentJellyfinRoute(route), "exact current route, no extension or mutation from a chooser read")
        let output = Output()
        try await linked.forward(method: "GET", range: "bytes=2-4", live: { true },
            onHead: { await output.accept($0) }, onBody: { await output.append($0) })
        check(ServerFixture.edit { $0.wire.last?.contains("mediaSourceId=v1") == true &&
            $0.wire.last?.contains("mediaSourceId=v2") == false }, "linked file actually requests the selected cut")
        check((await load(item([a, a, b]))).0.map(\.editionID) == ["v2"], "ambiguous version IDs are withheld")
        let corruptTwin = #"{"Id":"v1","Size":9223372036854775808}"#
        check((await load(item([a, corruptTwin, b]))).0.map(\.editionID) == ["v2"],
              "a malformed source cannot conceal a duplicate Jellyfin id")
        check((await load(item([a], extra: #","PartCount":3"#))).0.isEmpty, "multi-part item never starts part one")
        let invalid = [#"{"Name":"No id"}"#, #"{"Id":"disc","VideoType":"Dvd"}"#,
                       #"{"Id":"size","Size":-1}"#, #"{"Id":"overflow","Size":9223372036854775808}"#]
        check((await load(item(invalid + [b]))).0.map(\.editionID) == ["v2"], "missing IDs, discs and bad sizes do not lose siblings")
        let echoed = #"{"Id":"v3","Name":"synthetic-secret-token","Path":"/home/synthetic-secret-token.mkv","MediaStreams":[{"Type":"Video","Profile":"synthetic-secret-token"}]}"#
        let protected = #"{"Id":"v4","RequiredHttpHeaders":{"X-Proof":"synthetic-secret-token"}}"#
        let (safe, refused) = await load(item([echoed, protected]))
        check(refused && safe.count == 1 && safe[0].editionName == nil && safe[0].fileName == nil &&
              safe[0].formatDetails.isEmpty, "no imported header authority or secret in edition facts")
        let wrong = item([a], extra: #","ProductionYear":2026"#).replacingOccurrences(of: "tt1234567", with: "tt7654321")
        ServerFixture.reset()
        ServerFixture.edit { $0.payload = wrong }
        check(await find().isEmpty && ServerFixture.edit { $0.requests.count == 2 }, "title fallback cannot contradict known provider identity")
        ServerFixture.reset()
        ServerFixture.edit { $0.payload = wrong.replacingOccurrences(of: #""Imdb":"tt7654321""#, with: #""Tmdb":"999""#) }
        let conflict = await MediaServerCoordinator.shared.find(imdb: "tmdb:11", season: nil, episode: nil,
                                                                 title: "Fixture", year: 2026)
        check(conflict.isEmpty && ServerFixture.edit { $0.requests.count == 1 &&
            $0.requests[0].url?.query?.contains("AnyProviderIdEquals=tmdb.11") == true },
            "TMDB-only server lookup cannot retry by the same title with a conflicting id")
        var other = record
        other.kind = .emby
        store.add(other, token: token)
        await checkParts()
        let (emby, _) = await load(item([b, a]))
        check(emby.count == 2 && emby[1].streamURL.query?.contains("mediaSourceId=v2") == true &&
              emby[1].streamURL.query?.contains("api_key=") == true, "Emby retains its selected legacy transport")
        other.kind = .plex
        store.add(other, token: token)
        let one = #"{"id":11,"width":1920,"height":800,"videoResolution":"1080","Part":[{"id":51,"key":"/library/parts/51/1/file.mkv","size":500}]}"#
        let two = #"{"id":12,"Part":[{"id":52,"key":"/library/parts/52/1/file.mp4"}]}"#
        let split = #"{"id":13,"Part":[{"key":"/library/parts/61/1/file.mkv"},{"key":"/library/parts/62/1/file.mkv"},{"key":"/library/parts/63/1/file.mkv"}]}"#
        func plex(_ versions: [String]) -> String {
            #"{"MediaContainer":{"Metadata":[{"ratingKey":"72","title":"Fixture","type":"movie","editionTitle":"Cinema","Guid":[{"id":"imdb://tt1234567"}],"Media":[\#(versions.joined(separator: ","))]}]}}"#
        }
        ServerFixture.reset()
        let leaf = await MediaServerCoordinator.shared.find(imdb: "tt1234567", season: 1, episode: 1, title: "Show", year: nil)
        check(leaf.map(\.itemId) == ["102"] && ServerFixture.edit { $0.requests.count == 2 },
              "canonical scalar Plex GUID resolves only the matching parent")
        let stack = #"{"id":50,"duration":12000,"container":"mp4","Part":[{"id":51,"index":0,"key":"/library/parts/51/1/file.mp4","size":17,"duration":3000},{"id":56,"index":1,"key":"/library/parts/56/2/file.mp4","size":17,"duration":5000},{"id":54,"index":2,"key":"/library/parts/54/1/file.mp4","size":17,"duration":4000}]}"#
        let sibling = #"{"id":77,"Part":[{"id":78,"key":"/library/parts/78/1/file.mkv"}]}"#
        let heights: [(String, Int?)] = [
            ("1440", 1440), ("576", 576), ("540", 540), ("2160", 2160), ("360", 360),
            ("4K", 2160), ("1080", 1080), ("720", 720), ("480", 480),
            ("0", nil), ("+1080", nil), ("2160p", nil), ("1e3", nil), ("21600", nil),
            ("81985529216486895", nil), ("576 ", nil), ("SD", nil)
        ]
        for (label, expected) in heights {
            let field = "\"videoResolution\":\"\(label)\",\"Part\":"
            let versions = [sibling, stack].map { $0.replacingOccurrences(of: "\"Part\":", with: field) }
            let (matches, _) = await load(plex(versions))
            check(matches.count == 2 && matches.allSatisfy { $0.resolution == expected },
                  "Plex single and split edition resolution label \(label)")
        }
        let cropped = one.replacingOccurrences(of: "\"1080\"", with: "\"2160\"")
        check(await load(plex([cropped])).0.first?.resolution == 1080,
              "Plex prefers observed dimensions to a conflicting quality label")
        let (joined, dropped) = await load(plex([sibling, stack]))
        check(!dropped && joined.map(\.editionID) == ["50","77"] && joined.first?.durationMS == 12000 &&
              joined.first?.sizeBytes == 51 && joined.first?.originalPart == nil &&
              joined.first?.editionDigest != nil && joined.first?.streamURL.absoluteString.contains(token) == false,
              "Plex offers one ordered three-file edition alongside a separate valid version")
        check(joined.first?.playbackRoute?.scheme == "vortx-plex" && ServerFixture.edit { $0.wire.isEmpty },
              "multipart discovery mints one bound logical route without opening any part")
        func fetch(_ lease: PlexMultipartGrant.Lease, _ output: Output) async throws {
            guard let local = lease.url, let reader = gateway.bufferedFileForFixture(local) else { throw URLError(.badURL) }
            try await reader.stream({ true })(.init(url: local, headers: ["Range": "bytes=2-4"]),
                { await output.accept($0) }, { await output.append($0) })
        }
        guard let route = joined.first?.playbackRoute, let grant = PlexMultipartGrant.resolve(route),
              let middle = grant.open(1), let firstURL = middle.url else { throw URLError(.badURL) }
        #if PLEX_MULTIPART_FIXTURES
        PlexMultipartPlaybackTests.run(route)
        #endif
        let bytes = Output()
        try await fetch(middle, bytes)
        let served = await bytes.head
        check(await bytes.data.count == 3 && served?.headers["etag"] == nil && served?.headers["set-cookie"] == nil &&
              ServerFixture.edit { $0.wire.count == 1 && $0.wire[0].contains("/library/parts/56/2/file.mp4 HTTP/1.1") &&
                  $0.wire[0].contains("X-Plex-Token: " + token) && $0.wire[0].contains("Range: bytes=2-4") },
              "one exact credential-free player URL forwards only the authorized middle range")
        middle.close()
        check(gateway.bufferedFileForFixture(firstURL) == nil && !middle.current, "the previous part URL dies on close")
        guard let second = grant.open(1) else { throw URLError(.badURL) }
        ServerFixture.edit { $0.partEntity = "replacement" }
        do { try await fetch(second, Output()); check(false, "accepted a different part entity") }
        catch { check(grant.open(2) == nil, "a changed part validator retires the complete edition") }
        for failure in [302, 403, 416, -1, -2] {
            let copy = await load(plex([stack])).0.first?.playbackRoute.flatMap { PlexMultipartGrant.resolve($0) }
            guard let copy, let lease = copy.open(0) else { throw URLError(.badURL) }
            ServerFixture.edit {
                if failure > 0 { $0.status = failure }
                $0.wrongTotal = failure == -1
                $0.revokeOnChunk = failure == -2
            }
            let blocked = Output()
            do { try await fetch(lease, blocked); check(false, "unverified part served") }
            catch {
                check(await blocked.data.isEmpty && copy.open(1) == nil && ServerFixture.edit { $0.wire.count == 1 },
                      "a rejected, inconsistent or revoked part cannot yield bytes or continue")
            }
        }
        let aliasEdition = #"{"id":"050","Part":[{"id":66,"key":"/library/parts/66/1/file.mp4"}]}"#
        let conflicting = await load(plex([stack, aliasEdition, sibling]))
        check(conflicting.0.map(\.editionID) == ["77"], "a padded media ID also counts as an edition claim")
        let format = await load(plex([stack])).0.first?.playbackRoute.flatMap { PlexMultipartGrant.resolve($0) }
        guard let format, let formatLease = format.open(0) else { throw URLError(.badURL) }
        ServerFixture.edit { $0.partType = #"video/mp4; codecs="avc1.42,mp4a.40""# }
        try await fetch(formatLease, Output())
        ServerFixture.edit { $0.partType = "video/mp4; param=x, text/html" }
        let contradictory = Output()
        try? await fetch(formatLease, contradictory)
        let contradictoryBytes = await contradictory.data
        let omittedRoute = await load(plex([stack])).0.first?.playbackRoute.flatMap { PlexMultipartGrant.resolve($0) }
        _ = await load(plex([sibling]))
        let emptyRoute = await load(plex([stack])).0.first?.playbackRoute.flatMap { PlexMultipartGrant.resolve($0) }
        _ = await load(plex([]))
        check(omittedRoute?.current == false && emptyRoute?.current == false,
              "a matched item with omitted or empty versions revokes disappeared assemblies")
        check(contradictoryBytes.isEmpty && !format.current, "only a single video type reaches the decoder")
        for playlist in ["video/x-mpegurl", "video/dash+xml"] {
            let candidate = await load(plex([stack])).0.first?.playbackRoute.flatMap { PlexMultipartGrant.resolve($0) }
            guard let candidate, let lease = candidate.open(0) else { throw URLError(.badURL) }
            ServerFixture.edit { $0.partType = playlist }
            let rejected = Output()
            try? await fetch(lease, rejected)
            check(await rejected.data.isEmpty && !candidate.current, "a playlist cannot enter a multipart original")
        }
        let previous = await load(plex([stack])).0.first?.playbackRoute
        let changed = await load(plex([stack.replacingOccurrences(of: "/56/2/", with: "/56/8/")]))
        check(changed.0.first?.editionDigest != joined.first?.editionDigest &&
              previous.flatMap { PlexMultipartGrant.resolve($0) } == nil,
              "a replacement middle file revokes the whole saved position")
        let asSingle = one.replacingOccurrences(of: #""id":11"#, with: #""id":50"#)
        let stale = changed.0.first?.playbackRoute.flatMap { PlexMultipartGrant.resolve($0) }
        let singleEdition = await load(plex([asSingle]))
        check(singleEdition.0.map(\.editionID) == ["50"] && stale != nil && stale?.open(1) == nil,
              "a single original supersedes an old assembly with the same media ID")
        ServerFixture.reset()
        ServerFixture.edit { $0.payload = plex([stack]); $0.hold = true }
        let earlier = Task { await find() }
        try await wait { ServerFixture.edit { $0.held != nil } }
        let pending = ServerFixture.edit { state in state.hold = false; return state }
        let replacement = await load(plex([stack.replacingOccurrences(of: "/56/2/", with: "/56/9/")]))
        pending.held?.respond(pending)
        let late = await earlier.value
        check(late.isEmpty && replacement.0.first?.playbackRoute.flatMap { PlexMultipartGrant.resolve($0) } != nil,
              "a delayed old response cannot revoke a newer edition or mint an obsolete route")
        for broken in [stack.replacingOccurrences(of: "\"index\":1", with: "\"index\":2"),
                       stack.replacingOccurrences(of: "\"index\":1,", with: ""),
                       stack.replacingOccurrences(of: "/56/2/", with: "/56//"),
                       stack.replacingOccurrences(of: "/56/2/", with: "/51/2/"),
                       stack.replacingOccurrences(of: "12000", with: "11000"),
                       stack.replacingOccurrences(of: "\"id\":56", with: "\"id\":56,\"accessible\":false"),
                       stack.replacingOccurrences(of: "\"size\":17", with: "\"size\":9223372036854775807"),
                       stack.replacingOccurrences(of: "\"duration\":5000", with: "\"duration\":0"),
                       stack.replacingOccurrences(of: "/54/1/file.mp4", with: "/54/1/playlist.m3u8")] {
            let (remaining, missing) = await load(plex([broken, sibling]))
            check(missing && remaining.map(\.editionID) == ["77"], "an invalid split cannot hide a valid sibling")
        }
        check((await load(plex([one, stack, sibling]))).0.map(\.editionID) == ["77"],
              "a complete split and a different edition cannot claim the same part")
        let truncated = one.replacingOccurrences(of: #""Part""#, with: #""partCount":2,"Part""#)
        let padded = #"{"id":99,"Part":[{"id":"051"}]}"#
        let aliases = await load(plex([padded, one, sibling]))
        let incomplete = await load(plex([truncated, sibling]))
        check(aliases.0.map(\.editionID) == ["77"] && incomplete.0.map(\.editionID) == ["77"],
              "padded claims and an explicit incomplete part count withdraw only the affected originals")
        let corruptMedia = #"{"id":"11","Part":[{"size":9223372036854775808}]}"#
        check((await load(plex([corruptMedia, one, two]))).0.map(\.editionID) == ["12"],
              "Plex numeric and string ids still collide after a malformed body")
        let known = #""Guid":[{"id":"imdb://tt1234567"}]"#
        for identity in [#""guid":"IMDB://tt7654321""#,
                         #""Guid":[{"id":"iMdB://tt7654321"}]"#,
                         #""guid":"imdb://tt7654321","Guid":[{"id":"imdb://tt1234567"}]"#,
                         #""Guid":[{"id":"imdb://tt1234567"},{"id":"IMDB://tt7654321"}]"#] {
            ServerFixture.reset()
            let payload = plex([one]).replacingOccurrences(of: known, with: #""year":2026,"# + identity)
            ServerFixture.edit { $0.payload = payload }
            check(await find().isEmpty && ServerFixture.edit { $0.requests.count == 2 },
                  "contradictory provider evidence cannot enter by exact match or title fallback")
        }
        let canonical = plex([one]).replacingOccurrences(of: known, with: #""guid":"ImDb://tt1234567""#)
        check((await load(canonical)).0.map(\.editionID) == ["11"], "Plex scalar GUID with mixed-case namespace")
        ServerFixture.reset()
        let otherMovie = plex([one]).replacingOccurrences(of: known, with: #""year":2026,"guid":"tmdb://22""#)
        ServerFixture.edit { $0.payload = otherMovie }
        let mismatch = await MediaServerCoordinator.shared.find(imdb: "tmdb:11", season: nil, episode: nil,
                                                                 title: "Fixture", year: 2026)
        check(mismatch.isEmpty && ServerFixture.edit { $0.requests.count == 1 }, "Plex TMDB mismatch cannot retry by title")
        let duplicate = one.replacingOccurrences(of: #""id":11"#, with: #""id":99"#)
        check((await load(plex([one, duplicate, two]))).0.map(\.editionID) == ["12"],
              "two Plex media ids cannot claim the same physical part as different editions")
        let splitAlias = #"{"id":13,"Part":[{"id":61,"key":"/library/parts/61/1/file.mkv"},{"id":51,"key":"/library/parts/51/1/file.mkv"}]}"#
        let malformedAlias = #"{"Part":[{"id":61},{"key":"/library/parts/51/1/file.mkv","size":9223372036854775808}]}"#
        for pieces in [splitAlias, malformedAlias] {
            let result = await load(plex([one, pieces, two]))
            check(result.0.map(\.editionID) == ["12"] && result.1,
                  "a standalone alias of a split part is withheld even when the split copy is invalid")
        }
        let timed = one.replacingOccurrences(of: #""size":500"#, with: #""size":500,"duration":61000"#)
        let timedHit = await load(plex([timed]))
        let replaced = await load(plex([timed.replacingOccurrences(of: "/51/1/", with: "/51/2/")]))
        check(timedHit.0.first?.editionDigest?.count == 64 && timedHit.0.first?.durationMS == 61000 &&
              timedHit.0.first?.editionDigest != replaced.0.first?.editionDigest,
              "Plex binds the actual part duration and exact replacement path")
        let permittedShape = one.replacingOccurrences(of: #""id":11"#,
            with: #""id":11,"duration":100,"container":"mkv""#)
        for level in [#""ratingKey":"72""#, #""id":11"#, #""id":51"#] {
            let denied = plex([permittedShape]).replacingOccurrences(of: level, with: level + #","canDownload":false"#)
            let candidate = await load(denied)
            check(candidate.0.count == 1 && candidate.0.first?.originalDownloadAllowed == false,
                  "Plex download refusal survives discovery without hiding playback")
        }
        let (copies, ignored) = await load(plex([split, two, one]))
        check(copies.map(\.editionID) == ["11", "12"] && ignored &&
              copies[0].streamURL.path.hasSuffix("/51/1/file.mkv") &&
              copies[1].streamURL.path.hasSuffix("/52/1/file.mp4") &&
              copies[0].editionName == "Cinema" && copies[0].resolution == 1080,
              "Plex exact cut and part are preserved across a multi-part alternative")
        check((await load(plex([split]))).0.isEmpty, "split movie never becomes three selectable copies")
        check((await load(plex([#"{"id":14,"Part":[{"id":53,"key":"/library/parts/54/1/file.mp4"}]}"#, two]))).0.map(\.editionID) == ["12"],
              "conflicting part identity rejected")
        let badParts = [
            #"{"id":21,"Part":[{"id":2,"key":"/library/parts/2/3/file.mp4","accessible":false}]}"#,
            #"{"id":22,"Part":[{"id":2,"key":"/library/parts/2/3/file.mp4?query=x"}]}"#,
            #"{"id":23,"Part":[{"id":2,"key":"/library/parts/2/3/file.iso"}]}"#,
            #"{"id":24,"Part":[{"key":"/library/parts/2/3/file.mp4"}]}"#,
            #"{"id":25,"bitrate":9223372036854775807,"Part":[{"id":2,"key":"/library/parts/2/3/file.mp4"}]}"#
        ]
        check((await load(plex(badParts + [one]))).0.map(\.editionID) == ["11"],
              "inaccessible, query, disc, missing identity and overflowing rate rejected independently")
        for _ in 0..<100 {
            let versions = (await load(plex([one, split, two].shuffled()))).0
            check(versions == copies, "stable ordered editions and exact routes after shuffle")
        }
    }

    #if MEDIA_SERVER_SOURCE_FIXTURES
    static func progressive(_ record: MediaServerRecord) async throws {
        var slow = record
        slow.id = UUID()
        slow.urls = [base + "/slow"]
        let target = SourceIndexIdentity.mediaServerTarget(metaID: "tt1234567")!
        let fastPath = "/home/Items", slowPath = "/home/slow/Items"
        var samples = [Double]()
        for iteration in 0..<20 {
            ServerFixture.reset()
            store.add(slow, token: token)
            store.servers.append(record)
            ServerFixture.edit { $0.waitingFor = [slowPath, fastPath] }
            let source = MediaServerSource()
            let start = ProcessInfo.processInfo.systemUptime
            source.refresh(imdb: "tt1234567", title: "Fixture", publicationTarget: target)
            try await wait { ServerFixture.edit { $0.waiting.count == 2 } }
            let held = ServerFixture.edit { $0 }
            try await Task.sleep(for: .milliseconds(100))
            held.waiting[fastPath]?.respond(held)
            while source.groups.isEmpty && ProcessInfo.processInfo.systemUptime - start < 0.3 {
                try await Task.sleep(for: .milliseconds(2))
            }
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            guard let first = source.groups.first?.streams.first, first.vortxProvider == record.id.uuidString else {
                print("FAIL the fast manual copy is missing while the other server is stalled")
                exit(1)
            }
            samples.append(elapsed)
            check(source.admits(first, for: target) && source.settlementState(for: target) == .pending &&
                  source.settledGroups.isEmpty && source.messages(for: target).map(\.server) == [slow.id],
                  "the exact manual row is live without settling the automatic chooser")
            if iteration == 0 { try await Task.sleep(for: .milliseconds(4900)) }
            held.waiting[slowPath]?.respond(held)
            try await wait { source.settlementState(for: target) == .terminal }
            check(source.groups.map(\.id) == [slow, record].map { "mediaserver:\($0.id.uuidString)" } &&
                  source.groups[0].addon != source.groups[1].addon && source.admits(first, for: target),
                  "late response restores configured order without replacing a live tap or aliasing two servers")
        }
        print("manual first row p95 ms \(Int(samples.sorted()[18])) across \(samples.count) runs")
        check(samples.sorted()[18] < 300, "early manual response meets the latency budget")
        typealias Stage = MediaServerCoordinator.Stage
        let replies: [(Int, String?, Stage)] = [
            (401, nil, .reconnect), (403, nil, .denied), (405, nil, .unsupported), (501, nil, .unsupported),
            (404, nil, .unavailable), (408, nil, .unavailable), (429, nil, .unavailable), (500, nil, .unavailable),
            (502, nil, .unavailable), (503, nil, .unavailable), (504, nil, .unavailable), (302, nil, .unavailable),
            (200, "", .malformed), (200, "not json", .malformed), (200, "{}", .malformed), (200, "null", .malformed),
            (200, #"{"Items":null}"#, .malformed), (200, #"{"Items":42}"#, .malformed),
            (200, #"{"Items":[null]}"#, .malformed), (200, #"{"Items":"bad"}"#, .malformed),
            (200, #"{"Items":[]}"#, .empty),
        ]
        for (code, body, expected) in replies {
            ServerFixture.reset()
            store.add(record, token: token)
            ServerFixture.edit { $0.status = code; $0.payload = body }
            let source = MediaServerSource()
            source.refresh(imdb: "tt1234567", title: "Fixture", publicationTarget: target)
            try await wait { source.settlementState(for: target) == .terminal }
            let notices = source.messages(for: target)
            check(notices.count == 1 && notices.first?.stage == expected && source.groups.isEmpty &&
                  store.servers[0].needsReauth == (expected == .reconnect) &&
                  ServerFixture.edit { $0.requests.count == (expected == .empty ? 2 : 1) },
                  "only a clean miss permits the title fallback, status \(code) \(expected)")
        }
        ServerFixture.reset()
        store.add(slow, token: token)
        store.servers.append(record)
        ServerFixture.edit { $0.waitingFor = [slowPath] }
        let source = MediaServerSource()
        source.refresh(imdb: "tt1234567", title: "Fixture", publicationTarget: target)
        try await wait { !source.groups.isEmpty && ServerFixture.edit { $0.waiting[slowPath] != nil } }
        let displayed = source.groups[0].streams[0]
        var delayed = ServerFixture.edit { state in state.waitingFor = []; return state }
        delayed.status = 503
        delayed.waiting[slowPath]?.respond(delayed)
        try await wait { source.settlementState(for: target) == .terminal }
        let failed = source.messages(for: target)[0]
        check(failed.canRetry && failed.server == slow.id && source.admits(displayed, for: target),
              "an unavailable server preserves its healthy sibling")
        source.retry(failed, for: target)
        source.retry(failed, for: target)
        check(source.settlementState(for: target) == .pending && source.admits(displayed, for: target),
              "a manual retry keeps existing taps and reopens the settlement barrier")
        try await wait { source.settlementState(for: target) == .terminal }
        source.retry(failed, for: target)
        check(source.messages(for: target).isEmpty && source.settledGroups.count == 2 &&
              source.admits(displayed, for: target) &&
              ServerFixture.edit { $0.requests.count == 3 && $0.requests.last?.url?.path == slowPath },
              "recovery touches the failed server once and an old retry cannot run again")

        MediaServerOwner.current?.expired(slow.id)
        guard source.messages(for: target).first?.stage == .reconnect,
              source.admits(displayed, for: target) else {
            print("FAIL a different page's login refusal must replace a ready status without losing healthy taps")
            exit(1)
        }
        source.clearResults()
        source.refresh(imdb: "tt1234567", title: "Fixture", publicationTarget: target)
        check(source.messages(for: target).first?.stage == .reconnect && source.groups.count == 1 &&
              ServerFixture.edit { $0.requests.count == 3 },
              "a cached page shows the same reconnect reason without requesting links")
        store.add(slow, token: token)
        store.servers.append(record)
        source.invalidateCache()
        ServerFixture.reset()
        ServerFixture.edit { $0.waitingFor = [slowPath] }
        source.refresh(imdb: "tt1234567", title: "Fixture", publicationTarget: target)
        try await wait { !source.groups.isEmpty && ServerFixture.edit { $0.waiting[slowPath] != nil } }
        delayed = ServerFixture.edit { $0 }
        delayed.status = 401
        store.add(record, token: token)
        store.servers.append(slow)
        delayed.waiting[slowPath]?.respond(delayed)
        try await wait { source.groups.isEmpty }
        check(source.messages(for: target).isEmpty && !source.admits(displayed, for: target) &&
              store.servers.allSatisfy { !$0.needsReauth }, "replaced login rejects a late denial and all prior taps")
        ServerFixture.reset()
        var plex = record
        plex.kind = .plex
        store.add(plex, token: token)
        ServerFixture.edit { $0.payload = "{}" }
        source.refresh(imdb: "tt1234567", title: "Fixture", publicationTarget: target)
        try await wait { source.settlementState(for: target) == .terminal }
        guard source.messages(for: target).first?.stage == .malformed && ServerFixture.edit({ $0.requests.count }) == 1 else {
            print("FAIL a missing Plex container is a malformed reply, never an empty search")
            exit(1)
        }
        ServerFixture.reset()
    }
    #endif

    static func main() async throws {
        let record = MediaServerRecord(name: "Fixture", kind: .jellyfin, urls: [base], userId: "user1")
        #if SERVER_LIBRARY_FIXTURES
        try await library(record)
        #endif
        try await link()
        try await catalogue(record)
        await boundedRecentlyAdded(record)
        try await posterAdmission(record)
        try await cachedRefusals(record)
        try await concurrent(record)
        try await play(record)
        try await pagedLookup(record)
        try await editions(record)
        #if MEDIA_SERVER_SOURCE_FIXTURES
        try await progressive(record)
        #endif
        #if SERVER_ORIGINAL_FIXTURES
        try await ServerOriginalTests.run()
        #endif
        print("PASS all \(checks) server checks")
    }
}

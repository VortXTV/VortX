// Add -D SERVER_ORIGINAL_FIXTURES, this file, OwnerHistoryExactJSON.swift, ServerOriginal.swift and
// ServerOriginalTransfer.swift and ServerOriginalArchive.swift to the standalone MediaServerAuthorizationTests fixture build.
#if SERVER_ORIGINAL_FIXTURES
import Foundation

final class ServerOriginalFixture: URLProtocol, @unchecked Sendable {
    struct Reply {
        var status = 200
        var type = "application/json"
        var body: String
        var length: Int?
        var location: String?
        var tag: String?
        var range: String?
        var encoding: String?
        var interrupted = false
        var suspendResponse = false
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var pending: [Reply] = []
    nonisolated(unsafe) private static var sent: [URLRequest] = []
    static func load(_ replies: [Reply]) { lock.withLock { pending = replies; sent = [] } }
    // Wait for the real file delegate to consume the prefix. Failing synchronously
    // lets URLSession drop undelivered data and exercises a zero-byte disconnect.
    nonisolated(unsafe) private static var held: ServerOriginalFixture?
    static var awaitingRelease: Bool { lock.withLock { held != nil } }
    static func disconnect(completed: Bool = false) {
        let delayed = lock.withLock { let value = held; held = nil; return value }
        guard let delayed else { preconditionFailure("No interrupted transfer in flight") }
        if completed { delayed.client?.urlProtocolDidFinishLoading(delayed) }
        else { delayed.client?.urlProtocol(delayed, didFailWithError: URLError(.networkConnectionLost)) }
    }
    static var requests: [URLRequest] { lock.withLock { sent } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let reply = Self.lock.withLock {
            Self.sent.append(request)
            return Self.pending.isEmpty ? Reply(status: 500, body: "") : Self.pending.removeFirst()
        }
        let body = Data(reply.body.utf8)
        var fields = ["Content-Type": reply.type, "Content-Length": String(reply.length ?? body.count)]
        fields["Location"] = reply.location
        fields["ETag"] = reply.tag
        fields["Content-Range"] = reply.range
        fields["Content-Encoding"] = reply.encoding
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: fields)!
        if let location = reply.location {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: location)!), redirectResponse: response)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if reply.interrupted || reply.suspendResponse { Self.lock.withLock { precondition(Self.held == nil); Self.held = self } }
        client?.urlProtocol(self, didLoad: body)
        if !reply.interrupted && !reply.suspendResponse {
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

@MainActor enum ServerOriginalTests {
    static func run() async throws {
        let base = "https://media.fixture.invalid/tenant"
        let key = "/library/parts/102/1700000000/file.mkv"
        let token = "private-fixture-key"
        let user = String(repeating: "c", count: 32)
        let group = String(repeating: "a", count: 32)
        let alternate = String(repeating: "b", count: 32)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("chosen.part")
        func candidate(_ kind: MediaServerKind, _ count: Int, allowed: Bool? = true) -> ServerOriginal? {
            let config = MediaServerConfig(kind: kind, baseURL: base, apiKey: token, userId: kind == .plex ? "" : user)
            let item = kind == .plex ? "1" : kind == .emby ? "77" : group
            let source = kind == .plex ? "52" : kind == .emby ? "77" : alternate
            let url = kind == .plex ? "\(base)\(key)?X-Plex-Token=\(token)" :
                "\(base)/Videos/\(item)/stream?static=true&mediaSourceId=\(source)&container=mkv" +
                (kind == .emby ? "&api_key=\(token)" : "")
            let hit = MediaServerHit(kind: kind, itemId: item, name: "Fixture", type: "movie", container: "mkv",
                resolution: 1080, streamURL: URL(string: url)!, serverId: config.id, serverName: "Fixture",
                sizeBytes: 8, fileName: nil, editionID: source, editionName: nil, durationMS: 6000,
                externalSubtitleCount: 0, formatDetails: [])
                .boundEdition(token: token, user: config.userId, part: kind == .plex ? "102" : source,
                              version: kind == .plex ? nil : "revision", count: count, ticks: 60000000, canDownload: allowed)
            return ServerOriginal(hit: hit, config: config, season: nil, episode: nil)
        }
        func media(_ id: String) -> String {
            #"{"Id":"\#(id)","Size":8,"Container":"mkv","RunTimeTicks":60000000}"#
        }
        func item(_ id: String, _ files: [String]) -> String {
            #"{"Items":[{"Id":"\#(id)","Type":"Movie","Etag":"revision","CanDownload":true,"MediaSources":[\#(files.joined(separator: ","))]}]}"#
        }
        guard let jelly = candidate(.jellyfin, 2), let emby = candidate(.emby, 1), let plex = candidate(.plex, 2, allowed: nil)
        else { fatalError("Missing eligible file") }
        precondition(candidate(.plex, 2, allowed: false) == nil)
        precondition(candidate(.emby, 2) == nil && candidate(.jellyfin, 2, allowed: nil) == nil)
        precondition(candidate(.emby, 1, allowed: false) == nil && candidate(.jellyfin, 1) == nil)
        let parent = item(group, [media(alternate), media(group)])
        let child = item(alternate, [media(alternate)])
        let pms = #"{"MediaContainer":{"size":1,"Metadata":[{"type":"movie","ratingKey":"1","Media":[{"id":51,"Part":[{"id":101}]},{"id":52,"container":"mkv","duration":6000,"Part":[{"id":102,"key":"\#(key)","size":8}]}]}]}}"#
        precondition(jelly.matches(Data(parent.utf8), at: 0) && jelly.matches(Data(child.utf8), at: 1))
        precondition(!jelly.matches(Data(parent.utf8), at: 1))
        precondition(!jelly.matches(Data(item(group, [media(alternate), media(alternate.uppercased())]).utf8), at: 0))
        for (before, after) in [("true", "false"), ("true", "\"true\""),
            ("revision", "different"), ("60000000", "60000001"), ("\"Size\":8", "\"Size\":9"),
            ("\"CanDownload\":true", "\"CanDownload\":false,\"CanDownload\":true")] where parent.contains(before) {
            precondition(!jelly.matches(Data(parent.replacingOccurrences(of: before, with: after).utf8), at: 0))
        }
        precondition(emby.matches(Data(item("77", [media("77")]).utf8), at: 0))
        precondition(emby.download.value(forHTTPHeaderField: "X-Emby-Token") == token)
        precondition(plex.matches(Data(pms.utf8), at: 0))
        for alias in [#""id":101,"key":"\#(key)""#, #""id":"0102""#, #""id":101,"key":"/library/parts/0102/1/file.mkv""#] {
            let changedSibling = pms.replacingOccurrences(of: #""id":101"#, with: alias)
            precondition(!plex.matches(Data(changedSibling.utf8), at: 0), "an unrelated version now claims the selected file")
        }
        for level in [#""ratingKey":"1""#, #""id":52"#, #""id":102"#] {
            let denied = pms.replacingOccurrences(of: level, with: level + #","canDownload":false"#)
            precondition(!plex.matches(Data(denied.utf8), at: 0))
        }
        for (before, after) in [("1700", "1800"), ("101", "102"), ("6000", "6001"), ("\"size\":8", "\"size\":9")] {
            precondition(!plex.matches(Data(pms.replacingOccurrences(of: before, with: after).utf8), at: 0))
        }
        typealias Reply = ServerOriginalFixture.Reply
        precondition(jelly.supportsResume && emby.supportsResume && !plex.supportsResume)
        for tag in [nil, "", "plain", "\"\"", #"W/"part""#, #""one", "two""#, "\"bad\r\nvalue\"",
                    "\"" + String(repeating: "x", count: 300) + "\""] as [String?] {
            precondition(ServerOriginal.validator(tag) == nil)
        }
        precondition(ServerOriginal.validator(#""strong-v1""#)?.count == 64)
        let good = Reply(type: "video/x-matroska", body: "abcdefgh")
        for (selected, pages, endpoint) in [
            (jelly, [parent, child], "/Items/\(alternate)/Download"),
            (emby, [item("77", [media("77")])], "/Items/77/Download"),
            (plex, [pms], key + "?download=1")
        ] {
            ServerOriginalFixture.load(pages.map { Reply(body: $0) } + [good])
            try await selected.transfer(to: file, current: { true }, progress: { _ in })
            let saved = try Data(contentsOf: file)
            precondition(saved == Data(good.body.utf8))
            let requests = ServerOriginalFixture.requests
            precondition(requests.count == pages.count + 1 && requests.last?.url?.absoluteString == base + endpoint)
            precondition(requests.allSatisfy { $0.url?.absoluteString.contains(token) == false && $0.httpMethod == "GET" })
            try FileManager.default.removeItem(at: file)
        }
        for reply in [Reply(status: 403, body: "denied"), Reply(status: 401, body: "login"),
                      Reply(status: 302, body: "", location: "https://foreign.fixture.invalid/"),
                      Reply(type: "text/html", body: "abcdefgh"), Reply(type: "video/mp4", body: "abcdefgh", length: 7)] {
            ServerOriginalFixture.load([Reply(body: pms), reply])
            do {
                try await plex.transfer(to: file, current: { true }, progress: { _ in })
                fatalError("Denied response opened a file")
            } catch let failure as ServerOriginalFailure {
                switch (reply.status, failure) {
                case (403, .denied), (401, .expired), (302, .changed), (200, .changed): break
                default: fatalError("Refusal was misclassified")
                }
            }
            precondition(!FileManager.default.fileExists(atPath: file.path))
            precondition(ServerOriginalFixture.requests.count == 2)
        }
        ServerOriginalFixture.load([Reply(body: parent), Reply(body: child.replacingOccurrences(of: "true", with: "false")), good])
        do {
            try await jelly.transfer(to: file, current: { true }, progress: { _ in })
            fatalError("The child item denied download")
        } catch {}
        precondition(ServerOriginalFixture.requests.count == 2 && !FileManager.default.fileExists(atPath: file.path))
        @MainActor final class Retired {
            var granted = true
            func admit() -> Bool {
                defer { granted = false }
                return granted
            }
        }
        let retired = Retired()
        ServerOriginalFixture.load([Reply(body: pms), good])
        do {
            try await plex.transfer(to: file, current: { retired.admit() }, progress: { _ in })
            fatalError("Retired owner could still open the file")
        } catch {}
        precondition(ServerOriginalFixture.requests.isEmpty, "Retired owner sent the metadata request")
        let viewer = String(repeating: "e", count: 64)
        let stranger = String(repeating: "f", count: 64)
        let archive = ServerOriginalArchive(root: root.appendingPathComponent("Offline", isDirectory: true))
        let copy = ServerSavedOriginal(id: UUID(), viewer: viewer, edition: jelly.edition, library: "tt1", video: "tt1",
            title: "Fixture", container: jelly.container, season: nil, episode: nil, resolution: 1080, version: 2,
            bytes: jelly.bytes, saved: Date())
        let stage = try archive.staging(copy)
        try Data("abcdefg".utf8).write(to: stage)
        do { _ = try archive.commit(copy, staging: stage); fatalError("Truncation passed") } catch {}
        try Data("abcdefgh".utf8).write(to: stage)
        let receipt = try archive.commit(copy, staging: stage)
        let reopened = ServerOriginalArchive(root: archive.root)
        precondition(reopened.copies(viewer: viewer) == [receipt] && reopened.copies(viewer: stranger).isEmpty)
        precondition(reopened.playback(id: copy.id, viewer: stranger) == nil)
        let encoded = try JSONEncoder().encode(receipt)
        let body = String(decoding: encoded, as: UTF8.self)
        precondition(!body.contains(base) && !body.contains(token) && !body.contains(group) && !body.contains(alternate))
        let url = reopened.playback(id: copy.id, viewer: viewer)!.1
        try Data("replaced".utf8).write(to: url, options: .atomic)
        precondition(reopened.playback(id: copy.id, viewer: viewer) == nil)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: root)
        precondition(reopened.copies(viewer: viewer).isEmpty)
        print("PASS offline receipts, exact size, owner, relaunch, eviction and replacement")
        print("PASS exact, separate, permissioned and bounded Apple file transfers")
        #if SERVER_ORIGINAL_APP_FIXTURES
        try await ServerOriginalAppTests.run(root: root, base: base, user: user, parent: parent, child: child)
        #endif
    }
}
#endif

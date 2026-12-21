// Run with -D MEDIA_SERVER_FIXTURES and the real MediaServerAuth.swift. All requests are intercepted.
#if !MEDIA_SERVER_FIXTURES
#error("Plex discovery tests require the offline fixture transport. Compile with -D MEDIA_SERVER_FIXTURES.")
#endif
import Foundation

enum MediaServerStore {
    static let deviceId = "fixture-device"
    static let plexClientIdentifier = "fixture-client"
}

enum MediaServerResolve {
    static func normalizedBase(_ value: String) -> String? { value }
}

final class ServerFixture: URLProtocol, @unchecked Sendable {
    struct State {
        var resources = ""
        var requests: [URLRequest] = []
        var active = 0
        var peak = 0
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var state = State()
    private var finished = false
    static func snapshot() -> State { lock.withLock { state } }
    static func reset(_ resources: String) { lock.withLock { state = State(resources: resources) } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private func finish() -> Bool {
        Self.lock.withLock {
            guard !finished else { return false }
            finished = true
            Self.state.active -= 1
            return true
        }
    }

    override func stopLoading() { _ = finish() }

    override func startLoading() {
        let resources = Self.lock.withLock {
            Self.state.requests.append(request)
            Self.state.active += 1
            Self.state.peak = max(Self.state.peak, Self.state.active)
            return Self.state.resources
        }
        let url = request.url!
        let host = url.host!
        if host == "plex.tv", resources == "offline" {
            if finish() { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)) }
            return
        }
        if host == "plex.tv" { reply(200, resources); return }
        let delay = host.hasPrefix("slow") ? 900 : host.hasPrefix("local") ? 80 : 25
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(delay)) { [self] in
            switch host {
            case "unreachable.invalid": reply(503, "{}")
            case "unrelated.invalid": reply(200, #"{"MediaContainer":{"machineIdentifier":"another"}}"#)
            case "invalid.invalid": reply(200, #"{"MediaContainer":{"machineIdentifier":1}}"#)
            case "relay.invalid": reply(200, #"<MediaContainer size="0" machineIdentifier="paired"/>"#)
            default: reply(200, #"{"MediaContainer":{"machineIdentifier":"paired"}}"#)
            }
        }
    }

    private func reply(_ code: Int, _ body: String) {
        guard finish() else { return }
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main
enum PlexDiscoveryTests {
    static func expect(_ ok: Bool, _ message: String) {
        if !ok { print("FAIL \(message)"); exit(1) }
        print("PASS \(message)")
    }

    static func resources(_ hosts: [String], id: String = "paired") -> String {
        let connections = hosts.map {
            #"{"uri":"https://\#($0).invalid","local":\#($0 == "local"),"relay":\#($0 == "relay")}"#
        }.joined(separator: ",")
        return #"{"name":"Home","provides":"server","clientIdentifier":"\#(id)","accessToken":"per-server","connections":[\#(connections)]}"#
    }

    static func discover() async throws -> [PlexServerCandidate] {
        try await MediaServerAuth.plexDiscoverServers(accountToken: "account-only")
    }

    static func main() async throws {
        let hosts = ["relay", "unrelated", "unreachable", "direct", "local", "invalid", "direct"]
        ServerFixture.reset("[" + resources(hosts) + "," + resources(["elsewhere"], id: "another") + "]")
        let found = try await discover()
        let snapshot = ServerFixture.snapshot()
        expect(found.count == 1 && found.first?.machineId == "paired" &&
               found.first?.urls == ["https://local.invalid", "https://direct.invalid", "https://relay.invalid"],
               "match the paired machine, reject unrelated and failed endpoints, and preserve preference order")
        expect(found.first?.accessToken == "per-server" && snapshot.requests.count == 8 &&
               snapshot.requests.first?.value(forHTTPHeaderField: "X-Plex-Token") == "account-only" &&
               snapshot.requests.dropFirst().allSatisfy {
                   $0.url?.path == "/identity" && $0.value(forHTTPHeaderField: "X-Plex-Token") == nil &&
                   $0.value(forHTTPHeaderField: "Authorization") == nil && $0.url?.query == nil
               }, "identity checks are anonymous and duplicate addresses are not probed twice")
        expect((2...4).contains(snapshot.peak), "use a bounded pool across all servers")
        ServerFixture.reset("[" + resources(["invalid", "unreachable", "unrelated"]) + "]")
        let refused = try await discover()
        expect(refused.isEmpty, "no unverified fallback when every reply is unusable")

        ServerFixture.reset("[" + resources(["direct"]).replacingOccurrences(of: "per-server", with: "account-only") + "]")
        let owner = try await discover()
        expect(owner.count == 1 && ServerFixture.snapshot().requests.last?.value(forHTTPHeaderField: "X-Plex-Token") == nil,
               "an explicit owner grant still uses anonymous verification")
        ServerFixture.reset("offline")
        do {
            _ = try await discover()
            expect(false, "a failed resource request must not produce a server choice")
        } catch MediaServerAuthError.network {
            expect(true, "a resource transport failure still has a viewer-facing error")
        }

        let many = ["local"] + (0..<32).map { "slow\($0)" }
        ServerFixture.reset("[" + resources(many) + "]")
        let started = ContinuousClock.now
        let partial = try await discover()
        expect(started.duration(to: .now) < .seconds(6) && ServerFixture.snapshot().requests.count < many.count &&
               partial.first?.urls.first == "https://local.invalid", "one budget retains early matches and cancels unfinished work")
        ServerFixture.reset("[" + resources(many) + "]")
        let task = Task { try await discover() }
        for _ in 0..<100 where ServerFixture.snapshot().requests.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        do {
            _ = try await task.value
            expect(false, "cancelled discovery must not publish candidates")
        } catch {
            expect(error is CancellationError || error as? MediaServerAuthError == .cancelled,
                   "cancellation stops discovery before it can select a server")
        }
    }
}

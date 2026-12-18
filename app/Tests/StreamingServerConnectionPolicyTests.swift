import Foundation
import os

private final class SettingsFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let moved = URL(string: "https://fixture.invalid/actual/settings")!
        precondition(url != moved, "a settings redirect must never be requested")
        let redirected = url.path.hasPrefix("/redirect/")
        let response = HTTPURLResponse(url: url.path.hasPrefix("/wrong/") ? moved : url,
                                       statusCode: redirected ? 302 : 200, httpVersion: nil,
                                       headerFields: redirected ? ["Location": moved.absoluteString] : nil)!
        if redirected {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: moved), redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"values":{}}"#.utf8))
        if url.path.hasPrefix("/huge/") {
            client?.urlProtocol(self, didLoad: Data(repeating: 32, count: 65_536))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main enum StreamingServerConnectionPolicyTests {
    static func main() async {
        typealias P = StreamingServerConnectionPolicy
        precondition(P.normalizedBase("  192.168.1.50:11470///\n") == "http://192.168.1.50:11470")
        precondition(P.normalizedBase("https://server.example/stremio/") == "https://server.example/stremio")
        precondition(P.normalizedBase("http://[::1]:11470/") != nil)
        for raw in ["", " ", "http://", "ftp://server.example", "https://server.example/#fragment", "http://server.example/?key=value"] {
            precondition(P.normalizedBase(raw) == nil, "invalid base: \(raw)")
        }
        precondition(P.accepts(statusCode: 200, body: Data(#"{"values":{},"options":{},"baseUrl":"http://fixture"}"#.utf8)))
        for body in ["<html>Welcome</html>", #"{"online":true}"#, #"{"values":null}"#, #"{"values":[]}"#] {
            precondition(!P.accepts(statusCode: 200, body: Data(body.utf8)))
        }
        precondition(!P.accepts(statusCode: 503, body: Data(#"{"values":{}}"#.utf8)))
        let settings = Data(#"{"values":{}}"#.utf8)
        let full = settings + Data(repeating: 32, count: 65_536 - settings.count)
        precondition(P.accepts(statusCode: 200, body: full))
        precondition(!P.accepts(statusCode: 200, body: full + Data([32])), "settings must fit the probe budget")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 2
        config.protocolClasses = [SettingsFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        for path in ["Media", "wrong", "huge", "redirect"] {
            let request = URLRequest(url: URL(string: "https://fixture.invalid/\(path)/settings")!)
            let ok = await P.probe(request, session: session)
            precondition(ok == (path == "Media"), "unexpected response for \(path)")
        }
        let request = URLRequest(url: URL(string: "https://fixture.invalid/Media/settings")!)
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let stale = await P.probe(request, session: session) {
            checks.withLock { count in count += 1; return count == 1 }
        }
        precondition(!stale && checks.withLock { $0 } == 2, "the listener changed during the request")
        let owner = P.StatusOwner()
        var published: [Bool] = []
        // A refresh after Save wins even if the older monitor returns a real failure later.
        await owner.refresh(current: { true }, check: {
            await owner.refresh(current: { true }, check: {
                await P.probe(request, session: session)
            }, publish: { published.append($0) })
            return false
        }, publish: { published.append($0) })
        var active = true
        await owner.refresh(current: { active }, check: {
            active = false
            return await P.probe(request, session: session, current: { false })
        }, publish: { published.append($0) })
        precondition(published == [true], "a retired result must not replace the newer server's status")
        let cancelled = await Task { @MainActor in
            await owner.refresh(current: { true }, check: {
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }, publish: { _ in preconditionFailure("a cancelled probe changed the badge") })
        }.value
        precondition(!cancelled)
        await owner.refresh(current: { true }, check: { false }, publish: { published.append($0) })
        precondition(published == [true, false], "the current listener may report offline")
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let server = try! String(contentsOf: app.appendingPathComponent("SourcesShared/StremioServer.swift"), encoding: .utf8)
        let view = try! String(contentsOf: app.appendingPathComponent("SourcesShared/ServerConfigView.swift"), encoding: .utf8)
        precondition(server.contains("return await respondsAsServer(\"\\(b)/settings\")"))
        precondition(server.contains("req.timeoutInterval = StreamingServerConnectionPolicy.timeoutSeconds"))
        precondition(server.contains("return await StreamingServerConnectionPolicy.probe(req, current: current)"))
        precondition(server.contains("isCustom == custom") && server.contains("nativeTransportBase) == endpoint"))
        for path in ["SourcesTV/SettingsView.swift", "SourcesiOS/iOSSettingsView.swift"] {
            let settings = try! String(contentsOf: app.appendingPathComponent(path), encoding: .utf8)
            precondition(settings.contains("StremioServer.refreshStatus(serverStatusOwner"))
            precondition(!settings.contains("await StremioServer.isOnline()"))
        }
        precondition(view.contains("probe(saveIfReachable: true)") && view.contains("probe(saveIfReachable: false)"))
        precondition(view.contains("guard trimmed == entered else { return }"))
        precondition(view.contains("guard probeGeneration == generation else { return }"))
        precondition(view.contains(".onDisappear { probeGeneration &+= 1 }"))
        precondition(!view.contains("trimmed.isEmpty ? StremioServer.base : trimmed"), "blank remote test must not validate embedded server")
        print("PASS streaming server: shared Test/Save/status contract, bounded exact endpoint, redirects, stale inputs, overlapping and cancelled status updates")
    }
}

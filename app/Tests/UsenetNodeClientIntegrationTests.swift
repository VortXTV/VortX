// Credential-free integration test for the native NZB capabilities/POST/key contract.
// Run from repository root: bash scripts/test-native-transport.sh

import Foundation
import os

private final class FakeNodeProtocol: URLProtocol, @unchecked Sendable {
    struct Answer: Sendable {
        var version: String?
        var status = 200
        var body = #"{"key":"node key&other=value#fragment"}"#
        var beforeReply: @Sendable () -> Void = {}
    }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var captured: URLRequest?
        var body: Data?
        var requests: [URLRequest] = []
        var answer = Answer()
    }
    private static let state = State()
    static func use(_ answer: Answer) {
        state.lock.withLock {
            state.answer = answer
            state.requests = []
            state.body = nil
        }
    }

    static func capturedRequest() -> (URLRequest?, Data?) { state.lock.withLock { (state.captured, state.body) } }
    static var controlRequests: [URLRequest] {
        state.lock.withLock { state.requests.filter { !$0.url!.path.hasSuffix("/cancel") } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body: Data?
        if let direct = request.httpBody { body = direct }
        else if let input = request.httpBodyStream {
            input.open(); defer { input.close() }
            var data = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
            while input.hasBytesAvailable {
                let read = input.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                data.append(buffer, count: read)
            }
            body = data
        } else { body = nil }
        let requestPath = request.url!.path
        Self.state.lock.withLock {
            Self.state.requests.append(request)
            // Cleanup is asynchronous. It must never replace the create payload under test.
            if requestPath == "/nzb/create" {
                Self.state.captured = request
                Self.state.body = body
            }
        }
        let status: Int
        let responseBody: String
        let answer = Self.state.lock.withLock { Self.state.answer }
        switch requestPath {
        case "/nzb/capabilities":
            status = 200
            let capabilities = #"{"version":1,"raw":true,"multipartYenc":true,"checksumsRequired":true,"archives":["rar4-store","rar5-store","7z-copy"],"operationCancellation":true,"operationIdFormat":"uuid","selection":{"fileIdx":true,"fileMustInclude":true,"episode":true,"fileIdxOrder":"nzb-media-or-archive-entry-order","regexSyntax":"bare-or-js-ims"}}"#
            if let version = answer.version {
                responseBody = String(capabilities.dropLast()) + #","segmentHealth":"# + version + "}"
            } else {
                responseBody = capabilities
            }
        case "/nzb/create":
            status = answer.status
            responseBody = answer.body
            answer.beforeReply()
        default:
            precondition(requestPath.hasSuffix("/cancel"), "Unexpected native control route")
            status = 204
            responseBody = ""
        }
        let data = Data(responseBody.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main @MainActor
private enum UsenetNodeClientIntegrationTests {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeNodeProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let created = try await UsenetNodeClient.createStream(
            base: "http://127.0.0.1:45678", nzbURLs: ["https://nzb.example/a.nzb", "https://nzb.example/b.nzb"],
            servers: ["nntps://user:pass@news.example:563/4"], session: session, timeout: 1,
            ownerIsCurrent: { true })
        defer { created.lease?.close() }
        let stream = created.url
        let (request, body) = FakeNodeProtocol.capturedRequest()
        guard request?.httpMethod == "POST", request?.url?.absoluteString == "http://127.0.0.1:45678/nzb/create",
              let body,
              let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              object["segmentHealth"] == nil,
              (object["nzbUrls"] as? [String])?.count == 2,
              (object["servers"] as? [String])?.count == 1,
              let lease = created.lease, !lease.isClosed,
              (object["operationId"] as? String) == lease.id, UUID(uuidString: lease.id) != nil,
              FakeNodeProtocol.controlRequests.map({ $0.url!.path }) == ["/nzb/capabilities", "/nzb/create"],
              FakeNodeProtocol.controlRequests.map(\.httpMethod) == ["GET", "POST"],
              stream.absoluteString == "http://127.0.0.1:45678/nzb/stream?key=node%20key%26other%3Dvalue%23fragment",
              URLComponents(url: stream, resolvingAgainstBaseURL: false)?.queryItems == [
                URLQueryItem(name: "key", value: "node key&other=value#fragment")
              ] else {
            throw NSError(domain: "UsenetNodeClientIntegration", code: 1)
        }
        print("PASS  injected native capability/leased POST/key contract follows dynamic local port")
        try await checkHealth(session)
    }

    private static func checkHealth(_ session: URLSession) async throws {
        let valid = String(repeating: "a", count: 32)
        func run(version: String? = "1", enabled: Bool = true, count: String? = "1", key: String? = valid,
                 extra: String = "", status: Int = 200, revoke: Bool = false, retire: Bool = false,
                 cancel: Bool = false, request: Bool = true, expected: [Int] = []) async throws {
            let active = OSAllocatedUnfairLock(initialState: enabled)
            let owner = OSAllocatedUnfairLock(initialState: true)
            let warnings = OSAllocatedUnfairLock(initialState: [Int]())
            let report = count.map { #","segmentHealth":{"missingParts":\#($0)}"# } ?? ""
            let body = #"{"key":\#(key.map { "\"\($0)\"" } ?? "null")\#(report)\#(extra)}"#
            let paused = AsyncStream<Void>.makeStream()
            let gate = DispatchSemaphore(value: 0)
            FakeNodeProtocol.use(.init(version: version, status: status, body: body, beforeReply: {
                if revoke { active.withLock { $0 = false } }
                if retire { owner.withLock { $0 = false } }
                if cancel {
                    paused.continuation.yield(())
                    precondition(gate.wait(timeout: .now() + 5) == .success)
                }
            }))
            let job = Task {
                try await UsenetNodeClient.createStream(
                    endpoint: .init(base: "http://127.0.0.1:45678"), nzbURLs: ["https://fixture.invalid/media"],
                    servers: [], session: session, timeout: 2, selection: .init(fileIdx: 1),
                    segmentHealth: .init(enabled: { active.withLock { $0 } }, warn: { n in warnings.withLock { $0.append(n) } },
                                         displayCurrent: { owner.withLock { $0 } }),
                    ownerIsCurrent: { owner.withLock { $0 } })
            }
            if cancel {
                for await _ in paused.stream { break }
                job.cancel()
                gate.signal()
            }
            let result = try? await job.value
            defer { result?.lease?.close() }
            let shouldOpen = (200...299).contains(status) && key?.isEmpty == false && !retire && !cancel
            precondition((result != nil) == shouldOpen, "warning must not change playback")
            let displayed = await MainActor.run {
                result.flatMap { $0.lease?.selectedMissingParts(for: $0.url) }
            }
            precondition(displayed == expected.first, "the legacy local display must use only negotiated selected evidence")
            guard let sent = FakeNodeProtocol.capturedRequest().1,
                  let object = try JSONSerialization.jsonObject(with: sent) as? [String: Any],
                  object["fileIdx"] as? Int == 1,
                  FakeNodeProtocol.controlRequests.map({ $0.url!.path }) == ["/nzb/capabilities", "/nzb/create"]
            else { throw NSError(domain: "Expected one negotiated create", code: 2) }
            let optIn = object["segmentHealth"] as? NSNumber
            let optedIn = optIn.map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false
            guard request ? optedIn : object["segmentHealth"] == nil,
                  warnings.withLock({ $0 == expected }) else {
                print("FAIL  selected media expected opt-in=\(request), warnings=\(expected.count), got opt-in=\(optedIn), warnings=\(warnings.withLock { $0.count })")
                exit(1)
            }
        }
        try await run(version: nil, request: false)
        try await run(enabled: false, request: false)
        for wrong in ["false", "true", "0", "-1", "2", "1.0", "\"1\"", "{}", "null",
                      #"1,"segmentHealth":1"#] {
            try await run(version: wrong, request: false)
        }
        print("PASS  legacy, disabled and unrelated capability versions omit the request field")
        try await run(expected: [1])
        try await run(count: "2147483647", expected: [2147483647])
        try await run(count: nil)
        for bad in ["false", "true", "0", "-1", "2147483648", "1.0", "1.5", "\"1\"", "[]", "{}", "null",
                    #"1,"complete":true"#, #"1,"missingParts":1"#] {
            try await run(count: bad)
        }
        try await run(key: nil)
        try await run(key: "")
        try await run(key: "opaque old key")
        try await run(extra: #","error":"selection_ambiguous""#)
        try await run(extra: #","segmentHealth":{"missingParts":1}"#)
        try await run(status: 422)
        try await run(status: 503)
        try await run(revoke: true)
        try await run(retire: true)
        try await run(cancel: true)
        print("PASS  positive counts only, malformed reports preserve playback, cancelled or stale warnings suppressed")
    }
}

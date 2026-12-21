import Foundation

/// Synthetic sender-only responses. All destinations are documentation addresses.
@main enum CastMediaProbeTests {
    private final class ProtocolStub: URLProtocol, @unchecked Sendable {
        struct Reply: Sendable {
            let code: Int
            let mime: String?
            let location: String?
            init(_ code: Int, _ mime: String? = nil, to: String? = nil) {
                self.code = code
                self.mime = mime
                self.location = to
            }
        }

        private static let lock = NSLock()
        private nonisolated(unsafe) static var replies: [Reply] = []
        private nonisolated(unsafe) static var requests: [URLRequest] = []

        static func reset(_ script: [Reply]) {
            lock.withLock {
                replies = script
                requests = []
            }
        }

        static var captured: [URLRequest] { lock.withLock { requests } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let reply = Self.lock.withLock {
                Self.requests.append(request)
                return Self.replies.isEmpty ? Reply(599) : Self.replies.removeFirst()
            }
            var headers = ["Access-Control-Allow-Origin": "*"]
            headers["Content-Type"] = reply.mime
            headers["Location"] = reply.location
            let response = HTTPURLResponse(url: request.url!, statusCode: reply.code,
                                           httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    static func main() async {
        let base = "https://192.0.2.10"
        var failures = 0
        func test(_ label: String, _ script: [ProtocolStub.Reply], _ expected: String?,
                  _ methods: [String], path: String = "/movie", target: String? = nil,
                  retireAfter: Int? = nil, observedVideo: Bool = false) async {
            ProtocolStub.reset(script)
            let probe = CastMediaProbe(selectedServer: nil, torrent: false, observedVideo: observedVideo) {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [ProtocolStub.self]
                return configuration
            }
            let url = URL(string: base + path)!
            let result = try? await probe.prepare(url) {
                retireAfter.map { ProtocolStub.captured.count < $0 } ?? true
            }
            let requests = ProtocolStub.captured
            let valid = result?.1 == expected && requests.compactMap(\.httpMethod) == methods &&
                (result == nil || result?.0.absoluteString == base + (target ?? path)) &&
                requests.allSatisfy {
                    $0.value(forHTTPHeaderField: "Cookie") == nil &&
                    $0.value(forHTTPHeaderField: "Authorization") == nil &&
                    $0.value(forHTTPHeaderField: "Range") == ($0.httpMethod == "GET" ? "bytes=0-0" : nil)
                }
            if !valid { failures += 1 }
            print(valid ? "PASS" : "FAIL", label)
        }
        let head = ["HEAD"], fallback = ["HEAD", "GET"]
        await test("Direct MP4", [.init(200, "video/mp4")], "video/mp4", head, path: "/a.mp4")
        await test("Extensionless WebM", [.init(200, "video/webm")], "video/webm", head)
        for legacy in ["audio/x-mpegurl", "Audio/MPEGURL; charset=utf-8"] {
            await test("Video playlist with legacy type", [.init(200, legacy)], "application/x-mpegurl",
                       head, path: "/video.M3U8", observedVideo: true)
            await test("Extensionless video playlist", [.init(405), .init(206, legacy)],
                       "application/x-mpegurl", fallback, observedVideo: true)
            await test("Audio playlist lacks a video receipt", [.init(200, legacy)], nil, head, path: "/radio.m3u8")
            await test("No speculative download for unknown audio", [.init(200, legacy)], nil, head)
            await test("A conflicting extension stays unsupported", [.init(200, legacy)], nil, head,
                       path: "/movie.mp4", observedVideo: true)
        }
        await test("An audio file is never video HLS", [.init(200, "audio/aac")], nil, head,
                   path: "/movie.m3u8", observedVideo: true)
        await test("Rejected HEAD", [.init(405), .init(206, "application/vnd.apple.mpegurl")],
                   "application/vnd.apple.mpegurl", fallback)
        await test("HEAD not implemented", [.init(501), .init(200, "application/dash+xml")],
                   "application/dash+xml", fallback)
        await test("Missing type", [.init(200), .init(206, "video/mp4")], "video/mp4", fallback)
        await test("Generic type", [.init(200, "application/octet-stream"), .init(200, "video/webm")],
                   "video/webm", fallback)
        await test("Still unknown", [.init(200), .init(206)], nil, fallback)
        await test("Unsupported type", [.init(200, "text/html")], nil, head, path: "/movie.mp4")
        await test("No credential retry", [.init(401)], nil, head)
        await test("No signed unknown replay", [.init(405)], nil, [], path: "/movie?token=sample")
        await test("No local redirect", [.init(302, to: "https://127.0.0.1/file")], nil, head)
        await test("No downgrade", [.init(302, to: "http://192.0.2.10/file")], nil, head)
        await test("Eligible redirected GET", [.init(405), .init(302, to: "/file"), .init(206, "video/mp4")],
                   "video/mp4", ["HEAD", "GET", "GET"], target: "/file")
        await test("Redirect loop", [.init(302, to: "/movie")], nil, head)
        await test("Viewer retired before HEAD", [.init(200, "video/mp4")], nil, [], retireAfter: 0)
        await test("Viewer retired before GET", [.init(405), .init(206, "video/mp4")], nil, head, retireAfter: 1)
        await test("Viewer retired after GET", [.init(501), .init(200, "video/mp4")], nil, fallback, retireAfter: 2)
        await test("No signed fallback", [.init(405), .init(200, "video/mp4")], nil, head, path: "/movie.mp4?key=sample")
        await test("No query on new probe", [.init(405), .init(302, to: "/a.mp4?key=sample")], nil, fallback)
        await test("Unknown route stays unsigned", [.init(301, to: "/a.mp4?key=sample"),
                   .init(200, "video/mp4")], nil, head)
        await test("No credential redirect", [.init(302, to: "https://test@192.0.2.10/file")], nil, head)
        await test("No retry for provider refusal", [.init(403)], nil, head)
        await test("Bound redirect chain", [.init(301, to: "/a"), .init(302, to: "/b"),
                   .init(307, to: "/c"), .init(308, to: "/d")], nil, Array(repeating: "HEAD", count: 4))
        await test("No content", [.init(204, "video/mp4")], nil, head)
        await test("No misleading type after fallback", [.init(405), .init(206, "text/html")], nil, fallback)
        if failures > 0 { exit(1) }
    }
}

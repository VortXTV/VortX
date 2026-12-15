import Foundation

private final class WarmupRedirectProbeURLProtocol: URLProtocol, @unchecked Sendable {
    struct Snapshot {
        let sourceHits: Int
        let targetHits: Int
        let range: String?
        let cookie: String?
        let authorization: String?
        let proxyAuthorization: String?
        let privateHeader: String?
        let userAgent: String?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var sourceHits = 0
    nonisolated(unsafe) private static var targetHits = 0
    nonisolated(unsafe) private static var targetHeaders: [String: String] = [:]

    static func reset() {
        lock.lock()
        sourceHits = 0
        targetHits = 0
        targetHeaders = [:]
        lock.unlock()
    }

    static func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            sourceHits: sourceHits,
            targetHits: targetHits,
            range: targetHeaders["range"],
            cookie: targetHeaders["cookie"],
            authorization: targetHeaders["authorization"],
            proxyAuthorization: targetHeaders["proxy-authorization"],
            privateHeader: targetHeaders["x-addon-private"],
            userAgent: targetHeaders["user-agent"]
        )
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "warmup-source.test"
            || request.url?.host == "warmup-target.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if url.host == "warmup-target.test" {
            Self.lock.lock()
            Self.targetHits += 1
            Self.targetHeaders = Dictionary(
                uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map {
                    ($0.key.lowercased(), $0.value)
                }
            )
            Self.lock.unlock()
            let response = HTTPURLResponse(
                url: url,
                statusCode: 206,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Length": "4",
                    "Content-Range": "bytes 0-3/4",
                    "Content-Type": "video/x-matroska"
                ]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("warm".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        Self.lock.lock()
        Self.sourceHits += 1
        Self.lock.unlock()
        let target = URL(string: "https://warmup-target.test/media")!
        var redirected = request
        redirected.url = target
        let response = HTTPURLResponse(
            url: url,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Length": "0",
                "Location": target.absoluteString
            ]
        )!
        client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Answers a ranged read of a 1000-byte file at `warmup-tail.test` with exactly the requested range, and at
/// `warmup-prefix.test` with the file's prefix whatever range was asked (a server that ignores the offset).
private final class WarmupTailProbeURLProtocol: URLProtocol, @unchecked Sendable {
    static let fileLength = 1_000
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastRange: String?

    static func reset() {
        lock.lock()
        lastRange = nil
        lock.unlock()
    }

    static func observedRange() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return lastRange
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "warmup-tail.test" || request.url?.host == "warmup-prefix.test"
            || request.url?.host == "warmup-whole.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let range = request.value(forHTTPHeaderField: "Range")
        Self.lock.lock()
        Self.lastRange = range
        Self.lock.unlock()
        if url.host == "warmup-whole.test" {
            // A server that ignores Range and answers the whole file.
            let whole = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Length": String(Self.fileLength),
                "Content-Type": "application/octet-stream"
            ])!
            client?.urlProtocol(self, didReceive: whole, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(repeating: 0x2A, count: Self.fileLength))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var start = 0
        var end = 99
        if url.host == "warmup-tail.test", let range, range.hasPrefix("bytes=") {
            let bounds = range.dropFirst("bytes=".count).split(separator: "-")
            if bounds.count == 2, let lower = Int(bounds[0]), let upper = Int(bounds[1]) {
                start = lower
                end = min(upper, Self.fileLength - 1)
            }
        }
        let count = end - start + 1
        let response = HTTPURLResponse(
            url: url,
            statusCode: 206,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Length": String(count),
                "Content-Range": "bytes \(start)-\(end)/\(Self.fileLength)"
            ]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 0x2A, count: count))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class WarmupReceiptBox: @unchecked Sendable {
    private let lock = NSLock()
    private var receipts: [BoundedRangeWarmup.Receipt] = []
    func append(_ receipt: BoundedRangeWarmup.Receipt) { lock.lock(); receipts.append(receipt); lock.unlock() }
    var all: [BoundedRangeWarmup.Receipt] { lock.lock(); defer { lock.unlock() }; return receipts }
}

@main
private enum BoundedRangeWarmupTests {
    nonisolated(unsafe) private static var passed = 0

    static func main() async {
        testOriginAndRedirectPolicy()
        let tvPrefix = 32 << 20
        let tvRange = "bytes 0-\(tvPrefix - 1)/4000000000"
        expect(!BoundedRangeWarmup.acceptsRangeResponse(statusCode: 206, contentRange: tvRange),
               "the old implicit 16MiB limit rejects a legitimate tvOS 32MiB warmup")
        expect(BoundedRangeWarmup.acceptsRangeResponse(statusCode: 206, contentRange: tvRange,
                                                       requestedLimit: tvPrefix),
               "the explicit tvOS byte limit accepts its matching 32MiB response")
        expect(
            BoundedRangeWarmup.acceptsRangeResponse(
                statusCode: 206,
                contentRange: "bytes 0-16777215/4000000000"
            ),
            "a valid 206 byte-range response is accepted"
        )
        expect(
            !BoundedRangeWarmup.acceptsRangeResponse(
                statusCode: 200,
                contentRange: nil
            ),
            "an origin that ignores Range is rejected before its body is retained"
        )
        expect(
            !BoundedRangeWarmup.acceptsRangeResponse(
                statusCode: 206,
                contentRange: nil
            ),
            "a 206 without Content-Range is rejected"
        )
        expect(
            !BoundedRangeWarmup.acceptsRangeResponse(
                statusCode: 206,
                contentRange: "bytes 1024-2047/4000000000",
                requestedLimit: 16 * 1_024 * 1_024
            ),
            "a shifted response cannot masquerade as the requested prefix"
        )
        expect(
            !BoundedRangeWarmup.acceptsRangeResponse(
                statusCode: 206,
                contentRange: "bytes 0-16777216/4000000000",
                requestedLimit: 16 * 1_024 * 1_024
            ),
            "a Content-Range extending past the requested bound is rejected"
        )
        expect(
            BoundedRangeWarmup.acceptsRangeResponse(
                statusCode: 206,
                contentRange: "bytes 0-1048575/4000000000",
                requestedLimit: 16 * 1_024 * 1_024
            ),
            "a shorter zero-based prefix inside the requested bound is accepted"
        )
        expect(
            !BoundedRangeWarmup.acceptsRangeResponse(
                statusCode: 206,
                contentRange: "bytes nope/4000000000"
            ),
            "a malformed Content-Range is rejected"
        )
        expect(
            BoundedRangeWarmup.acceptedBytes(
                current: 15,
                incoming: 10_000,
                limit: 16
            ) == 1,
            "the final delegate chunk is capped at the exact byte budget"
        )
        expect(
            BoundedRangeWarmup.acceptedBytes(
                current: 16,
                incoming: 10_000,
                limit: 16
            ) == 0,
            "no bytes are accepted after the cap"
        )
        testTailRangePolicy()
        await testEmpiricalCrossOriginRedirect()
        await testEmpiricalTailRead()
        await testWarmReceipt()
        print("BoundedRangeWarmupTests: \(passed)/\(passed) passed")
    }

    private static func testOriginAndRedirectPolicy() {
        expect(
            BoundedRangeWarmup.isSameOrigin(
                URL(string: "https://EXAMPLE.test/start")!,
                URL(string: "https://example.test:443/next")!
            ),
            "HTTPS default port and host case normalize to one exact origin"
        )
        expect(
            BoundedRangeWarmup.isSameOrigin(
                URL(string: "http://example.test:80/start")!,
                URL(string: "http://example.test/next")!
            ),
            "HTTP default port normalizes to one exact origin"
        )
        expect(
            !BoundedRangeWarmup.isSameOrigin(
                URL(string: "https://example.test/start")!,
                URL(string: "http://example.test/next")!
            ),
            "a scheme change is cross-origin"
        )
        expect(
            !BoundedRangeWarmup.isSameOrigin(
                URL(string: "https://example.test/start")!,
                URL(string: "https://example.test:8443/next")!
            ),
            "an effective-port change is cross-origin"
        )
        expect(
            !BoundedRangeWarmup.isSameOrigin(
                URL(string: "https://example.test/start")!,
                URL(string: "https://cdn.example.test/next")!
            ),
            "a host change is cross-origin"
        )

        var source = URLRequest(url: URL(string: "https://example.test/start")!)
        source.setValue("bytes=0-16777215", forHTTPHeaderField: "Range")
        source.setValue("session=private", forHTTPHeaderField: "Cookie")
        source.setValue("Bearer private", forHTTPHeaderField: "Authorization")
        source.setValue("Basic proxy-private", forHTTPHeaderField: "Proxy-Authorization")
        source.setValue("addon-private", forHTTPHeaderField: "X-Addon-Private")

        let sameOriginProposed = URLRequest(
            url: URL(string: "https://example.test:443/next")!
        )
        let sameOrigin = BoundedRangeWarmup.redirectRequest(
            from: source,
            to: sameOriginProposed
        )
        expect(
            sameOrigin?.value(forHTTPHeaderField: "Range") == "bytes=0-16777215"
                && sameOrigin?.value(forHTTPHeaderField: "Cookie") == "session=private"
                && sameOrigin?.value(forHTTPHeaderField: "X-Addon-Private") == "addon-private",
            "same-origin redirect retains headers required by the add-on"
        )

        let crossOriginProposed = URLRequest(
            url: URL(string: "https://cdn.example.test/media")!
        )
        let crossOrigin = BoundedRangeWarmup.redirectRequest(
            from: source,
            to: crossOriginProposed
        )
        expect(
            crossOrigin?.allHTTPHeaderFields == ["Range": "bytes=0-16777215"],
            "cross-origin redirect rebuilds a fresh request with only Range"
        )
        expect(
            crossOrigin?.value(forHTTPHeaderField: "Cookie") == nil
                && crossOrigin?.value(forHTTPHeaderField: "Authorization") == nil
                && crossOrigin?.value(forHTTPHeaderField: "Proxy-Authorization") == nil
                && crossOrigin?.value(forHTTPHeaderField: "X-Addon-Private") == nil
                && crossOrigin?.httpShouldHandleCookies == false,
            "cross-origin redirect strips private, cookie and authorization-like state"
        )

        // FFmpeg sends its user agent on every hop. The warm does too, so a resolver behind the redirect sees
        // the same client the player is; nothing else the add-on supplied crosses the origin.
        var identified = source
        identified.setValue("Mozilla/5.0 PlayerIdentity", forHTTPHeaderField: "User-Agent")
        let identifiedCrossOrigin = BoundedRangeWarmup.redirectRequest(from: identified, to: crossOriginProposed)
        expect(
            identifiedCrossOrigin?.allHTTPHeaderFields
                == ["Range": "bytes=0-16777215", "User-Agent": "Mozilla/5.0 PlayerIdentity"],
            "a cross-origin hop keeps the player's user agent and the range, nothing else"
        )
        let identifiedSameOrigin = BoundedRangeWarmup.redirectRequest(from: identified, to: sameOriginProposed)
        expect(
            identifiedSameOrigin?.value(forHTTPHeaderField: "User-Agent") == "Mozilla/5.0 PlayerIdentity",
            "a same-origin hop keeps the user agent with the other add-on headers"
        )
    }

    private static func testEmpiricalCrossOriginRedirect() async {
        WarmupRedirectProbeURLProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WarmupRedirectProbeURLProtocol.self]
        var request = URLRequest(
            url: URL(string: "https://warmup-source.test/start")!
        )
        request.setValue("bytes=0-3", forHTTPHeaderField: "Range")
        request.setValue("session=private", forHTTPHeaderField: "Cookie")
        request.setValue("Bearer private", forHTTPHeaderField: "Authorization")
        request.setValue("Basic proxy-private", forHTTPHeaderField: "Proxy-Authorization")
        request.setValue("addon-private", forHTTPHeaderField: "X-Addon-Private")
        request.setValue("Mozilla/5.0 PlayerIdentity", forHTTPHeaderField: "User-Agent")

        let result = try? await BoundedRangeWarmup.fetch(
            request,
            limit: 4,
            configuration: configuration
        )
        let snapshot = WarmupRedirectProbeURLProtocol.snapshot()
        expect(
            result == .init(statusCode: 206, byteCount: 4, totalLength: 4)
                && snapshot.sourceHits == 1
                && snapshot.targetHits == 1,
            "real URLSession redirect reaches the sanitized cross-origin range target"
        )
        expect(
            snapshot.range == "bytes=0-3"
                && snapshot.cookie == nil
                && snapshot.authorization == nil
                && snapshot.proxyAuthorization == nil
                && snapshot.privateHeader == nil,
            "real redirected target observes Range and no private add-on headers"
        )
        expect(
            snapshot.userAgent == "Mozilla/5.0 PlayerIdentity",
            "real redirected target sees the player's user agent, not the URL loading system's own"
        )
    }

    /// The near-credits keep warm of a prepared raw torrent reads a bounded tail after the head, so the head
    /// result carries the file size and a later range is accepted only for exactly the offset it asked for.
    private static func testTailRangePolicy() {
        expect(
            BoundedRangeWarmup.totalLength(contentRange: "bytes 0-8388607/734003200") == 734_003_200
                && BoundedRangeWarmup.totalLength(contentRange: " Bytes 0-3/4 ") == 4,
            "the file size is read from Content-Range"
        )
        expect(
            BoundedRangeWarmup.totalLength(contentRange: "bytes 0-8388607/*") == nil
                && BoundedRangeWarmup.totalLength(contentRange: nil) == nil
                && BoundedRangeWarmup.totalLength(contentRange: "bytes 0-8388607") == nil
                && BoundedRangeWarmup.totalLength(contentRange: "bytes 0-1/0") == nil,
            "an unknown, missing, malformed or empty size reads as unknown"
        )
        let tailStart = 734_003_200 - 4 * 1_024 * 1_024
        let tailRange = "bytes \(tailStart)-734003199/734003200"
        expect(
            BoundedRangeWarmup.acceptsRangeResponse(
                statusCode: 206, contentRange: tailRange,
                requestedLimit: 4 * 1_024 * 1_024, requestedStart: tailStart
            ),
            "a tail range answered at exactly the requested offset is accepted"
        )
        expect(
            !BoundedRangeWarmup.acceptsRangeResponse(
                statusCode: 206, contentRange: "bytes 0-4194303/734003200",
                requestedLimit: 4 * 1_024 * 1_024, requestedStart: tailStart
            )
                && !BoundedRangeWarmup.acceptsRangeResponse(statusCode: 206, contentRange: tailRange),
            "a prefix cannot masquerade as the requested tail, nor a tail as the requested prefix"
        )
        expect(
            !BoundedRangeWarmup.acceptsRangeResponse(
                statusCode: 206, contentRange: "bytes \(tailStart)-734003199/734003200",
                requestedLimit: 1_024, requestedStart: tailStart
            )
                && !BoundedRangeWarmup.acceptsRangeResponse(
                    statusCode: 206, contentRange: tailRange,
                    requestedLimit: 4 * 1_024 * 1_024, requestedStart: -1
                ),
            "a tail extending past the requested bound, or a negative offset, is rejected"
        )

        var source = URLRequest(url: URL(string: "https://example.test/start")!)
        source.setValue("bytes=900-999", forHTTPHeaderField: "Range")
        source.setValue("Bearer private", forHTTPHeaderField: "Authorization")
        let crossOrigin = BoundedRangeWarmup.redirectRequest(
            from: source,
            to: URLRequest(url: URL(string: "https://cdn.example.test/media")!)
        )
        expect(
            crossOrigin?.allHTTPHeaderFields == ["Range": "bytes=900-999"],
            "a cross-origin redirect of a tail read carries only its bounded Range"
        )
        for unbounded in ["bytes=999-900", "bytes=-500", "bytes=900-", "bytes=a-b"] {
            var invalid = source
            invalid.setValue(unbounded, forHTTPHeaderField: "Range")
            expect(
                BoundedRangeWarmup.redirectRequest(
                    from: invalid,
                    to: URLRequest(url: URL(string: "https://cdn.example.test/media")!)
                ) == nil,
                "a redirect never follows an unbounded or inverted Range (\(unbounded))"
            )
        }
    }

    private static func testEmpiricalTailRead() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WarmupTailProbeURLProtocol.self]
        WarmupTailProbeURLProtocol.reset()
        var request = URLRequest(url: URL(string: "https://warmup-tail.test/media")!)
        request.setValue("bytes=0-99", forHTTPHeaderField: "Range")
        request.setValue("addon-private", forHTTPHeaderField: "X-Addon-Private")
        let head = try? await BoundedRangeWarmup.fetch(request, limit: 100, configuration: configuration)
        expect(
            head == .init(statusCode: 206, byteCount: 100, totalLength: WarmupTailProbeURLProtocol.fileLength),
            "a head read reports the file size"
        )
        let tail = try? await BoundedRangeWarmup.fetch(request, range: 900...999, configuration: configuration)
        expect(
            tail == .init(statusCode: 206, byteCount: 100, totalLength: WarmupTailProbeURLProtocol.fileLength)
                && WarmupTailProbeURLProtocol.observedRange() == "bytes=900-999",
            "a tail read replaces the request's Range and reads exactly that range"
        )

        WarmupTailProbeURLProtocol.reset()
        var prefixOnly = URLRequest(url: URL(string: "https://warmup-prefix.test/media")!)
        prefixOnly.setValue("bytes=0-99", forHTTPHeaderField: "Range")
        var refusedStatus: Int?
        do {
            _ = try await BoundedRangeWarmup.fetch(prefixOnly, range: 900...999, configuration: configuration)
        } catch BoundedRangeWarmup.WarmupError.rangeNotHonored(let statusCode) {
            refusedStatus = statusCode
        } catch {
            refusedStatus = nil
        }
        expect(
            refusedStatus == 206 && WarmupTailProbeURLProtocol.observedRange() == "bytes=900-999",
            "a server that answers a tail read with the prefix is refused before its body is kept"
        )
    }

    /// Every warm reports what the network did, so a slow handoff can be read from the log: the status, the
    /// redirect hops, the host that answered, time to the first response, total time and bytes.
    private static func testWarmReceipt() async {
        expect(
            BoundedRangeWarmup.Receipt(outcome: .ok, statusCode: 206, redirectHops: 1, finalHost: "cdn.example.test",
                                       ttfbMs: 40, totalMs: 120, byteCount: 8_388_608).logFields
                == "status=206 hops=1 host=cdn.example.test ttfbMs=40 totalMs=120 bytes=8388608 total=- type=- outcome=ok",
            "a warm receipt prints its fields in one fixed order"
        )
        expect(
            BoundedRangeWarmup.Receipt(outcome: .transport, statusCode: nil, redirectHops: 0, finalHost: nil,
                                       ttfbMs: nil, totalMs: 9, byteCount: 0).logFields
                == "status=- hops=0 host=- ttfbMs=- totalMs=9 bytes=0 total=- type=- outcome=transport",
            "a warm that never got a response prints dashes"
        )

        WarmupRedirectProbeURLProtocol.reset()
        let redirectConfiguration = URLSessionConfiguration.ephemeral
        redirectConfiguration.protocolClasses = [WarmupRedirectProbeURLProtocol.self]
        var redirected = URLRequest(url: URL(string: "https://warmup-source.test/start?token=private")!)
        redirected.setValue("bytes=0-3", forHTTPHeaderField: "Range")
        let redirectReceipts = WarmupReceiptBox()
        _ = try? await BoundedRangeWarmup.fetch(redirected, limit: 4, configuration: redirectConfiguration,
                                                report: { redirectReceipts.append($0) })
        let ok = redirectReceipts.all
        expect(ok.count == 1 && ok[0].outcome == .ok && ok[0].statusCode == 206 && ok[0].redirectHops == 1
                   && ok[0].finalHost == "warmup-target.test" && ok[0].byteCount == 4,
               "a redirected warm reports one hop, the answering host, its status and bytes: \(ok)")
        expect(ok.count == 1 && ok[0].ttfbMs != nil && (ok[0].ttfbMs ?? .max) <= ok[0].totalMs && ok[0].totalMs >= 0,
               "the first response arrives no later than the warm ends")
        expect(ok.count == 1 && !ok[0].logFields.contains("private") && !ok[0].logFields.contains("/start"),
               "the receipt carries the host only, never the path or query")
        expect(ok.count == 1 && ok[0].hops == [.init(statusCode: 302, fromHost: "warmup-source.test",
                                                     toHost: "warmup-target.test")]
                   && ok[0].finalURL == URL(string: "https://warmup-target.test/media")
                   && ok[0].contentType == "video/x-matroska" && ok[0].totalLength == 4,
               "the receipt records each hop, the final URL, the media type and the Content-Range total")
        expect(ok.count == 1 && ok[0].logFields.hasSuffix("bytes=4 total=4 type=video/x-matroska outcome=ok"),
               "the log line adds the total and the media type, still without the final URL: \(ok.first?.logFields ?? "-")")
        expect(ok.count == 1 && String(describing: ok[0]) == ok[0].logFields
                   && String(reflecting: ok[0]) == ok[0].logFields,
               "printing a receipt prints its log fields, never the captured final URL")
        expect(
            BoundedRangeWarmup.Receipt(outcome: .ok, statusCode: 206, redirectHops: 0, finalHost: "a.test",
                                       ttfbMs: 1, totalMs: 2, byteCount: 3,
                                       contentType: "video/mp4; codecs=\"avc1\"\nX: y").logFields
                .hasSuffix("type=video/mp4 outcome=ok"),
            "only the bare media type reaches the log"
        )

        let refusedConfiguration = URLSessionConfiguration.ephemeral
        refusedConfiguration.protocolClasses = [WarmupTailProbeURLProtocol.self]
        WarmupTailProbeURLProtocol.reset()
        var prefixOnly = URLRequest(url: URL(string: "https://warmup-prefix.test/media")!)
        prefixOnly.setValue("bytes=0-99", forHTTPHeaderField: "Range")
        let refusedReceipts = WarmupReceiptBox()
        _ = try? await BoundedRangeWarmup.fetch(prefixOnly, range: 900...999, configuration: refusedConfiguration,
                                                report: { refusedReceipts.append($0) })
        let refused = refusedReceipts.all
        expect(refused.count == 1 && refused[0].outcome == .refused && refused[0].statusCode == 206
                   && refused[0].redirectHops == 0 && refused[0].finalHost == "warmup-prefix.test"
                   && refused[0].byteCount == 0,
               "a refused range reports the refusing status and keeps no bytes: \(refused)")

        // A server that ignores Range is still refused, but its receipt keeps the length and type it stated.
        var whole = URLRequest(url: URL(string: "https://warmup-whole.test/media")!)
        whole.setValue("bytes=0-99", forHTTPHeaderField: "Range")
        let wholeProbe = await BoundedRangeWarmup.probe(whole, limit: 100, configuration: refusedConfiguration)
        expect(wholeProbe.result == .failure(.rangeNotHonored(statusCode: 200))
                   && wholeProbe.receipt.outcome == .refused && wholeProbe.receipt.statusCode == 200
                   && wholeProbe.receipt.totalLength == WarmupTailProbeURLProtocol.fileLength
                   && wholeProbe.receipt.contentType == "application/octet-stream"
                   && wholeProbe.receipt.finalURL == URL(string: "https://warmup-whole.test/media")
                   && wholeProbe.receipt.byteCount == 0,
               "a 200 answer records its Content-Length total and type and keeps no bytes")

        // `probe` hands back the result and its receipt together, so a caller can capture without a callback.
        WarmupRedirectProbeURLProtocol.reset()
        let probed = await BoundedRangeWarmup.probe(redirected, limit: 4, configuration: redirectConfiguration)
        expect(probed.result == .success(.init(statusCode: 206, byteCount: 4, totalLength: 4))
                   && probed.receipt.outcome == .ok && probed.receipt.redirectHops == 1
                   && probed.receipt.finalURL == URL(string: "https://warmup-target.test/media"),
               "probe returns the bounded result and the receipt of the same warm")
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard condition() else { fatalError("\(file):\(line): \(message)") }
        passed += 1
    }
}

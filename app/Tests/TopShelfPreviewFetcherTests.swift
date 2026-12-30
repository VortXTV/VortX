import Foundation

private final class StalledFixtureState: @unchecked Sendable {
    private let lock = NSLock()
    private var starts = 0
    private var stops = 0

    func recordStart() {
        lock.lock()
        starts += 1
        lock.unlock()
    }

    func recordStop() {
        lock.lock()
        stops += 1
        lock.unlock()
    }

    func counts() -> (starts: Int, stops: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (starts, stops)
    }
}

private let stalledFixtureState = StalledFixtureState()

// All URLSession traffic ends here. An optional directory of synthetic movies exercises AVFoundation too.
// The regular run needs no network, codec tool, App Group, user content or real movie.
private final class FixtureTransfer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {
        if request.url?.lastPathComponent == "stalled.mp4" { stalledFixtureState.recordStop() }
    }
    override func startLoading() {
        guard let url = request.url, url.host == "media.fixture.invalid",
              request.value(forHTTPHeaderField: "Authorization") == nil,
              request.value(forHTTPHeaderField: "Cookie") == nil else { fatalError("unexpected request") }
        let name = url.lastPathComponent
        if name == "stalled.mp4" {
            stalledFixtureState.recordStart()
            let headers = ["Cache-Control": "public, max-age=300", "Content-Type": "video/mp4",
                           "Content-Length": "1000"]
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            return
        }
        var bytes = Data("#EXTM3U\n#EXTINF:9\nexample.ts".utf8)
        if CommandLine.arguments.count == 2 && ["fixture.mp4", "video-only.mp4", "short.mp4", "portrait.mp4"].contains(name) {
            bytes = try! Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(name))
        }
        var headers = ["Cache-Control": "public, max-age=300", "Content-Type": "video/mp4",
                       "Content-Length": String(bytes.count)]
        if name == "private.mp4" { headers["Cache-Control"] = "private, max-age=300" }
        if name == "long.mp4" { headers["Content-Length"] = String(bytes.count - 1) }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes.prefix(3))
        client?.urlProtocol(self, didLoad: bytes.dropFirst(3))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main enum TopShelfPreviewFetcherTests {
    static func main() async throws {
        typealias Fetcher = TopShelfPreviewFetcher
        typealias Preview = TopShelfSnapshot.Preview
        func waitFor(_ predicate: @escaping @Sendable () -> Bool) async -> Bool {
            for _ in 0..<200 {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return predicate()
        }
        let instant = Date(timeIntervalSince1970: 1_000)
        let origin = URL(string: "https://media.fixture.invalid")!
        let source = origin.appendingPathComponent("trailer.mp4")
        func receipt(_ policy: String? = "public, max-age=120", status: Int = 200, age: Int = 5,
                     length: Int = 1_000, address: URL? = nil, extra: [String: String] = [:]) -> Preview? {
            var headers = ["Content-Type": "video/mp4", "Content-Length": String(length), "Age": String(age)]
            headers["Cache-Control"] = policy
            headers.merge(extra) { _, proposed in proposed }
            let response = HTTPURLResponse(url: address ?? source, statusCode: status, httpVersion: nil, headerFields: headers)!
            return Fetcher.receipt(for: response, source: source, now: instant)
        }
        precondition(receipt()?.bytes == 1_000 && receipt()?.expires == 1_115)
        precondition(receipt("max-age=9999999")?.expires == 1_000 + Preview.lifetime)
        precondition(receipt(status: 206) == nil && receipt(status: 302) == nil && receipt(status: 404) == nil)
        precondition(receipt(length: 0) == nil && receipt(length: Preview.maximumBytes + 1) == nil)
        precondition(receipt(address: origin.appendingPathComponent("different.mp4")) == nil)
        precondition(receipt(age: -1) == nil && receipt(age: 120) == nil)
        for policy in [nil, "no-store, max-age=300", "private,max-age=300", "No-Cache, max-age=1",
                       "max-age=9,max-age=123", "max-age=-1", "max-age=0", "s-maxage=99", "max-age=bad"] {
            precondition(receipt(policy) == nil)
        }
        for headers in [["Content-Range": "bytes 0-999/3000"], ["Content-Encoding": "gzip"],
                        ["Set-Cookie": "fixture=1"], ["Content-Type": "text/html"],
                        ["Content-Type": "application/vnd.apple.mpegurl"]] {
            precondition(receipt(extra: headers) == nil)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for raw in ["http://media.fixture.invalid/a.mp4", "https://media.fixture.invalid/a.m3u8",
                    "https://media.fixture.invalid/a.mp4?q=some", "https://name@media.fixture.invalid/a.mp4",
                    "https://media.fixture.invalid/a.mp4#token", "https://media.fixture.invalid/watch"] {
            let target = directory.appendingPathComponent("refused.mp4")
            let result = await Fetcher.fetch(URL(string: raw)!, to: target, testProtocol: FixtureTransfer.self)
            precondition(result == nil && !FileManager.default.fileExists(atPath: target.path))
        }
        var names = ["private.mp4", "long.mp4", "disguised.mp4"]
        if CommandLine.arguments.count == 2 { names += ["fixture.mp4", "video-only.mp4", "short.mp4", "portrait.mp4"] }
        for name in names {
            let target = directory.appendingPathComponent(name)
            let result = await Fetcher.fetch(origin.appendingPathComponent(name), to: target, testProtocol: FixtureTransfer.self)
            let written = try Data(contentsOf: target).count
            precondition((result != nil) == (name == "fixture.mp4"), "wrong verdict for \(name)")
            if name == "fixture.mp4" { precondition(result?.bytes == written) }
            if name == "private.mp4" { precondition(written == 0) }
            if name == "long.mp4" { precondition(written <= 3) }
        }
        let stalledTarget = directory.appendingPathComponent("stalled.mp4")
        let stalledTask = Task { await Fetcher.fetch(origin.appendingPathComponent("stalled.mp4"), to: stalledTarget,
                                                     testProtocol: FixtureTransfer.self) }
        let reachedURLSession = await waitFor { stalledFixtureState.counts().starts == 1 }
        precondition(reachedURLSession,
                     "the stalled transfer reached URLSession before cancellation")
        stalledTask.cancel()
        let stoppedPromptly = await waitFor { stalledFixtureState.counts().stops == 1 }
        precondition(stoppedPromptly,
                     "cancellation stops the URLSession transfer promptly")
        let canceledResult = await stalledTask.value
        precondition(canceledResult == nil, "a canceled stalled transfer never produces a preview")
        let counts = stalledFixtureState.counts()
        precondition(counts.starts == 1 && counts.stops == 1, "the stalled transfer has one start and one stop")
        print("Top Shelf preview response, permissions, byte limits and \(names.count) local transfer cases passed")
    }
}

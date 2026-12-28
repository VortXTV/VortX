import Foundation

private actor Fixture {
    private(set) var allowed = true
    private(set) var requests: [URL] = []
    private(set) var caps: [Int] = []
    private(set) var refusals = 0
    func refuse() { refusals += 1 }
    private var response: PinnedHTTPClient.Response?
    private var retire = false

    func supply(_ body: Data, status: Int = 200, type: String = "application/vnd.apple.mpegurl",
                limit: String? = nil, retire: Bool = false) {
        var headers = ["content-type": type, "set-cookie": "never forward", "location": "/other"]
        headers["x-max-streams"] = limit
        self.retire = retire
        response = .init(statusCode: status, headers: headers, body: body)
    }
    func cap(_ value: Int) -> Bool { caps.append(value); return allowed && value > 0 }

    func read(_ request: PinnedHTTPClient.Request, maximum: Int,
              current: @escaping LiveMultiviewMedia.Current) async throws -> PinnedHTTPClient.Response {
        guard await current(), let response else { throw CancellationError() }
        precondition(request.method == "GET" && request.headers.isEmpty && !request.allowsInsecureHTTP)
        precondition(response.body.count <= maximum)
        requests.append(request.url)
        if retire { allowed = false }
        return response
    }
}

@main
struct LiveMultiviewMediaTests {
    static func main() async {
        let fixture = Fixture()
        let root = URL(string: "https://public.example/live/main.m3u8")!
        let media = LiveMultiviewMedia(root: root, current: { await fixture.allowed },
            restrict: { await fixture.cap($0) }, read: { try await fixture.read($0, maximum: $1, current: $2) })
        let master = Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=3000000\nhd.m3u8\n".utf8)
        let live = Data("#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXT-X-MEDIA-SEQUENCE:24\n#EXTINF:5,\n24.ts\n".utf8)
        let variant = root.deletingLastPathComponent().appendingPathComponent("hd.m3u8")
        let segment = root.deletingLastPathComponent().appendingPathComponent("24.ts")
        var count = 0
        func check(_ value: Bool, line: Int = #line) {
            precondition(value, "Failed at line \(line)")
            count += 1
        }
        func load(_ url: URL) async -> PinnedHTTPClient.Response? {
            try? await media.load(.init(url: url, headers: ["Range": "bytes=0-1", "Cookie": "ignored"]))
        }
        await fixture.supply(master)
        check(await load(variant) == nil)
        check(await load(segment) == nil)
        check(await fixture.requests.isEmpty)
        let head = try? await media.load(.init(url: root, method: "HEAD"))
        check(head?.body.isEmpty == true)
        check(await fixture.requests.isEmpty)
        let first = await load(root)
        check(first?.statusCode == 200 && first?.headers["content-type"] == "application/vnd.apple.mpegurl")
        check(first?.headers["location"] == nil && first?.headers["set-cookie"] == nil)
        check(await media.verified == false)
        check(await load(segment) == nil)
        await fixture.supply(live, limit: "2")
        let playlist = await load(variant)
        check(playlist?.body.contains(Data("/live/24.ts".utf8)) == true)
        check(await fixture.caps == [2])
        check(await media.verified == false)
        var bytes = Data(repeating: 0, count: 188 * 4)
        for i in 0..<4 { bytes[188 * i] = 0x47; bytes[188 * i + 3] = 0x10 }
        await fixture.supply(bytes, type: "video/mp2t")
        check(await load(segment)?.body == bytes)
        check(await media.verified)
        await fixture.supply(live, retire: true)
        check(await load(variant) == nil)
        let total = await fixture.requests.count
        check(await load(root) == nil)
        check(await fixture.requests.count == total)
        // A rights change or invalid refresh retires the publication at once.
        for reason in ["encrypted", "redirect", "blocked", "nonmedia", "scrambled", "malformed-limit", "zero-limit"] {
            let feed = Fixture()
            let item = LiveMultiviewMedia(root: root, current: { true }, restrict: { await feed.cap($0) },
                refused: { await feed.refuse() },
                read: { try await feed.read($0, maximum: $1, current: $2) })
            await feed.supply(live)
            check((try? await item.load(.init(url: root))) != nil)
            await feed.supply(bytes, type: "video/mp2t")
            check((try? await item.load(.init(url: segment))) != nil)
            check(await item.verified)
            switch reason {
            case "encrypted": await feed.supply(live + Data("#EXT-X-KEY:METHOD=AES-128,URI=\"key\"\n".utf8))
            case "redirect": await feed.supply(live, status: 302)
            case "blocked": await feed.supply(live, status: 403, limit: "0")
            case "nonmedia": await feed.supply(live, type: "text/html")
            case "malformed-limit": await feed.supply(live, limit: "unknown")
            case "zero-limit": await feed.supply(live, limit: "0")
            default: await feed.supply(live, type: "video/mp2t")
            }
            check((try? await item.load(.init(url: reason == "scrambled" ? segment : root))) == nil)
            check(await item.verified == false)
            check(await feed.refusals == 1)
            if ["blocked", "zero-limit", "malformed-limit"].contains(reason) { check(await feed.caps == [0]) }
            await feed.supply(bytes, type: "video/mp2t")
            check((try? await item.load(.init(url: segment))) == nil)
            check(await feed.requests.count == 3)
        }
        for (name, value) in [("x-can-play", "false"), ("x-allow-multiview", "false"), ("x-encrypted", "true"),
                              ("X-DRM", "true"), ("x-allow-playback", "false"), ("X-Copy-Protected", "true")] {
            let limited = Fixture()
            do {
                try await LiveMultiviewMedia.admit(.init(statusCode: 200, headers: ["x-max-streams": "2", name: value]),
                                                   restrict: { await limited.cap($0) })
                check(false)
            } catch { check(await limited.caps == [2]) }
        }
        let denial = Fixture()
        do {
            try await LiveMultiviewMedia.admit(.init(statusCode: 403, headers: ["x-max-connections": "0"]),
                                               restrict: { await denial.cap($0) })
            check(false)
        } catch {
            check(await denial.caps == [0])
        }
        let delay = Fixture()
        let cancellable = LiveMultiviewMedia(root: root, current: { true }, restrict: { _ in true }, refused: { await delay.refuse() },
            read: { request, maximum, current in
                let response = try await delay.read(request, maximum: maximum, current: current)
                try await Task.sleep(for: .seconds(10))
                return response
            })
        await delay.supply(live)
        let inFlight = Task { try? await cancellable.load(.init(url: root)) }
        while await delay.requests.isEmpty { await Task.yield() }
        let started = ContinuousClock.now
        await cancellable.stop()
        check(await inFlight.value == nil)
        check(ContinuousClock.now - started < .seconds(2))
        let retired = try? await cancellable.load(.init(url: root))
        check(retired == nil)
        check(await delay.requests.count == 1)
        check(await delay.refusals == 0)
        print("Multiview media passed \(count) checks")
    }
}

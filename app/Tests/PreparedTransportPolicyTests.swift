// When a prepared next episode's add-on link may be swapped for the final media URL its warm was redirected
// to, and when that captured URL may be handed to libmpv at the advance.
//
//   bash scripts/test-binge-final-transport.sh
//
// Compiles StreamRequestHeaderPolicy.swift, BoundedRangeWarmup.swift, PreparedTransportPolicy.swift and this
// file with strict concurrency.

import Foundation

@main
struct PreparedTransportPolicyTests {
    static func main() {
        var passed = 0
        func expect(_ condition: Bool, _ message: String) {
            if condition {
                passed += 1
                print("PASS  \(message)")
            } else {
                print("FAIL  \(message)")
                exit(1)
            }
        }

        let addon = URL(string: "https://addon.example.test/resolve/debrid/KEY/abc/1/file.mkv")!
        let final = URL(string: "https://cdn42.debrid.example.test/d/SECRETTOKEN/file.mkv")!
        let hop = BoundedRangeWarmup.Receipt.Hop(statusCode: 302, fromHost: "addon.example.test",
                                                 toHost: "cdn42.debrid.example.test")
        let size = 734_003_200
        func receipt(status: Int? = 206, hops: [BoundedRangeWarmup.Receipt.Hop]? = nil, finalURL: URL?? = nil,
                     type: String? = "video/x-matroska", total: Int? = 734_003_200) -> BoundedRangeWarmup.Receipt {
            let chain = hops ?? [hop]
            let answered = finalURL ?? final
            return BoundedRangeWarmup.Receipt(outcome: .ok, statusCode: status, redirectHops: chain.count,
                                              finalHost: answered?.host, ttfbMs: 40, totalMs: 90, byteCount: 1_048_576,
                                              hops: chain, finalURL: answered, contentType: type, totalLength: total)
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func capture(_ receipt: BoundedRangeWarmup.Receipt, source: URL = addon, headers: [String: String]? = nil,
                     videoSize: Int64? = 734_003_200) -> Result<PreparedTransport, PreparedTransportPolicy.Rejection> {
            PreparedTransportPolicy.capture(sourceURL: source, requestHeaders: headers, videoSize: videoSize,
                                            receipt: receipt, episodeID: "show:1:2", now: now)
        }
        func rejection(_ result: Result<PreparedTransport, PreparedTransportPolicy.Rejection>)
            -> PreparedTransportPolicy.Rejection? {
            if case .failure(let reason) = result { return reason }
            return nil
        }

        expect(PreparedTransportPolicy.remoteConfigKey == "bingeFinalTransport"
                   && PreparedTransportPolicy.bakedDefault,
               "the kill switch key is bingeFinalTransport and the baked default is on")
        expect(PreparedTransportPolicy.maxAge == 600, "a captured URL is used for at most ten minutes")
        expect(PreparedTransportPolicy.nearCreditsRefreshBytes == 1 << 20, "the near-credits refresh reads 1 MiB")

        // Capture.
        let captured = try? capture(receipt()).get()
        expect(captured == PreparedTransport(url: final, resolvedAt: now, episodeID: "show:1:2", sourceURL: addon),
               "a 206 video answer behind one redirect to another host is captured, bound to its episode and link")
        expect(rejection(capture(receipt(type: "application/octet-stream"))) == nil
                   && rejection(capture(receipt(type: "Video/MP4; charset=binary"))) == nil,
               "application/octet-stream and any video type with parameters are media")
        expect(rejection(capture(receipt(type: "text/html; charset=utf-8"))) == .contentType
                   && rejection(capture(receipt(type: nil))) == .contentType
                   && rejection(capture(receipt(type: "application/json"))) == .contentType
                   && rejection(capture(receipt(type: "videos/mp4"))) == .contentType,
               "an HTML page, a missing type or any other type is never adopted")
        expect(rejection(capture(receipt(hops: []))) == .noRedirect,
               "a link that answered itself has nothing to capture")
        expect(rejection(capture(receipt(hops: [.init(statusCode: 302, fromHost: "addon.example.test",
                                                      toHost: "ADDON.example.test")]))) == .noRedirect,
               "a redirect that stays on the same host is not a resolve")
        expect(rejection(capture(receipt(hops: [.init(statusCode: 302, fromHost: "addon.example.test",
                                                      toHost: "mirror.example.test"),
                                                .init(statusCode: 307, fromHost: "mirror.example.test",
                                                      toHost: "mirror.example.test")]))) == nil,
               "one cross-host hop anywhere in the chain is enough")
        expect(rejection(capture(receipt(finalURL: .some(nil)))) == .noRedirect,
               "no final URL, nothing to adopt")
        expect(rejection(capture(receipt(finalURL: URL(string: "http://cdn42.debrid.example.test/d/T/file.mkv")!)))
                   == .insecure,
               "a plain http final URL is never adopted")
        expect(rejection(capture(receipt(status: 200))) == nil,
               "a 200 that states its length is accepted")
        expect(rejection(capture(receipt(status: 200, total: nil), videoSize: nil)) == .status
                   && rejection(capture(receipt(status: 403))) == .status
                   && rejection(capture(receipt(status: nil))) == .status,
               "a 200 without a length, an error status or no answer is refused")
        expect(rejection(capture(receipt(total: size - 1))) == .size
                   && rejection(capture(receipt(total: nil))) == .size,
               "the length must equal the add-on's size hint when it gives one")
        expect(rejection(capture(receipt(total: nil), videoSize: nil)) == nil
                   && rejection(capture(receipt(total: 5), videoSize: nil)) == nil,
               "without a size hint a 206 is enough")
        expect(rejection(capture(receipt(), headers: ["Referer": "https://site.example.test/"])) == .headers
                   && rejection(capture(receipt(), headers: [:])) == nil,
               "a stream that needs request or proxy headers keeps its add-on link")
        expect(rejection(capture(receipt(finalURL: URL(string: "https://127.0.0.1:11470/abc/0")!))) == .local
                   && rejection(capture(receipt(finalURL: URL(string: "https://192.168.1.4/file.mkv")!))) == .local
                   && rejection(capture(receipt(), source: URL(string: "http://127.0.0.1:11470/proxy/x")!)) == .local,
               "nothing on this device or the local network is captured")
        expect(rejection(capture(receipt(finalURL: URL(string: "https://user:pass@cdn.example.test/f.mkv")!)))
                   == .credentials,
               "a final URL carrying credentials is never adopted")
        expect(rejection(capture(receipt(finalURL: URL(string: "https://SECRETTOKEN@cdn.example.test/f.mkv")!)))
                   == .credentials
                   && rejection(capture(receipt(finalURL: URL(string: "https://:SECRETTOKEN@cdn.example.test/f.mkv")!)))
                   == .credentials,
               "a token in the user name alone, or in the password alone, is a credential too")
        expect(rejection(capture(receipt(total: size + 1))) == .size,
               "a longer body than the add-on's size hint is another file")
        expect(rejection(capture(receipt(hops: [.init(statusCode: 303, fromHost: "addon.example.test",
                                                      toHost: "cdn42.debrid.example.test")]))) == nil
                   && rejection(capture(receipt(hops: [.init(statusCode: 308, fromHost: "addon.example.test",
                                                             toHost: "cdn42.debrid.example.test")]))) == nil
                   && rejection(capture(receipt(hops: [.init(statusCode: 301, fromHost: "addon.example.test",
                                                             toHost: "cdn42.debrid.example.test")]))) == nil,
               "a 301, 303 or 308 to another host resolves as a 302 does")
        expect(rejection(capture(receipt(hops: [.init(statusCode: 304, fromHost: "addon.example.test",
                                                      toHost: "cdn42.debrid.example.test")]))) == .noRedirect,
               "a 304 is not a redirect")
        expect(PreparedTransportPolicy.isFresh(resolvedAt: now, now: now.addingTimeInterval(599))
                   && !PreparedTransportPolicy.isFresh(resolvedAt: now, now: now.addingTimeInterval(600))
                   && !PreparedTransportPolicy.isFresh(resolvedAt: now, now: now.addingTimeInterval(-1))
                   && PreparedTransportPolicy.isFresh(resolvedAt: now, now: now),
               "one age rule for adoption and for the frozen prefetch URL: under ten minutes, clock not reversed")
        let redacted = captured.map { String(describing: $0) + String(reflecting: $0) } ?? ""
        expect(!redacted.isEmpty && !redacted.contains("SECRETTOKEN") && !redacted.contains("KEY")
                   && redacted.contains("cdn42.debrid.example.test"),
               "a captured transport prints its host only, never its path or token: \(redacted)")

        // Adoption at the advance.
        func adopt(_ transport: PreparedTransport?, episode: String = "show:1:2", source: URL = addon,
                   enabled: Bool = true, at time: Date) -> URL? {
            PreparedTransportPolicy.adoptedURL(transport, episodeID: episode, sourceURL: source,
                                               enabled: enabled, now: time)
        }
        expect(adopt(captured, at: now) == final && adopt(captured, at: now.addingTimeInterval(599)) == final,
               "a fresh capture for the consumed episode and link is handed to the player")
        expect(adopt(captured, at: now.addingTimeInterval(600)) == nil
                   && adopt(captured, at: now.addingTimeInterval(-1)) == nil,
               "ten minutes or older, or a clock that moved backwards, falls back to the add-on link")
        expect(adopt(captured, enabled: false, at: now) == nil, "the remote kill switch turns adoption off")
        expect(adopt(captured, episode: "show:1:3", at: now) == nil
                   && adopt(captured, source: URL(string: "https://addon.example.test/other.mkv")!, at: now) == nil
                   && adopt(nil, at: now) == nil,
               "another episode, another link or no capture is never adopted")

        // Which prepared values earn the near-credits HTTP refresh.
        expect(PreparedTransportPolicy.refreshesNearCredits(url: addon, requestHeaders: nil, rawTorrent: false),
               "a remote headerless link is refreshed near the credits")
        expect(!PreparedTransportPolicy.refreshesNearCredits(url: addon, requestHeaders: nil, rawTorrent: true)
                   && !PreparedTransportPolicy.refreshesNearCredits(url: addon, requestHeaders: ["X": "y"],
                                                                    rawTorrent: false)
                   && !PreparedTransportPolicy.refreshesNearCredits(url: URL(string: "http://127.0.0.1:11470/a/0")!,
                                                                    requestHeaders: nil, rawTorrent: false)
                   && !PreparedTransportPolicy.refreshesNearCredits(url: URL(fileURLWithPath: "/tmp/e.mkv"),
                                                                    requestHeaders: nil, rawTorrent: false),
               "raw torrents, headered links, local links and files are not")

        // Apple TV refreshes once near the credits unless the warm captured moments ago.
        expect(PreparedTransportPolicy.nearCreditsRefreshDue(capturedAt: nil, now: now)
                   && PreparedTransportPolicy.nearCreditsRefreshDue(capturedAt: now.addingTimeInterval(-120), now: now)
                   && PreparedTransportPolicy.nearCreditsRefreshDue(capturedAt: now.addingTimeInterval(5), now: now)
                   && !PreparedTransportPolicy.nearCreditsRefreshDue(capturedAt: now.addingTimeInterval(-119), now: now),
               "a capture under two minutes old is fresh; none, older or from a moved clock is refreshed")

        // One fallback to the add-on link, only for the load that opened the captured URL.
        var fallback = PreparedTransportFallback<Int>()
        expect(!fallback.takeFallback(failedOwner: 1, hasStartedPlaying: false), "nothing armed, no fallback")
        fallback.arm(owner: 1)
        expect(!fallback.takeFallback(failedOwner: 2, hasStartedPlaying: false), "another load's failure is not ours")
        expect(fallback.takeFallback(failedOwner: 1, hasStartedPlaying: false),
               "the captured URL failing to open falls back to the add-on link")
        expect(!fallback.takeFallback(failedOwner: 1, hasStartedPlaying: false), "exactly once")
        fallback.arm(owner: 3)
        expect(!fallback.takeFallback(failedOwner: 3, hasStartedPlaying: true)
                   && !fallback.takeFallback(failedOwner: 3, hasStartedPlaying: false),
               "after the first frame the ordinary mid-play recovery owns the failure, and the arm is spent")
        fallback.arm(owner: 4)
        fallback.clear()
        expect(!fallback.takeFallback(failedOwner: 4, hasStartedPlaying: false), "a cleared arm never fires")
        print("ALL PASS (\(passed) checks)")
    }
}

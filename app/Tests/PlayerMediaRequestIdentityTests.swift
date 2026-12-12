// The HTTP identity a next-episode warm sends must be the one libmpv's FFmpeg sends for the same URL, or a
// resolver that answers by user agent hands the warm a different redirect target than the player gets.
//
//   bash scripts/test-binge-final-transport.sh
//
// Compiles StreamRequestHeaderPolicy.swift, PlayerMediaRequestIdentity.swift and this file. The controller's
// own header split cannot be compiled alone, so its text is pinned here against the helper.

import Foundation

@main
struct PlayerMediaRequestIdentityTests {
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

        let safari = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        expect(PlayerMediaRequestIdentity.defaultUserAgent == safari,
               "the default identity is libmpv's Safari user agent, byte for byte")

        let bare = PlayerMediaRequestIdentity.identity(for: nil)
        expect(bare.userAgent == safari && bare.referrer.isEmpty && bare.fields.isEmpty,
               "a stream with no headers presents the default user agent and nothing else")

        let custom = PlayerMediaRequestIdentity.identity(for: [
            "User-Agent": "AddonPlayer/2",
            "referrer": "https://site.example.test/watch",
            "X-Token-Hint": "abc",
            "Accept-Language": "en",
            "Range": "bytes=10-20",
            "Connection": "close",
            "Bad Header": "x"
        ])
        expect(custom.userAgent == "AddonPlayer/2", "the stream's own user agent replaces the default")
        expect(custom.referrer == "https://site.example.test/watch",
               "referer and referrer both become the referrer, as mpv's split does")
        expect(custom.fields == [.init(name: "Accept-Language", value: "en"), .init(name: "X-Token-Hint", value: "abc")],
               "the remaining sanitized fields keep mpv's sorted order and drop transport headers")

        let url = URL(string: "https://addon.example.test/resolve/abc/file.mkv")!
        let request = PlayerMediaRequestIdentity.warmRequest(url: url, headers: nil, range: 0...1_048_575, timeout: 12)
        expect(request.url == url && request.httpMethod == "GET", "the warm is a GET of the add-on URL")
        expect(request.allHTTPHeaderFields == ["User-Agent": safari, "Range": "bytes=0-1048575"],
               "a headerless warm sends exactly the default user agent and its bounded range")
        expect(request.httpShouldHandleCookies == false && request.timeoutInterval == 12,
               "the warm carries no cookies and keeps its deadline")

        let headered = PlayerMediaRequestIdentity.warmRequest(url: url, headers: [
            "user-agent": "AddonPlayer/2", "Referer": "https://site.example.test/", "X-Token-Hint": "abc",
            "range": "bytes=5-9"
        ], range: 100...199, timeout: 5)
        expect(headered.value(forHTTPHeaderField: "User-Agent") == "AddonPlayer/2"
                   && headered.value(forHTTPHeaderField: "Referer") == "https://site.example.test/"
                   && headered.value(forHTTPHeaderField: "X-Token-Hint") == "abc"
                   && headered.value(forHTTPHeaderField: "Range") == "bytes=100-199"
                   && headered.allHTTPHeaderFields?.count == 4,
               "a headered warm sends the stream's user agent, referrer and fields, and only its own range")

        // The controller splits headers itself. Pin its text so the two cannot drift apart.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) -> String {
            (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
        }
        let controller = source("app/Sources/Player/MPVMetalViewController.swift")
        expect(controller.contains("private let defaultUserAgent = \"\(safari)\""),
               "MPVMetalViewController's default user agent equals the helper's")
        expect(controller.contains("for (name, value) in StreamRequestHeaderPolicy.sanitized(headers).sorted(by: { $0.key < $1.key }) {")
                   && controller.contains("case \"user-agent\":         userAgent = value")
                   && controller.contains("case \"referer\", \"referrer\": referrer = value")
                   && controller.contains("default:                    fields.append(\"\\(name): \\(value)\")")
                   && controller.contains("setString(\"user-agent\", userAgent.isEmpty ? defaultUserAgent : userAgent)")
                   && controller.contains("setString(\"referrer\", referrer)"),
               "the controller still splits sanitized headers into user agent, referrer and fields as the helper does")
        let android = source("android/app/src/full/kotlin/com/vortx/android/player/mpv/MpvConfig.kt")
        expect(android.contains("\"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 \" +")
                   && android.contains("\"(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1\""),
               "Android's mpv user agent is the same identity")
        print("ALL PASS (\(passed) checks)")
    }
}

// Infuse round trip: the play link VortX sends and the callback Infuse returns.
// Run: scripts/test-infuse-return.sh

import Foundation

struct PlaybackMeta: Hashable {
    let libraryId: String
    let videoId: String
    let type: String
    let name: String
    let poster: String?
    let season: Int?
    let episode: Int?
}

private var failures = 0
private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { print("PASS  \(name)") } else { failures += 1; print("FAIL  \(name)") }
}

@main
enum InfuseReturnPolicyTests {
    static func main() {
        let token = "0123456789abcdef0123456789abcdef"
        let stream = URL(string: "https://cdn.example.test/media/Show.mkv?token=a&b=c%20d")!
        let episode = PlaybackMeta(libraryId: "tt3581920", videoId: "tt3581920:1:2", type: "series",
                                   name: "The Last of Us", poster: nil, season: 1, episode: 2)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let handoff = InfuseReturnPolicy.makeHandoff(token: token, stream: stream, meta: episode,
                                                     profileID: "8E6A3C1D-0000-4000-8000-000000000001",
                                                     durationSeconds: 3_000, now: now)

        // The play link.
        let success = InfuseReturnPolicy.callbackURL(scheme: "vortx", token: token, succeeded: true)!
        let failure = InfuseReturnPolicy.callbackURL(scheme: "vortx", token: token, succeeded: false)!
        check("callbacks carry the token in the path", success.absoluteString == "vortx://infuse-return/\(token)"
              && failure.absoluteString == "vortx://infuse-error/\(token)")
        let link = InfuseDeepLink.playURL(stream: stream, metadata: episode, startSeconds: 754.9, success: success, failure: failure)!
        let items = URLComponents(url: link, resolvingAgainstBaseURL: false)!.queryItems!
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        check("a stream URL with its own query survives intact", query["url"] == stream.absoluteString)
        check("start is whole seconds", query["position"] == "754")
        check("callbacks are passed through", query["x-success"] == success.absoluteString && query["x-error"] == failure.absoluteString)
        check("nested URLs never split the outer query", items.count == 5 && !(link.query ?? "").contains("&b="))
        check("no start under a second", InfuseDeepLink.playURL(stream: stream, metadata: episode, startSeconds: 0.4)
              .flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }?.contains { $0.name == "position" } == false)
        // The chosen subtitle rides Infuse's documented `sub` parameter, and only as a web address Infuse can fetch.
        let subtitleURL = URL(string: "https://subs.example.org/captions/tt3581920/s01e02/en.vtt")!
        let plain = Data("WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nHello\n".utf8)
        let publicHeaders = ["content-type": "text/vtt; charset=utf-8"]
        func proof(_ url: URL? = nil, _ bytes: Data? = nil, status: Int = 200,
                   headers: [String: String]? = nil, time: TimeInterval = 100) -> PublicCaptionProof? {
            PublicCaptionProof(url: url ?? subtitleURL, status: status, headers: headers ?? publicHeaders,
                               data: bytes ?? plain, received: time)
        }
        let selected = proof()!
        let refreshed = proof(time: 102)!
        let regional = URL(string: "https://subs.example.org/captions/tt3581920/s01e02/zh-Hant-TW.sdh.vtt")!
        check("public preview preserves script and accessibility variants", proof(regional) != nil)
        let srtURL = URL(string: "https://subs.example.org/subtitles/pt-BR.cc.srt")!
        let srt = Data("1\r\n00:00:00,100 --> 00:00:01,100\r\nHello\r\n".utf8)
        let srtHeaders = ["content-type": "application/x-subrip; charset=utf-8"]
        let first = proof(srtURL, srt, headers: srtHeaders)
        let second = proof(srtURL, srt, headers: srtHeaders, time: 102)
        let approved = second.flatMap { first?.release(verified: $0, consent: true, current: true, now: 103) }
        let srtLink = InfuseDeepLink.playURL(stream: stream, metadata: episode, subtitle: approved)
        let sent = srtLink.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }
        check("a verified plain SRT uses exactly one existing subtitle parameter",
              sent?.filter { $0.name == "sub" }.map(\.value) == [srtURL.absoluteString])
        check("the extension, response and content must describe the same plain format",
              proof(srtURL, plain, headers: srtHeaders) == nil && proof(srtURL, srt) == nil &&
              proof(subtitleURL, srt, headers: srtHeaders) == nil &&
              proof(srtURL, srt + Data("<script>".utf8), headers: srtHeaders) == nil &&
              proof(srtURL, srt + Data("https://hidden.example.org".utf8), headers: srtHeaders) == nil)
        check("the server may refuse sharing even on an ordinary public path",
              proof(headers: ["content-type": "text/vtt", "cache-control": "private, max-age=90"]) == nil &&
              proof(headers: ["content-type": "text/vtt", "cache-control": "no-store"]) == nil)
        let permitted = selected.release(verified: refreshed, consent: true, current: true, now: 103)
        let cors = ["content-type": "text/vtt", "access-control-allow-origin": "*"]
        let cast = proof(headers: cors)!
        let freshCast = proof(headers: cors, time: 102)!
        check("a public WebVTT must allow anonymous cross-origin reads on both checks for Cast",
              cast.release(verified: freshCast, consent: true, current: true, now: 103, forCast: true)?.url == subtitleURL &&
              selected.release(verified: freshCast, consent: true, current: true, now: 103, forCast: true) == nil &&
              cast.release(verified: refreshed, consent: true, current: true, now: 103, forCast: true) == nil &&
              cast.release(verified: freshCast, consent: true, current: false, now: 103, forCast: true) == nil &&
              cast.release(verified: freshCast, consent: false, current: true, now: 103, forCast: true) == nil)
        let otherFormat = proof(srtURL, srt, headers: ["content-type": "text/srt", "access-control-allow-origin": "*"])
        check("SRT remains outside the WebVTT receiver route", otherFormat?.allowsCast == false)
        let withSubtitle = InfuseDeepLink.playURL(stream: stream, metadata: episode, startSeconds: 754.9,
                                                  subtitle: permitted, success: success, failure: failure)!
        let subtitleItems = URLComponents(url: withSubtitle, resolvingAgainstBaseURL: false)!.queryItems!
        check("the chosen subtitle is passed as sub exactly once",
              subtitleItems.filter { $0.name == "sub" }.map(\.value) == [subtitleURL.absoluteString])
        check("the subtitle never splits the outer query and keeps the return and resume fields",
              subtitleItems.filter { $0.name != "sub" } == items && subtitleItems.count == 6
              && withSubtitle.absoluteString.contains("sub=https%3A%2F%2Fsubs.example.org%2Fcaptions%2F"))
        check("no subtitle means no sub", !items.contains { $0.name == "sub" })
        for invalid in ["file:///tmp/en.vtt", "data:text/vtt,WEBVTT", "http://subs.example.org/en.vtt",
                        "https://127.0.0.1/en.vtt", "https://[::1]/en.vtt", "https://localhost/en.vtt",
                        "https://192.168.1.5/en.vtt", "https://2130706433/en.vtt", "https://box.local/en.vtt",
                        "https://guest:pass@subs.example.org/en.vtt", "https://subs.example.org:443/en.vtt",
                        "https://subs.example.org/en.vtt?key=signed", "https://subs.example.org/en.vtt#private",
                        "https://subs.example.org/%65n.vtt", "https://subs.example.org/../en.vtt",
                        "https://subs.example.org/addon/session/en.vtt", "https://subs.example.org/abc123456789/en.vtt",
                        "https://subs.example.org/en.vtt.m3u8", "https://subs.example.org/run.sh",
                        "https://subs.example.org/en.srt?auth=1", "https://subs.example.org/signed/en.srt",
                        "https://subs.example.org/en.ass", "https://subs.example.org\\admin/en.vtt"] {
            check("reject private, ambiguous, signed and executable locators before retrieval",
                  PublicCaptionProof.address(invalid) == nil)
        }
        check("refuse redirected, header-dependent or non-WebVTT replies",
              proof(status: 302) == nil && proof(status: 206) == nil
                && proof(headers: ["content-type": "text/html"]) == nil
                && proof(headers: ["content-type": "text/vtt", "set-cookie": "session"]) == nil
                && proof(headers: ["content-type": "text/vtt", "vary": "Authorization"]) == nil
                && proof(subtitleURL, Data("#EXTM3U".utf8)) == nil
                && proof(subtitleURL, plain + Data("<script>alert()</script>".utf8)) == nil
                && proof(subtitleURL, plain + Data("https://private.example.org/file".utf8)) == nil
                && proof(subtitleURL, plain + Data(repeating: 65, count: 1_048_576)) == nil)
        let changed = proof(subtitleURL, plain + Data("Changed".utf8), time: 102)!
        let other = proof(URL(string: "https://subs.example.org/fr.vtt")!, time: 102)!
        check("no consent, stale selection, changed bytes, another URL or expired proofs release nothing",
              selected.release(verified: refreshed, consent: false, current: true, now: 103) == nil
                && selected.release(verified: refreshed, consent: true, current: false, now: 103) == nil
                && selected.release(verified: other, consent: true, current: true, now: 103) == nil
                && selected.release(verified: changed, consent: true, current: true, now: 103) == nil
                && selected.release(verified: refreshed, consent: true, current: true, now: 120) == nil
                && selected.release(verified: refreshed, consent: true, current: true, now: 101) == nil
                && selected.release(verified: proof(time: 999)!, consent: true, current: true, now: 1000) == nil)
        check("a selected local track gets an honest Infuse explanation without a URL",
              InfuseDeepLink.captionNotice(selected: true)?.contains("Infuse") == true &&
              InfuseDeepLink.captionNotice(selected: false) == nil)
        check("garbage starts are dropped", InfuseReturnPolicy.startPosition(.nan) == nil
              && InfuseReturnPolicy.startPosition(-5) == nil && InfuseReturnPolicy.startPosition(1e12) == nil)
        check("handoff keeps the profile in canonical case", handoff.profileID == "8e6a3c1d-0000-4000-8000-000000000001")

        // The callback.
        func returned(_ position: String?, played: String? = stream.absoluteString, host: String = "infuse-return") -> URL {
            var c = URLComponents(); c.scheme = "vortx"; c.host = host; c.path = "/" + token
            var q: [URLQueryItem] = []
            if let played { q.append(URLQueryItem(name: "lastPlayedUrl", value: played)) }
            if let position { q.append(URLQueryItem(name: "position", value: position)) }
            c.queryItems = q.isEmpty ? nil : q
            return c.url!
        }
        let back = InfuseReturnPolicy.parse(returned("1834"), scheme: "vortx")
        check("Infuse's success callback parses", back == .init(token: token, succeeded: true,
                                                                lastPlayedURL: stream.absoluteString, positionSeconds: 1834))
        check("the stopping point is saved against the known runtime",
              InfuseReturnPolicy.progress(for: handoff, callback: back!).map { [$0.position, $0.duration] } == [1834, 3000])
        check("past the runtime counts as finished, never beyond it",
              InfuseReturnPolicy.progress(for: handoff, callback: InfuseReturnPolicy.parse(returned("3500"), scheme: "vortx")!)?.position == 3000)
        check("closing Infuse straight away saves nothing",
              InfuseReturnPolicy.progress(for: handoff, callback: InfuseReturnPolicy.parse(returned("3"), scheme: "vortx")!) == nil)
        check("a different file saves nothing",
              InfuseReturnPolicy.progress(for: handoff, callback: InfuseReturnPolicy.parse(returned("900", played: "https://other.test/x.mkv"), scheme: "vortx")!) == nil)
        check("a callback without lastPlayedUrl still saves",
              InfuseReturnPolicy.progress(for: handoff, callback: InfuseReturnPolicy.parse(returned("900", played: nil), scheme: "vortx")!)?.position == 900)
        check("an error callback saves nothing",
              InfuseReturnPolicy.progress(for: handoff, callback: InfuseReturnPolicy.parse(returned("900", host: "infuse-error"), scheme: "vortx")!) == nil)
        let unknownRuntime = InfuseReturnPolicy.makeHandoff(token: token, stream: stream, meta: episode, profileID: "p",
                                                            durationSeconds: .infinity, now: now)
        check("without a runtime nothing is invented", unknownRuntime.durationSeconds == nil
              && InfuseReturnPolicy.progress(for: unknownRuntime, callback: back!) == nil)
        check("garbage positions parse as missing", InfuseReturnPolicy.parse(returned("nan"), scheme: "vortx")?.positionSeconds == nil
              && InfuseReturnPolicy.parse(returned("-4"), scheme: "vortx")?.positionSeconds == nil
              && InfuseReturnPolicy.parse(returned("1e300"), scheme: "vortx")?.positionSeconds == nil)
        check("other links and other schemes are not Infuse callbacks",
              InfuseReturnPolicy.parse(URL(string: "vortx://open?type=movie&id=tt1")!, scheme: "vortx") == nil
              && InfuseReturnPolicy.parse(returned("10"), scheme: "vortx-lite") == nil
              && InfuseReturnPolicy.parse(URL(string: "vortx://infuse-return/../../etc")!, scheme: "vortx") == nil
              && InfuseReturnPolicy.parse(URL(string: "vortx://infuse-return/\(token.uppercased())")!, scheme: "vortx") == nil)
        check("the scheme match ignores case", InfuseReturnPolicy.parse(returned("10"), scheme: "VortX") != nil)

        // A delayed platform rejection can only retire the exact, still unanswered registration.
        let sibling = InfuseReturnPolicy.makeHandoff(token: String(repeating: "e", count: 32), stream: stream,
            meta: episode, profileID: handoff.profileID, durationSeconds: 3_000, now: now)
        var answered = handoff
        answered.returnedPositionSeconds = 42
        check("same URL and profile with another callback survive a launch rejection",
              InfuseReturnPolicy.removingFailed(handoff, from: [sibling, handoff]) == [sibling])
        check("a stale rejection cannot erase progress or rewrite another pending queue",
              InfuseReturnPolicy.removingFailed(handoff, from: [answered, sibling]) == nil &&
              InfuseReturnPolicy.removingFailed(handoff, from: [sibling]) == nil &&
              InfuseReturnPolicy.removingFailed(handoff, from: [handoff]) == [])
        check("a failed launch without callback registration has no cleanup authority",
              InfuseReturnPolicy.removingFailed(nil, from: [sibling]) == nil)

        // The pending list.
        func aged(_ seconds: TimeInterval) -> InfuseHandoff {
            InfuseReturnPolicy.makeHandoff(token: token, stream: stream, meta: episode, profileID: "p", durationSeconds: 60,
                                           now: now.addingTimeInterval(-seconds))
        }
        check("stale handoffs expire", InfuseReturnPolicy.pruned([aged(10), aged(InfuseReturnPolicy.lifetime + 1)], now: now).count == 1)
        check("future-dated handoffs are dropped", InfuseReturnPolicy.pruned([aged(-3600)], now: now).isEmpty)
        let many = (0..<20).map { aged(Double($0)) }
        let kept = InfuseReturnPolicy.pruned(many, now: now)
        check("only the newest few are kept", kept.count == InfuseReturnPolicy.maxPending && kept.first == many.first)

        if failures > 0 { print("\n\(failures) check(s) failed"); exit(1) }
        print("\nAll Infuse return checks passed")
    }
}

import Foundation

@main
enum AppleTitleActionTests {
    static func main() throws {
        var failures: [String] = [], count = 0
        func check(_ result: Bool, _ name: String) {
            count += 1
            if !result { failures.append(name) }
        }
        let film = "https://media.fixture.invalid/trailer.mp4"
        let fallback = "PLl99DlL6b4"
        func meta(_ streams: [[String: Any]], links: [[String: String]] = []) throws -> CoreMetaItem {
            let json: [String: Any] = ["type": "movie", "id": "tt1234567", "name": "A title",
                                       "trailerStreams": streams, "links": links]
            return try JSONDecoder().decode(CoreMetaItem.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let rejected = [
            "file:///tmp/a.mp4", "http://media.fixture.invalid/file.mp4", "data:text/plain,trailer",
            "https://localhost/a.mp4", "https://127.0.0.1/a.mp4", "https://[::1]/a.mp4",
            "https://2130706433/a.mp4", "https://0x7f000001/a.mp4", "https://10.1.0.1/a.mp4",
            "https://media.local/a.mp4", "https://metadata.google.internal/a.mp4", "https://router/a.mp4",
            "https://user:pass@media.fixture.invalid/a.mp4", "https://media.fixture.invalid:8080/a.mp4",
            film + "?token=private", film + "#profile", film + "\n", film + "/../a.mp4",
            "https://media.fixture.invalid/%2e%2e/token.mp4", "https://media.fixture.invalid/manifest.json",
            "https://media.fixture.invalid/trailer.M3U8.mp4", "https://media.fixture.invalid/copy.m3u8/a.mp4",
            "https://media.fixture.invalid/a.m3u8", "https://media.fixture.invalid/path\\a.mp4",
            "https://media.fixture.invalid@localhost/file.mp4", "https://media.fixture.invalid%40localhost/file.mp4"
        ]
        for (index, raw) in rejected.enumerated() {
            let m = try meta([["url": raw], ["ytId": fallback]])
            let badLink = try meta([], links: [["category": "Trailer", "url": raw]])
            check(TrailerRequest.from(meta: badLink, explicit: true) == nil, "unsafe direct link \(index)")
            let request = TrailerRequest.from(meta: m)
            check(request?.directURL == nil && request?.youTubeID == fallback, "unsafe stream \(index) keeps fallback")
        }
        let direct = try meta([["url": film]])
        check(TrailerRequest.from(meta: direct)?.directURL?.absoluteString == film, "direct-only stream")
        let mixed = try meta([["ytId": fallback], ["url": film]])
        check(TrailerRequest.from(meta: mixed)?.nativeFullTrailerURL()?.absoluteString == film, "direct wins over fallback")
        let link = ["category": "Trailer", "url": film]
        let directLink = try meta([], links: [link])
        check(TrailerRequest.from(meta: directLink) == nil, "a new link never starts an ambient trailer")
        let explicit = TrailerRequest.from(meta: directLink, explicit: true)
        check(explicit?.directURL?.absoluteString == film && explicit?.youTubeID == nil, "explicit direct-only link")
        let both = try meta([["ytId": fallback]], links: [link])
        let selected = TrailerRequest.from(meta: both, explicit: true)
        check(selected?.playableURL?.absoluteString == film && selected?.youTubeID == fallback, "direct link with rescue ID")
        check(TrailerRequest.from(meta: both)?.youTubeID == fallback && TrailerRequest.from(meta: both)?.directURL == nil, "original preview unchanged")
        let later = try meta([["url": "file:///private"]], links: [["category":"Website", "url":film],link])
        check(TrailerRequest.from(meta: later, explicit: true)?.directURL?.absoluteString == film, "invalid first stream cannot hide a valid trailer")
        let missing = try meta([], links: [["category": "Website", "url":film], ["category":"Trailer", "name":film]])
        check(TrailerRequest.from(meta: missing, explicit: true) == nil, "ordinary links and arbitrary text are not direct media")
        for row: [String: Any] in [["infoHash": "track"], ["nzbUrl": "https://a.invalid/private.nzb"],
                                  ["externalUrl": film], ["vortxProvider":"jsplugin:private"],
                                  ["behaviorHints": ["proxyHeaders":["request":["Cookie":"private"]]]]] {
            var conflicting = row
            conflicting["url"] = film
            let candidate = try meta([conflicting])
            check(TrailerRequest.from(meta: candidate, explicit: true) == nil, "never bypass stream ownership or header rules")
            let duplicate = try meta([conflicting, ["url":film]], links:[link])
            check(TrailerRequest.from(meta: duplicate, explicit: true) == nil, "a duplicate stream or link cannot shed required authority")
            let other = "https://media.fixture.invalid/other.mp4"
            let independent = try meta([conflicting], links:[link, ["category":"Trailer", "url":other]])
            check(TrailerRequest.from(meta: independent, explicit: true)?.directURL?.absoluteString == other,
                  "independent eligible trailers remain usable")
        }
        for raw in ["  http://youtu.be/\(fallback)\n", " http://www.youtube.com/watch?v=\(fallback) "] {
            let old = try meta([], links: [["category":"Trailer", "url":raw]])
            let fallbackRequest = TrailerRequest.from(meta: old)
            check(fallbackRequest?.directURL == nil && fallbackRequest?.playableURL?.absoluteString == "https://trailer.vortx.tv/yt/\(fallback)",
                  "a legacy insecure link contributes only its video ID")
        }
        let escaped = "https://media.fixture.invalid:443/film%20title.mp4"
        let secure = try meta([["url":escaped]])
        check(TrailerRequest.from(meta: secure)?.directURL?.absoluteString == escaped, "standard port and escaped spaces are safe")
        let spoof = try meta([["ytId":"../unsafe"]], links: [["category":"Trailer", "url":"https://youtube.com.invalid/watch?v=\(fallback)"]])
        check(TrailerRequest.from(meta: spoof, explicit: true) == nil, "reject an invalid fallback ID or lookalike host")
        let good = try meta([["ytId":"bad"]], links:[["category":"Trailer", "url":"https://youtu.be/\(fallback)"]])
        check(TrailerRequest.from(meta: good, explicit: true)?.youTubeID == fallback, "valid legacy fallback")
        for id in ["tt1234567", "tmdb:11", "kitsu:42"] {
            for type in ["movie","series"] {
                let shared = VortXLink.titleShareURL(type: type, id: id)
                check(shared.flatMap { VortXLink.parse($0) } == VortXLink(type: type, id: id),
                      "canonical public title round-trips with its exact type")
            }
        }
        let input = VortXLink.parse("https://vortx.tv/watch/series/tt1234567?s=2&e=3&t=180&play=1&user=private#profile")!
        check(VortXLink.titleShareURL(type: input.type, id: input.id)?.absoluteString == "https://vortx.tv/watch/series/tt1234567",
              "share drops episode, time, play intent, extra query and fragment")
        for id in ["", "custom:12345", "tt1234567:1:2", "tt1234567\n", "tt1234567?user=secret", "tt1234567#x",
                   "tt1234567%2Fprivate", "tmdb:1/secret", "tmdb:0", "https://x.invalid/token", "tt000001@example.invalid"] {
            check(VortXLink.titleShareURL(type:"movie", id:id) == nil, "deny non-public or decorated ID")
        }
        check(VortXLink.titleShareURL(type:"live", id:"tt1234567") == nil, "no live stream sharing through title action")
        if !failures.isEmpty {
            print("Failed \(failures.count) of \(count) Apple title action checks: \(failures.joined(separator: ", "))")
            exit(1)
        }
        print("Apple title actions passed \(count) checks")
    }
}

import Foundation

enum DiagnosticsLog {
    static func log(_ category: String, _ message: String) {
        precondition(category == "trailer")
        Pages.shared.logged(message)
    }
}

/// Every request of the lookup ends here, never on a network. The pages below are shortened recordings.
final class Pages: @unchecked Sendable {
    struct Reply {
        var status = 200
        var body = ""
        var location: String?
        /// Sends the headers and nothing after them.
        var hangs = false
    }
    static let shared = Pages()
    private let lock = NSLock()
    private var replies: [(start: String, reply: Reply)] = []
    private var asked: [URLRequest] = []
    private var stopped = 0
    private var lines: [String] = []

    func script(_ pages: [(String, Reply)]) {
        lock.withLock { replies = pages; asked = []; stopped = 0; lines = [] }
    }
    var requests: [URLRequest] { lock.withLock { asked } }
    /// The hosts in the order they were asked, without their domain.
    var hosts: [String] { requests.map { $0.url!.host! } }
    var stops: Int { lock.withLock { stopped } }
    var log: [String] { lock.withLock { lines } }
    func logged(_ line: String) { lock.withLock { lines.append(line) } }
    func ended() { lock.withLock { stopped += 1 } }

    func respond(to request: URLRequest) -> Reply {
        lock.withLock {
            asked.append(request)
            return replies.first { request.url!.absoluteString.hasPrefix($0.start) }?.reply ?? Reply(status: 404)
        }
    }
}

final class PageProtocol: URLProtocol, @unchecked Sendable {
    private var open = true
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { if open { Pages.shared.ended() } }
    override func startLoading() {
        let reply = Pages.shared.respond(to: request)
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil,
                                       headerFields: reply.location.map { ["Location": $0] })!
        if let location = reply.location {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: location)!), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        guard !reply.hangs else { return }
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
        open = false
    }
}

private let graph = "https://query.wikidata.org/sparql"
private let filmPage = "https://tv.apple.com/us/movie/umc.cmc.film1"
private let showPage = "https://tv.apple.com/us/show/umc.cmc.show1"
private let master = "https://play-edge.itunes.apple.com/WebObjects/MZPlayLocal.woa/hls/playlist.m3u8"
private let media = "https://vod-ap-amt.tv.apple.com/clip"
private let filmList = "https://www.rottentomatoes.com/m/a_film_2024/videos"
private let showList = "https://www.rottentomatoes.com/tv/a_show/videos"
private let platform = "https://link.theplatform.com/s/feed/media/"
private let files = "https://video.fandango.com/MPX/video"

private func ids(store: String? = "umc.cmc.film1", list: String? = "m/a_film_2024") -> Pages.Reply {
    let row = [("shelf", list), ("store", store)].compactMap { name, value in
        value.map { "\"\(name)\" : { \"type\" : \"literal\", \"value\" : \"\($0)\" }" }
    }.joined(separator: ", ")
    return .init(body: "{ \"head\" : { \"vars\" : [ \"store\", \"shelf\" ] }, \"results\" : { \"bindings\" : [ { \(row) } ] } }")
}

private func page(_ address: String? = master + "?cc=us&amp;id=1") -> Pages.Reply {
    let clip = address.map { "<meta property=\"og:video\" content=\"\($0)\"> <meta property=\"og:video:duration\" content=\"10140\"> " } ?? ""
    return .init(body: "<!DOCTYPE html><html><head><meta property=\"og:type\" content=\"video.movie\"> \(clip)"
        + "<meta property=\"og:video:actor\" content=\"Somebody\"></head><body>" + String(repeating: "x", count: 400_000))
}

private struct Variant {
    var name = "a", range: String? = "SDR", picture = "avc1.640028", sound = "mp4a.40.2", group = "audio-stereo-160"
    var size = "1920x800", rate = 8_000_000
    var host = media
}

private func sounds(_ languages: [String], groups: [String] = ["audio-stereo-160"]) -> String {
    groups.flatMap { group in languages.enumerated().flatMap { index, language in [
        "#EXT-X-MEDIA:TYPE=AUDIO,LANGUAGE=\"\(language)\",GROUP-ID=\"\(group)\",NAME=\"Described, slowly\",DEFAULT=NO,"
            + "CHARACTERISTICS=\"public.accessibility.describes-video\",URI=\"\(media)/\(group)-\(language)-described.m3u8\"",
        "#EXT-X-MEDIA:TYPE=AUDIO,LANGUAGE=\"\(language)\",GROUP-ID=\"\(group)\",NAME=\"Plain, as spoken\","
            + "DEFAULT=\(index == 0 ? "YES" : "NO"),URI=\"\(media)/\(group)-\(language).m3u8\""
    ] } }.joined(separator: "\n") + "\n#EXT-X-MEDIA:TYPE=SUBTITLES,LANGUAGE=\"fr\",GROUP-ID=\"subs\",URI=\"\(media)/subs.m3u8\"\n"
}

private func list(_ variants: [Variant] = [.init()], sound: String = sounds(["en-US"])) -> Pages.Reply {
    .init(body: "#EXTM3U\n#EXT-X-SESSION-DATA:DATA-ID=\"com.apple.hls.title\",VALUE=\"A film, a title\"\n" + sound + variants.map {
        "#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=\($0.rate / 2),BANDWIDTH=\($0.rate)" + ($0.range.map { ",VIDEO-RANGE=\($0)" } ?? "")
            + ",CLOSED-CAPTIONS=NONE,CODECS=\"\($0.sound),\($0.picture)\",AUDIO=\"\($0.group)\",FRAME-RATE=23.976,"
            + "RESOLUTION=\($0.size)\n\($0.host)/\($0.name).m3u8\n"
    }.joined())
}

private func segments(_ seconds: [Double] = [60.5, 60.5, 20.7], end: String = "#EXT-X-ENDLIST\n", extra: String = "",
                      host: String = "") -> Pages.Reply {
    .init(body: "#EXTM3U\n#EXT-X-TARGETDURATION:61\n\(extra)#EXT-X-MAP:URI=\"\(host)start.mp4\"\n"
        + seconds.enumerated().map { "#EXTINF:\($1),\t\n\(host)part\($0).mp4\n" }.joined() + end)
}

private let pictureOnly = Pages.Reply(body: "ftyp moov trak vide avc1 mvex")
private let withCaptions = Pages.Reply(body: "ftyp moov trak vide avc1 trak clcp c608 mvex")

private func apple(_ page: Pages.Reply = page(), at address: String = filmPage, list: Pages.Reply = list(),
                   segments: Pages.Reply = segments(), start: Pages.Reply = pictureOnly) -> [(String, Pages.Reply)] {
    [(address, page), (master, list), (media + "/start.mp4", start), (media, segments)]
}

private func entry(_ title: String, _ seconds: String = "120.5", id: String = "one", kind: String = "TRAILER",
                   red: Bool = false, file: String? = nil) -> String {
    "{\"file\":\"\(file ?? platform + id + "?formats=MPEG4,M3U")\",\"type\":\"hls\",\"isRedBand\":\(red),\"title\":\"\(title)\","
        + "\"durationInSeconds\":\"\(seconds)\",\"videoType\":\"\(kind)\"}"
}

private func shelf(_ entries: [String]) -> Pages.Reply {
    .init(body: "<html><script id=\"other\">[]</script>" + String(repeating: "y", count: 60_000)
        + "<script id=\"videos\" type=\"application/json\">[\(entries.joined(separator: ","))]</script>" + String(repeating: "z", count: 200_000))
}

private func menu(_ sizes: [(Int, Int)] = [(1080, 5_102_000)], host: String = files) -> Pages.Reply {
    .init(body: "<smil xmlns=\"http://www.w3.org/2005/SMIL21/Language\"><body><seq><switch>" + sizes.map {
        "<video src=\"\(host)/\($0.0)-\($0.1).mp4\" system-bitrate=\"\($0.1)\" height=\"\($0.0)\" width=\"\($0.0 * 16 / 9)\" type=\"video/mp4\"/>"
    }.joined() + "</switch></seq></body></smil>")
}

private func tomatoes(_ entries: [String] = [entry("A Film: Trailer 1")], at address: String = filmList,
                      menu: Pages.Reply = menu()) -> [(String, Pages.Reply)] {
    [(address, shelf(entries)), (platform, menu)]
}

private func source(limit: Duration = .seconds(4)) -> DirectTrailerSource {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [PageProtocol.self]
    return DirectTrailerSource(session: URLSession(configuration: configuration), limit: limit)
}

private func find(_ pages: [(String, Pages.Reply)], in place: DirectTrailerSource? = nil, id: String = "tt0816692", type: String = "movie",
                  languages: [String] = ["en"], localized: Bool = false) async -> DirectTrailerSource.Clip? {
    Pages.shared.script(pages)
    return await (place ?? source()).clip(id: id, type: type, languages: languages, hasLocalized: localized)
}

@main enum DirectTrailerSourceTests {
    static func main() async {
        await testApple()
        await testVariants()
        await testShelf()
        await testLanguages()
        await testLayouts()
        await testHosts()
        await testTitles()
        await testMemory()
        await testLimits()
        testReport()
    }

    static let pages = Pages.shared
    static let known = (graph, ids())
    static let appleHosts = ["query.wikidata.org", "tv.apple.com", "play-edge.itunes.apple.com", "vod-ap-amt.tv.apple.com", "vod-ap-amt.tv.apple.com"]
    static let shelfHosts = ["www.rottentomatoes.com", "link.theplatform.com"]

    static func testApple() async {
        let whole = await find([known] + apple() + tomatoes())
        precondition(whole == .init(source: "apple", picture: URL(string: media + "/a.m3u8")!,
                                    sound: URL(string: media + "/audio-stereo-160-en-US.m3u8")!, height: 800, seconds: 141.7))
        precondition(pages.hosts == appleHosts, "a whole clip from the first page asks nobody else")
        precondition(pages.requests[2].url!.query == "cc=us&id=1", "the address is read as the page means it")
        for request in pages.requests {
            precondition(request.url!.scheme == "https" && request.httpMethod == "GET" && request.httpBody == nil)
            precondition(request.value(forHTTPHeaderField: "User-Agent") == "Mozilla/5.0")
            precondition(request.value(forHTTPHeaderField: "Cookie") == nil && request.value(forHTTPHeaderField: "Authorization") == nil)
        }

        let without = await find([known] + apple(page(nil)) + tomatoes())
        precondition(without?.source == "rt" && pages.hosts == Array(appleHosts.prefix(2)) + shelfHosts)
        let short = apple(segments: segments([31.7]))
        let longer = await find([known] + short + tomatoes())
        precondition(longer?.source == "rt", "half a minute gives way to a real trailer")
        let only = await find([known] + short + tomatoes([entry("A Film: Teaser Trailer")]))
        precondition(only?.source == "apple" && only?.seconds == 31.7, "and is better than none")

        // The player's demuxer stops at a caption track after two seconds. The master does not mention that track.
        let captions = await find([known] + apple(start: withCaptions) + tomatoes())
        precondition(captions?.source == "rt")
        // Some clips are one large file, and the opening is a range of it.
        let ranged = segments().body.replacingOccurrences(of: "start.mp4\"", with: "start.mp4\",BYTERANGE=\"29@0\"")
        let large = await find([known] + apple(segments: .init(body: ranged), start: .init(body: pictureOnly.body + String(repeating: "trak", count: 40_000))))
        precondition(large?.source == "apple" && pages.requests.last?.value(forHTTPHeaderField: "Range") == "bytes=0-28")
        for range in ["29@7", "900000@0", "0@0", "x", ""] {
            let odd = segments().body.replacingOccurrences(of: "start.mp4\"", with: "start.mp4\",BYTERANGE=\"\(range)\"")
            let refused = await find([known] + apple(segments: .init(body: odd)))
            precondition(refused == nil, range)
        }
        for broken in [segments(end: ""), segments([]), segments([.infinity]), segments(extra: "#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://key\"\n"),
                       segments(host: "https://other.example/")] {
            let refused = await find([known] + apple(segments: broken))
            precondition(refused == nil, "an open, locked or empty clip is no whole trailer")
        }
        print("Direct trailer whole, short, missing and unreadable clips passed")
    }

    static func testVariants() async {
        func pick(_ variants: [Variant], sound: String = sounds(["en"], groups: ["audio-stereo-160", "audio-atmos"])) async -> String? {
            await find([known] + apple(list: list(variants, sound: sound)))?.picture.lastPathComponent
        }
        let mixed: [Variant] = [
            .init(name: "pq", range: "PQ", picture: "hvc1.2.20000000.L123.B0"), .init(name: "dv", range: "PQ", picture: "dvh1.05.03"),
            .init(name: "dvsdr", range: "SDR", picture: "dvh1.05.03"), .init(name: "hlg", range: "HLG"),
            .init(name: "uhd", size: "3840x2160"), .init(name: "small", size: "1280x534", rate: 3_000_000),
            .init(name: "low", rate: 5_000_000), .init(name: "good", rate: 9_900_000), .init(name: "heavy", rate: 17_000_000),
            .init(name: "surround", sound: "ec-3", group: "audio-atmos", rate: 9_950_000)
        ]
        let best = await pick(mixed), reversed = await pick(mixed.reversed())
        precondition(best == "good.m3u8" && reversed == "good.m3u8", "the full size, plain colours and a rate that keeps up")
        let bright = await pick(Array(mixed.prefix(4)))
        precondition(bright == nil, "an HDR or Dolby Vision picture never reaches a trailer")
        let heavy = await pick([.init(name: "x", rate: 17_000_000), .init(name: "y", rate: 13_000_000)])
        precondition(heavy == "y.m3u8", "with nothing lighter in full size, the lightest")
        let surround = await pick([.init(name: "s", sound: "ec-3", group: "audio-atmos")])
        precondition(surround == "s.m3u8")
        let unnamed = await pick([.init(name: "plain", range: nil)])
        precondition(unnamed == "plain.m3u8", "a list without a range is an ordinary picture")
        let silent = await pick([.init(group: "audio-gone")])
        precondition(silent == nil, "never a picture without its sound")
        print("Direct trailer size, colour, rate and sound passed")
    }

    static func testShelf() async {
        // Recorded titles, in the order of the page.
        let noise = [
            entry("A Show: Season 8 Opening Credits", "106.5", id: "bad1"), entry("A Show: Season 2 Opening Title Sequence", "83", id: "bad2"),
            entry("A Show: Season 8 Episode 4 Trailer", "129", id: "bad3"), entry("A Show: Season 7 Teaser Trailer - In Production", "122", id: "bad4"),
            entry("A Show: Season 1 Teaser", "85", id: "bad5"), entry("A Show: Season 2 'Date Announcement' Trailer", "99", id: "bad6"),
            entry("A Show: Season 1 Episode 5 Sneak Peek - Goats", "99", id: "bad7"), entry("A Show: Season 7 Comic-Con Preview", "60", id: "bad8"),
            entry("A Show: Season 3 First Look - In Production", "120", id: "bad9"), entry("A Show: Featurette - Making the Trailer", "120", id: "bad10"),
            entry("A Show: Trailer Clip", "120", id: "bad11"), entry("5 Trailers You Missed", "300", id: "bad12", kind: "SERIES"),
            entry("Trailer Town: Season 1 Promo", "90", id: "bad13"), entry("A Show: Season 1 Trailer", "90", id: "bad14", red: true),
            entry("A Show: Season 1 Trailer", "inf", id: "bad15"), entry("A Show: Series Finale Trailer", "90", id: "bad16")
        ]
        func pick(_ entries: [String], type: String = "series") async -> String? {
            let series = type == "series"
            let clip = await find([(graph, ids(store: nil, list: series ? "tv/a_show" : "m/a_film_2024"))]
                + tomatoes(entries, at: series ? showList : filmList), type: type)
            precondition(clip == nil || clip?.source == "rt" && clip?.sound == nil)
            return pages.requests.last { $0.url!.host == "link.theplatform.com" }?.url!.lastPathComponent
        }
        let first = await pick(noise + [entry("A Show: Season 8 Trailer", "112", id: "s8"), entry("A Show: Season 2 'CCXP' Trailer", "154", id: "s2"),
                                        entry("A Show: Season 1 Trailer", "160", id: "s1")])
        precondition(first == "s1", "the first season gives nothing away")
        let whole = await pick([entry("A Show: Season 3 Trailer", id: "s3"), entry("A Show: Trailer", id: "all")])
        precondition(whole == "all")
        let later = await pick([entry("A Show: Season 10 Trailer", id: "s10"), entry("A Show: Season 3 Trailer", id: "s3")])
        precondition(later == "s3", "otherwise the earliest season there is")
        let last = await pick([entry("A Show: Final Season Trailer", id: "end"), entry("A Show: Season 3 Trailer", id: "s3")])
        precondition(last == "s3", "a season without a number is a late one")
        for bad in noise {
            let none = await pick([bad])
            precondition(none == nil, bad)
        }
        let film = await pick([entry("A Film: Part Two: Teaser Trailer", id: "tease"), entry("A Film: Part Two: Trailer 3", "30.5", id: "spot"),
                               entry("A Film: Part Two: Trailer 2", "183.392", id: "two"), entry("A Film: Part Two: Trailer 1", id: "one")], type: "movie")
        precondition(film == "two", "the newest real trailer that is not cut to half a minute")
        let brief = await pick([entry("A Film: Trailer 1", "30.5", id: "spot")], type: "movie")
        precondition(brief == "spot")

        func file(_ sizes: [(Int, Int)]) async -> DirectTrailerSource.Clip? {
            await find([(graph, ids(store: nil))] + tomatoes(menu: menu(sizes)))
        }
        let many = await file([(2160, 9_000_000), (1080, 8_000_000), (1080, 5_102_000), (1080, 19_516_000), (720, 4_009_000)])
        precondition(many == .init(source: "rt", picture: URL(string: files + "/1080-8000000.mp4")!, sound: nil, height: 1080, seconds: 120.5))
        precondition(pages.requests.last?.url?.query == "format=SMIL", "the old query asks for other files")
        let single = await file([(1080, 19_516_000)])
        precondition(single?.height == 1080)
        let straight = await find([(graph, ids(store: nil))] + tomatoes([entry("A Film: Trailer 1", file: files + "/film.mp4")]))
        precondition(straight?.picture.absoluteString == files + "/film.mp4" && pages.hosts.last == "www.rottentomatoes.com")
        print("Direct trailer titles, seasons, spoilers and file sizes passed")
    }

    static func testLanguages() async {
        func ask(_ languages: [String], listed: [String], localized: Bool = false) async -> DirectTrailerSource.Clip? {
            let page = languages.first == "fr" ? filmPage.replacingOccurrences(of: "/us/", with: "/fr/") : filmPage
            return await find([known] + apple(at: page, list: list(sound: sounds(listed))) + tomatoes(), languages: languages, localized: localized)
        }
        let foreign = await ask(["en"], listed: ["ja"], localized: true)
        precondition(foreign?.sound?.lastPathComponent == "audio-stereo-160-ja.m3u8", "English first takes what there is")
        let nobody = await ask([], listed: ["de-DE", "en"])
        precondition(nobody?.sound?.lastPathComponent == "audio-stereo-160-de-DE.m3u8", "without a wish, the clip's own first sound")
        let english = await ask(["en", "fr"], listed: ["de", "fr-FR", "en"])
        precondition(english?.sound?.lastPathComponent == "audio-stereo-160-en.m3u8")
        let own = await ask(["fr", "en"], listed: ["en", "fr-CA", "fr-FR"], localized: true)
        precondition(own?.source == "apple" && own?.sound?.lastPathComponent == "audio-stereo-160-fr-CA.m3u8", "the viewer's own language wins")
        let kept = await ask(["fr", "en"], listed: ["en"], localized: true)
        precondition(kept == nil && !pages.hosts.contains("www.rottentomatoes.com"), "a localized clip stays the choice")
        let fallback = await ask(["fr", "en"], listed: ["en"])
        precondition(fallback?.source == "apple" && fallback?.sound?.lastPathComponent == "audio-stereo-160-en.m3u8")
        let shelfOnly = await find([(graph, ids(store: nil))] + tomatoes(), languages: ["fr"])
        precondition(shelfOnly?.source == "rt", "and with no localized clip at all, either page will do")
        for (languages, country) in [(["de", "en"], "de"), (["pt"], "br"), (["ja"], "jp"), (["en", "de"], "us"), ([], "us"), (["xx"], "us")] {
            _ = await find([known], languages: languages)
            precondition(pages.requests[1].url!.path == "/\(country)/movie/umc.cmc.film1", "the page of a country speaks its language")
        }
        print("Direct trailer language rules passed")
    }

    static func testLayouts() async {
        let junk = Pages.Reply(body: "<html><head><title>Something new</title></head><body></body></html>")
        let huge = Pages.Reply(body: String(repeating: "#EXT-X-UNKNOWN\n", count: 100_000))
        for (graphs, apples) in [(junk, apple()), (Pages.Reply(body: "{\"results\":{\"bindings\":[]}}"), apple()), (Pages.Reply(), apple()),
                                 (ids(), apple(junk)), (ids(), apple(.init(body: String(repeating: "h", count: 400_000)))),
                                 (ids(), apple(list: junk)), (ids(), apple(list: huge)), (ids(), apple(list: .init(status: 403))),
                                 (ids(), apple(segments: junk)), (ids(), apple(start: .init(status: 404)))] {
            let nothing = await find([(graph, graphs)] + apples)
            precondition(nothing == nil)
        }
        for shelves in [[(filmList, junk)], [(filmList, .init(body: "<script id=\"videos\">[{\"title\":"))],
                        [(filmList, .init(body: "<script id=\"videos\">{\"items\":[]}</script>"))],
                        [(filmList, .init(body: "<script id=\"videos\">" + String(repeating: " ", count: 1_200_000) + "</script>"))],
                        tomatoes([]), tomatoes(["{\"title\":\"A Film: Trailer\"}", "7"]), tomatoes(menu: junk), tomatoes(menu: menu([])),
                        tomatoes(menu: menu([(2160, 9_000_000)]))] as [[(String, Pages.Reply)]] {
            let nothing = await find([(graph, ids(store: nil))] + shelves)
            precondition(nothing == nil)
        }
        print("Direct trailer changed and oversized pages passed")
    }

    static func testHosts() async {
        let trap = "https://tv.apple.com.example/x.m3u8"
        for address in [trap, "http://play.itunes.apple.com/x.m3u8", "https://user:pass@play.itunes.apple.com/x.m3u8",
                        "https://play.itunes.apple.com:8443/x.m3u8", "file:///etc/hosts", "https://127.0.0.1/x.m3u8"] {
            let nothing = await find([known] + apple(page(address)))
            precondition(nothing == nil && pages.hosts == ["query.wikidata.org", "tv.apple.com", "www.rottentomatoes.com"], address)
        }
        let moved = await find([known, (filmPage + "/", page()), (filmPage, .init(status: 302, location: filmPage + "/a-film"))] + apple())
        precondition(moved?.source == "apple", "the page may move within its own host")
        for (start, target) in [(filmPage, trap), (master, trap), (media, "http://vod-ap-amt.tv.apple.com/a.m3u8")] {
            let nothing = await find([known, (start, .init(status: 302, location: target))] + apple())
            precondition(nothing == nil && !pages.requests.contains { $0.url!.absoluteString == target }, "a redirect cannot lead elsewhere")
        }
        let picture = await find([known] + apple(list: list([.init(host: "https://cdn.example")])))
        precondition(picture == nil)
        let sound = await find([known] + apple(list: list(sound: sounds(["en"]).replacingOccurrences(of: media, with: "https://cdn.example"))))
        precondition(sound == nil)
        for shelves in [tomatoes([entry("A Film: Trailer", file: "https://cdn.example/film.mp4")]), tomatoes(menu: menu(host: "https://cdn.example")),
                        tomatoes(menu: menu(host: "http://video.fandango.com"))] {
            let nothing = await find([(graph, ids(store: nil))] + shelves)
            precondition(nothing == nil && !pages.hosts.contains("cdn.example"))
        }
        precondition(DirectTrailerSource.serves(URL(string: media + "/a.m3u8")!) && DirectTrailerSource.serves(URL(string: files + "/a.mp4")!))
        for other in ["https://m.googlevideo.com/videoplayback", "https://tv.apple.com/us/movie/x", "http://video.fandango.com/a.mp4"] {
            precondition(!DirectTrailerSource.serves(URL(string: other)!))
        }
        print("Direct trailer foreign hosts, redirects and credentials passed")
    }

    static func testTitles() async {
        for (id, type) in [("kitsu:1", "series"), ("tt0816692", "channel"), ("tt12\"}", "movie"), ("tt", "movie"), ("tmdb:tv:9", "movie"),
                           ("tmdb:movie:9", "series"), ("tmdb:9:1:2", "series"), ("tmdb:", "movie"), ("tt0816692:1:2", "series"), ("", "movie")] {
            let nothing = await find([known] + apple(), id: id, type: type)
            precondition(nothing == nil && pages.requests.isEmpty, id)
        }
        for (id, type, needle) in [("tt0816692", "movie", "wdt:P345 \"tt0816692\""), ("tmdb:157336", "movie", "wdt:P4947 \"157336\""),
                                   ("tmdb:movie:157336", "movie", "wdt:P4947 \"157336\""), ("tmdb:tv:95396", "series", "wdt:P4983 \"95396\"")] {
            _ = await find([(graph, ids(store: "umc.cmc.any1", list: "tv/a_show"))], id: id, type: type)
            let query = URLComponents(url: pages.requests[0].url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "query" }!.value!
            let isFilm = type == "movie"
            precondition(query.contains(needle) && query.contains(isFilm ? "wdt:P9586" : "wdt:P9751") && query.contains("wdt:P1258"), query)
            precondition(pages.requests[1].url!.path == "/us/\(isFilm ? "movie" : "show")/umc.cmc.any1")
            precondition(pages.requests.count == (isFilm ? 2 : 3), "a film never opens the list of a show")
        }
        let strange = await find([(graph, ids(store: "umc.cmc.x/../../y", list: "m/a_film/../../x"))])
        precondition(strange == nil && pages.requests.count == 1)
        let show = await find([(graph, ids(store: "umc.cmc.show1", list: "m/a_film_2024"))] + apple(at: showPage), type: "series")
        precondition(show?.source == "apple")
        print("Direct trailer exact ids passed")
    }

    static func testMemory() async {
        let place = source()
        let first = await find([known] + apple(), in: place)
        let again = await find([], in: place)
        precondition(first != nil && again == first && pages.requests.isEmpty, "a title is looked up once")
        let other = await find([], in: place, languages: ["fr"])
        precondition(other == nil && !pages.requests.isEmpty, "another language is another question")
        let none = source()
        _ = await find([(graph, ids(store: nil, list: nil))], in: none)
        let stillNone = await find([known] + apple(), in: none)
        precondition(stillNone == nil && pages.requests.isEmpty, "and so is a title without a clip")
        for failure in [Pages.Reply(status: 503), .init(status: 429)] {
            let shaky = source()
            _ = await find([(graph, failure)], in: shaky)
            let later = await find([known] + apple(), in: shaky)
            precondition(later != nil, "a server that is busy says nothing about the title")
        }

        // The player gave up on it. The next press takes the other page.
        await place.forget(first!.picture)
        let instead = await find([known] + apple() + tomatoes(), in: place)
        precondition(instead?.source == "rt")
        await place.forget(instead!.picture)
        let nothing = await find([known] + apple() + tomatoes(), in: place)
        precondition(nothing == nil)

        // Two at once share one lookup, and one of them leaving does not end it.
        let shared = source()
        pages.script([known] + apple())
        async let one = shared.clip(id: "tt0816692", type: "movie", languages: ["en"], hasLocalized: false)
        async let two = shared.clip(id: "tt0816692", type: "movie", languages: ["en"], hasLocalized: false)
        let both = await [one, two]
        precondition(both[0] != nil && both[0] == both[1] && pages.requests.count == 5)
        print("Direct trailer memory, failures and one lookup at a time passed")
    }

    static func testLimits() async {
        let place = source(limit: .milliseconds(300))
        let started = Date()
        let late = await find([known, (filmPage, .init(hangs: true))] + tomatoes(), in: place)
        precondition(late == nil && Date().timeIntervalSince(started) < 1.5 && !pages.hosts.contains("www.rottentomatoes.com"))
        let next = await find([known] + apple(), in: place)
        precondition(next != nil, "running out of time is not the same as finding nothing")
        let short = await find([known, (filmList, .init(hangs: true))] + apple(segments: segments([31.7])), in: source(limit: .milliseconds(300)))
        precondition(short?.source == "apple", "what was found before the time ran out still counts")

        // Leaving ends the request that is open, and pressing again starts afresh.
        let left = source()
        pages.script([known, (filmPage, .init(hangs: true))])
        let press = Task { await left.clip(id: "tt0816692", type: "movie", languages: ["en"], hasLocalized: false) }
        while pages.requests.count < 2 { try? await Task.sleep(for: .milliseconds(10)) }
        press.cancel()
        let gone = await press.value
        precondition(gone == nil && Date().timeIntervalSince(started) < 4)
        for _ in 0..<100 where pages.stops == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        precondition(pages.stops == 1 && pages.requests.count == 2, "nothing goes on in the background")
        let back = await find([known] + apple(), in: left)
        precondition(back != nil)
        print("Direct trailer time limit and cancellation passed")
    }

    static func testReport() {
        pages.script([])
        DirectTrailerSource.report(.init(source: "apple", picture: URL(string: media + "/a.m3u8")!, sound: nil, height: 800, seconds: 141.7), since: Date())
        DirectTrailerSource.report("none", since: Date())
        precondition(pages.log[0].hasPrefix("lookup source=apple height=800 seconds=141 ms=") && !pages.log[0].contains("http"))
        precondition(pages.log[1].hasPrefix("lookup source=none height=0 seconds=0 ms="))
        print("Direct trailer log line passed")
    }
}

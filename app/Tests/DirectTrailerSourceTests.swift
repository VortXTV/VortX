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
    private var stopped = 0, turn = 0
    private var lines: [String] = []

    func script(_ pages: [(String, Reply)]) {
        lock.withLock { replies = pages; asked = []; stopped = 0; lines = []; turn += 1 }
    }
    var requests: [URLRequest] { lock.withLock { asked } }
    var hosts: [String] { requests.map { $0.url!.host! } }
    var stops: Int { lock.withLock { stopped } }
    var log: [String] { lock.withLock { lines } }
    func logged(_ line: String) { lock.withLock { lines.append(line) } }
    /// A request of an earlier script may end late, and is not counted.
    var round: Int { lock.withLock { turn } }
    func ended(_ round: Int) { lock.withLock { if round == turn { stopped += 1 } } }

    func respond(to request: URLRequest) -> Reply {
        lock.withLock {
            asked.append(request)
            return replies.first { request.url!.absoluteString.hasPrefix($0.start) }?.reply ?? Reply(status: 404)
        }
    }
}

final class PageProtocol: URLProtocol, @unchecked Sendable {
    private var open = true
    private let round = Pages.shared.round
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { if open { Pages.shared.ended(round) } }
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

private func shelf(_ entries: [String], of name: String) -> Pages.Reply {
    .init(body: "<html><head><title>\(name) - Trailers & Videos | Rotten Tomatoes</title></head><script id=\"other\">[]</script>" + String(repeating: "y", count: 60_000)
        + "<script id=\"videos\" type=\"application/json\">[\(entries.joined(separator: ","))]</script>" + String(repeating: "z", count: 200_000))
}

private func menu(_ sizes: [(Int, Int)] = [(1080, 5_102_000)], host: String = files) -> Pages.Reply {
    .init(body: "<smil xmlns=\"http://www.w3.org/2005/SMIL21/Language\"><body><seq><switch>" + sizes.map {
        "<video src=\"\(host)/\($0.0)-\($0.1).mp4\" system-bitrate=\"\($0.1)\" height=\"\($0.0)\" width=\"\($0.0 * 16 / 9)\" type=\"video/mp4\"/>"
    }.joined() + "</switch></seq></body></smil>")
}

private func tomatoes(_ entries: [String] = [entry("A Film: Trailer 1")], of name: String = "A Film", at address: String = filmList,
                      menu: Pages.Reply = menu()) -> [(String, Pages.Reply)] {
    [(address, shelf(entries, of: name)), (platform, menu)]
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
        await testSound()
        await testOrder()
        await testVariants()
        await testShelf()
        await testRecordedLists()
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
    static let short = [("A Film: Trailer 1", "30.03")].map { entry($0, $1) }

    static func testApple() async {
        let whole = await find([known] + apple())
        precondition(whole == .init(source: "apple", picture: URL(string: media + "/a.m3u8")!,
                                    sound: URL(string: media + "/audio-stereo-160-en-US.m3u8")!, height: 800, seconds: 141.7))
        precondition(pages.requests.first { $0.url!.host == "play-edge.itunes.apple.com" }?.url!.query == "cc=us&id=1",
                     "the address is read as the page means it")
        for request in pages.requests {
            precondition(request.url!.scheme == "https" && request.httpMethod == "GET" && request.httpBody == nil)
            precondition(request.value(forHTTPHeaderField: "User-Agent") == "Mozilla/5.0")
            precondition(request.value(forHTTPHeaderField: "Cookie") == nil && request.value(forHTTPHeaderField: "Authorization") == nil)
        }
        let without = await find([known] + apple(page(nil)))
        precondition(without == nil && Set(pages.hosts) == ["query.wikidata.org", "tv.apple.com", "www.rottentomatoes.com"])

        // The player's demuxer stops at a caption track after two seconds. The master does not mention that track.
        let captions = await find([known] + apple(start: withCaptions))
        precondition(captions == nil)
        // Some clips are one large file, and the opening is a range of it.
        let ranged = segments().body.replacingOccurrences(of: "start.mp4\"", with: "start.mp4\",BYTERANGE=\"29@0\"")
        let large = await find([known] + apple(segments: .init(body: ranged), start: .init(body: pictureOnly.body + String(repeating: "trak", count: 40_000))))
        precondition(large?.source == "apple" && pages.requests.contains { $0.value(forHTTPHeaderField: "Range") == "bytes=0-28" })
        for range in ["29@7", "900000@0", "0@0", "x", ""] {
            let odd = segments().body.replacingOccurrences(of: "start.mp4\"", with: "start.mp4\",BYTERANGE=\"\(range)\"")
            let refused = await find([known] + apple(segments: .init(body: odd)))
            precondition(refused == nil, range)
        }
        for host in ["vod-ap-amt", "vod-fa-aoc", "vod-ak-svod"] {
            let place = "https://\(host).tv.apple.com/clip"
            let other = await find([known, (place + "/start.mp4", pictureOnly), (place, segments())]
                + apple(list: list([.init(host: place)], sound: sounds(["en"]).replacingOccurrences(of: media, with: place))))
            precondition(other?.picture.host == host + ".tv.apple.com" && other?.sound?.host == other?.picture.host)
        }
        print("Direct trailer clip without a name, its captions and its hosts passed")
    }

    /// 104 seconds in parts of four, and what a list with a hole in it looks like.
    static let steady = segments(Array(repeating: 4, count: 26))
    static let broken: [(String, Pages.Reply)] = [
        ("open", segments(end: "")), ("empty", segments([])), ("endless", segments([.infinity])), ("elsewhere", segments(host: "https://other.example/")),
        ("locked", segments(extra: "#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://key\"\n")),
        ("gap", .init(body: steady.body.replacingOccurrences(of: "\t\npart15", with: "\t\n#EXT-X-GAP\npart15"))),
        ("lost address", .init(body: steady.body.replacingOccurrences(of: "part15.mp4\n", with: ""))),
        ("lost last address", .init(body: steady.body.replacingOccurrences(of: "part25.mp4\n", with: ""))),
        ("lost length", .init(body: steady.body.replacingOccurrences(of: "#EXTINF:4.0,\t\npart15.mp4", with: "part15.mp4")))
    ]

    static func testSound() async {
        func ask(picture: Pages.Reply = steady, sound: Pages.Reply = steady) async -> DirectTrailerSource.Clip? {
            await find([known, (media + "/audio", sound)] + apple(segments: picture))
        }
        for (name, list) in broken {
            precondition(list.body != steady.body, name)
            let silent = await ask(sound: list), blind = await ask(picture: list)
            precondition(silent == nil && blind == nil, "\(name): a hole, a lock or no end is no whole trailer")
        }
        let denied = await ask(sound: .init(status: 403)), cut = await ask(sound: segments(Array(repeating: 4, count: 14)))
        precondition(denied == nil && cut == nil, "never a picture that loses its sound")
        let long = await ask(sound: segments(Array(repeating: 4, count: 27)))
        precondition(long == nil)
        for seconds in [102.5, 103.96, 104.07, 105.9] {
            let close = await ask(sound: segments([seconds]))
            precondition(close?.seconds == 104 && pages.requests.filter { $0.url!.lastPathComponent == "audio-stereo-160-en-US.m3u8" }.count == 1)
        }
        let instead = await find([known, (media + "/audio", .init(status: 403))] + apple() + tomatoes(short))
        precondition(instead?.source == "rt", "and then the next clip")
        print("Direct trailer sound to the end, holes and lost parts passed")
    }

    static func testOrder() async {
        func pick(_ one: [(String, Pages.Reply)], _ two: [(String, Pages.Reply)], _ languages: [String] = ["en"]) async -> String {
            let clip = await find([known] + one + two, languages: languages)
            return clip.map { "\($0.source) \($0.height) \(Int($0.seconds))" } ?? "none"
        }
        func shows(_ size: String, _ language: String = "en") -> [(String, Pages.Reply)] {
            apple(list: list([.init(size: size)], sound: sounds([language])))
        }
        let brief = apple(segments: segments([31.7])), teaser = tomatoes([entry("A Film: Teaser Trailer")])
        let heavy = tomatoes(menu: menu([(1080, 19_516_000)]))
        for (one, two, expected, why) in [
            (apple(), tomatoes(), "rt 1080 120", "a clip with a name comes before one that may be a scene"),
            (apple(), tomatoes(short), "apple 800 141", "whole before short"),
            (apple(), teaser, "apple 800 141", "a teaser is no trailer"),
            (brief, tomatoes(), "rt 1080 120", "half a minute gives way to a real trailer"),
            (brief, tomatoes(short), "rt 1080 30", "among short ones the one with a name"),
            (brief, teaser, "apple 800 31", "and any is better than none"),
            (shows("640x344"), tomatoes(), "rt 1080 120", "a small picture gives way"),
            (shows("853x480"), [], "apple 480 141", "and stays when there is no other"),
            (shows("1920x800", "ja"), tomatoes(), "rt 1080 120", "a language the viewer does not know gives way"),
            (shows("1920x800", "ja"), tomatoes(short), "apple 800 141", "and stays when nothing else is whole"),
            (apple(), heavy, "apple 800 141", "a file that may stop to load gives way"),
            (apple(), tomatoes(menu: menu([(1080, 12_000_000)])), "rt 1080 120", "one that keeps up does not"),
            (shows("1280x534"), heavy, "rt 1080 120", "nor does any file to a small picture"),
            (shows("1920x800", "ja"), heavy, "rt 1080 120", "or to a language the viewer does not know"),
            (brief, heavy, "rt 1080 120", "or to a teaser"),
            ([], heavy, "rt 1080 120", "or to nothing"), ([], [], "none", "")
        ] as [([(String, Pages.Reply)], [(String, Pages.Reply)], String, String)] {
            let found = await pick(one, two)
            precondition(found == expected, "\(why): \(found)")
        }
        // The first choice does not wait for the other page, and ends its request.
        let started = Date()
        let quick = await pick([(filmPage, .init(hangs: true))], tomatoes())
        for _ in 0..<100 where pages.stops == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        precondition(quick == "rt 1080 120" && Date().timeIntervalSince(started) < 2 && pages.stops == 1)
        print("Direct trailer order of the two pages passed")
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
        func pick(_ entries: [String], type: String = "series", of name: String = "A Show") async -> String? {
            let series = type == "series"
            let clip = await find([(graph, ids(store: nil, list: series ? "tv/a_show" : "m/a_film_2024"))]
                + tomatoes(entries, of: name, at: series ? showList : filmList), type: type)
            precondition(clip == nil || clip?.source == "rt" && clip?.sound == nil)
            return pages.requests.last { $0.url!.host == "link.theplatform.com" }?.url!.lastPathComponent
        }
        let first = await pick(noise + [entry("A Show: Season 8 Trailer", "112", id: "s8"), entry("A Show: Season 2 'CCXP' Trailer", "154", id: "s2"),
                                        entry("A Show: Season 1 Trailer", "160", id: "s1")])
        precondition(first == "s1", "the first season gives nothing away")
        let refused = ["Season 10 Trailer", "Final Season Trailer", "Season 1 Volume 2 Trailer", "Season 2: Trailer", "Trailer - Season 2",
                       "Series Trailer - The Final Season", "A Special: Trailer", "Holiday Trailer", "The Making of A Show: Trailer",
                       "Season 1 Making Of Trailer", "Season 1 Special Look Trailer", "Season 1 Behind the Scenes Trailer",
                       "Season 1 Trailer - Coming Up", "Season 1 Trailer - Still to Come", "Season 1 Trailer - This Season On A Show",
                       "Season 1 Trailer - On This Season", "Limited Series Trailer - In the Weeks Ahead"].map { entry("A Show: " + $0) }
        for bad in noise + refused + [entry("Another Show: Season 1 Trailer"), entry("Trailer")] {
            let none = await pick([bad])
            precondition(none == nil, bad)
        }
        for title in ["Trailer", "Official Trailer", "Trailer 2", "Series Trailer", "Limited Series Trailer", "Mini-Series Trailer", "Season 1 Final Trailer"] {
            let good = await pick([entry("A Show: Season 3 Trailer", id: "s3"), entry("A Show: " + title, id: "good")])
            precondition(good == "good", title)
        }
        // The page and its entries spell a name differently, and a name may hold what is refused behind it.
        for (name, title) in [("Am\u{e9}lie", "Amelie: Trailer"), ("Law &amp; Order: Special Victims Unit", "Law & Order: Special Victims Unit: Trailer"),
                              ("Love, Death + Robots", "LOVE DEATH + ROBOTS: Season 1 Trailer"), ("The Season", "The Season: Trailer 1")] {
            let own = await pick([entry(title, id: "own")], of: name)
            precondition(own == "own", title)
        }
        let film = await pick([entry("A Film: Part Two: Teaser Trailer", id: "tease"), entry("A Film: Part Two: Trailer 3", "30.5", id: "spot"),
                               entry("A Film: Part Two: Final Trailer", id: "final"), entry("A Film: Part Two: Trailer 2", "183.392", id: "two"),
                               entry("A Film: Part Two: Trailer 1", id: "one")], type: "movie", of: "A Film: Part Two")
        precondition(film == "two", "the newest real trailer that is not cut to half a minute")
        let returned = await pick([entry("A Film: 25th Anniversary Trailer", id: "years"), entry("A Film: Re-Release Trailer", id: "back"),
                                   entry("A Film: International Trailer - Now Playing", id: "note"), entry("A Film: Final Trailer", id: "final")],
                                  type: "movie", of: "A Film")
        precondition(returned == "final", "a cinema return comes last, and a plain end before a note")
        await testNames(pick)
        let extras = await pick(["The Making of A Film: Trailer", "Behind the Scenes Trailer", "Special Trailer"].map { entry("A Film: " + $0) },
                                type: "movie", of: "A Film")
        precondition(extras == nil)
        let brief = await pick([entry("A Film: Trailer 1", "30.5", id: "spot")], type: "movie", of: "A Film")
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

    /// Names that are not the page's own, letter for letter.
    static func testNames(_ pick: ([String], String, String) async -> String?) async {
        func plays(_ titles: [(String, String)], on name: String, _ type: String = "movie") async -> String? {
            await pick(titles.enumerated().map { entry($1.0, $1.1, id: "\($0)") }, type, name)
        }
        for (title, name, type, isSame) in [
            ("Birdman: Trailer 1", "Birdman or (The Unexpected Virtue of Ignorance)", "movie", true),
            ("Birdman or (The Unexpected Virtue of Ignorance): Trailer 1", "Birdman", "movie", true),
            ("Marvel\u{2019}s The Avengers: Trailer 1", "The Avengers", "movie", true), ("Star Wars: Andor: Season 1 Trailer", "Andor", "series", true),
            ("Terminator 2: Trailer 1", "Terminator 2: Judgment Day", "movie", true),
            ("Birds of Prey: Trailer 2", "Birds of Prey (and the Fantabulous Emancipation of One Harley Quinn)", "movie", true),
            // A series that names no season keeps to the exact name.
            ("Arcane: Trailer", "Arcane: League of Legends", "series", false), ("Arcane: Limited Series Trailer", "Arcane: League of Legends", "series", false),
            ("Arcane: Season 1 Trailer", "Arcane: League of Legends", "series", true), ("Arcane: Season 2 Trailer", "Arcane: League of Legends", "series", false),
            ("Arcane: Season 1 Volume 2 Trailer", "Arcane: League of Legends", "series", false),
            ("American Horror Story: Murder House: Season 1 Trailer", "American Horror Story", "series", true),
            // A sequel, a spin off, a version of its own, or a word that only looks the same.
            ("Dune: Trailer 1", "Dune: Part Two", "movie", false), ("Dune: Part Two: Trailer 1", "Dune", "movie", false),
            ("Alien: Romulus: Trailer 1", "Alien", "movie", false), ("Top Gun: Maverick: Trailer 1", "Top Gun", "movie", false),
            ("The Dark Knight: Trailer 1", "The Dark Knight Rises", "movie", false),
            ("Blade Runner: Trailer 1", "Blade Runner 2049", "movie", false), ("Suicide Squad: Trailer 1", "The Suicide Squad", "movie", false),
            ("Rocky: Trailer 1", "Rocky: Chapter III", "movie", false), ("A Film: A Night 3D: Trailer 1", "A Film: A Night", "movie", false),
            ("A Film 3D: Trailer 1", "A Film", "movie", false), ("A Film (3D): Trailer 1", "A Film", "movie", false),
            ("Dark: Season 1 Trailer", "Dark Matter", "series", false), ("Dark Matter: Season 1 Trailer", "Dark", "series", false),
            ("Fear the Walking Dead: Season 1 Trailer", "The Walking Dead", "series", false), ("Special: Trailer", "A Special Day", "movie", false),
            ("Monsters: The Story: Season 1 Trailer", "Monster", "series", false), ("Trailer 1", "Trailer Park: The Film", "movie", false),
            // What is refused is refused before the name as well, but never inside it.
            ("The Making of: A Film: Trailer", "A Film", "movie", false), ("Making: A Film: Trailer", "A Film", "movie", false),
            ("Behind the Scenes: A Film: Trailer", "A Film", "movie", false), ("Special: Trailer 1", "Special", "movie", true),
            ("The Clip: Trailer 1", "The Clip: A Story", "movie", true), ("The Clip: Teaser Trailer", "The Clip: A Story", "movie", false),
            // A part or a number that a mark sets off is a sequel all the same. Other words behind a dash are a subtitle.
            ("It: Trailer 1", "It: Chapter Two", "movie", false), ("Kill Bill: Trailer 1", "Kill Bill: Vol. 2", "movie", false),
            ("A Film: Trailer 1", "A Film: IV", "movie", false), ("A Film: Trailer 1", "A Film: 2", "movie", false),
            ("A Film: Trailer 1", "A Film: Volume One", "movie", false), ("A Film: Trailer 1", "A Film: Vol. Two", "movie", false), ("A Film: Trailer 1", "A Film: Episode One", "movie", false),
            ("A Film - More: Trailer 1", "A Film", "movie", true), ("A Film \u{2013} More: Trailer 1", "A Film", "movie", true),
            // The sign and the word are the same name.
            ("Marvel's Cloak & Dagger: Season 1 Trailer 2", "Cloak and Dagger", "series", true),
            ("Deadpool and Wolverine: Trailer 1", "Deadpool &amp; Wolverine", "movie", true), ("A & B: Trailer 1", "A or B", "movie", false)
        ] {
            let found = await plays([(title, "120.5")], on: name, type)
            precondition((found != nil) == isSame, "\(title) on the page of \(name)")
        }
        let own = "A Film: A Night", near = "A Film"
        for (titles, wanted, why) in [
            ([(near + ": Trailer 2", "120.5"), (own + ": Trailer 1", "120.5")], "1", "the own name first among equals"),
            ([(own + ": Trailer 1", "30.5"), (near + ": Trailer 2", "120.5")], "1", "but whole before short"),
            ([(near + ": Trailer 2", "120.5"), (own + ": International Trailer", "120.5")], "1", "the own name before a plain clip of the first film"),
            ([(own + ": 10th Anniversary Trailer", "120.5"), (near + ": Trailer 2", "120.5")], "1", "but a cinema return last")
        ] {
            let found = await plays(titles, on: own)
            precondition(found == wanted, why)
        }
        // One word alone is the title only while no entry has the full name.
        let clip = ("Alien: Romulus: Movie Clip - Run", "60"), first = ("Alien: Trailer 1", "120.5")
        let alone = await plays([first], on: "Alien: Romulus"), beside = await plays([first, clip], on: "Alien: Romulus")
        precondition(alone == "0" && beside == nil)
        // Pages add "The Movie" to a short name. That is no subtitle.
        let run = ("F1 The Movie: Movie Clip - Run", "60")
        let movie = await plays([run, ("F1: Trailer 2", "120.5")], on: "F1 The Movie"), other = await plays([run, ("F1: Trailer 2", "120.5")], on: "F1 The Movies")
        precondition(movie == "1" && other == nil)
        print("Direct trailer names near the page's own passed")
    }

    /// The trailers of real pages, in the order of the page, and the one to play. None leaves the choice to YouTube.
    static func testRecordedLists() async {
        let lists: [(name: String, isFilm: Bool, entries: [(String, Double)], pick: Int?)] = [
            ("The Last of Us", false, [("Season 2 Trailer - Weeks Ahead", 79.037), ("Season 2 Teaser - Coming April 2025", 58.058),
                ("Season 2 Trailer", 116.95), ("Season 1 Trailer - The Weeks Ahead", 68.694), ("Season 1 Trailer", 133.917), ("Season 1 Teaser", 98.056)], 4),
            ("House of the Dragon", false, [("Season 3 Trailer - Weeks Ahead", 122.873), ("Season 3 Final Trailer", 149.941), ("Season 2 Trailer", 123.915),
                ("Season 2 'Green' Trailer", 109.985), ("Season 1 Trailer - Weeks Ahead", 122.998), ("Season 1 Trailer - Fire Will Reign", 45.045),
                ("Season 1 Comic-Con Extended Trailer", 181.056), ("Season 1 Trailer", 153.111)], 7),
            ("The White Lotus", false, [("Season 3 Trailer", 155.906), ("Season 2 Trailer", 146.563),
                ("Limited Series Trailer - In The Weeks Ahead", 105.939), ("Limited Series Trailer", 149.941)], 3),
            ("The Boys", false, [("Season 2 Trailer", 166.708), ("Season 5 Trailer - Final Season", 150.776),
                ("Season 4 Mexico Comic-Con Trailer", 156.156), ("Dawn of the Seven: Trailer 1", 60.042), ("Season 3 Trailer", 155.364),
                ("Season 1 Final Trailer", 155.072), ("Season 1 Trailer", 135.844)], 6),
            ("The Lord of the Rings: The Rings of Power", false, [("Season 3 Trailer", 122.706), ("Season 2 Comic-Con Trailer", 219.553),
                ("The Making of The Rings of Power: Trailer", 114.615), ("Season 1 Trailer", 159.534), ("Season 1 Comic-Con Trailer", 182.307)], 3),
            ("Doctor Who", false, [("Flux: Season 13 Trailer", 59.977), ("Revolution of the Daleks: Trailer", 59.977),
                ("Season 12 Trailer - New Years Day", 59.977), ("Season 11 Trailer", 60.06), ("Twice Upon A Time Christmas Special: Trailer - The Man Who Stops the Monsters", 60.018),
                ("Season 10 Trailer 2", 60.06)], nil),
            ("Dark", false, [("Season 3 Teaser - Date Announcement", 68.61), ("Season 3 Trailer", 136.053)], nil),
            ("Money Heist", false, [("Season 5 Part 1 Trailer", 99.516), ("Season 5 Volume 2 Trailer", 95.262), ("Season 4 Trailer", 127.794)], nil),
            ("Pan's Labyrinth", true, [("20th Anniversary Re-Release Trailer", 92.968), ("Trailer 1", 145.479)], 1),
            ("Your Name", true, [("10th Anniversary Trailer", 87.129), ("Trailer 1", 106.106)], 1),
            ("Pulp Fiction", true, [("Trailer", 81.123)], 0)
        ]
        // These pages and their entries use different names, so the titles are whole here.
        let renamed: [(name: String, isFilm: Bool, entries: [(String, Double)], pick: Int?)] = [
            ("Arcane: League of Legends", false, [("Arcane: Season 2 'Act 3' Trailer", 50.092), ("Arcane: Season 2 Act 2 Trailer", 66.167),
                ("Arcane: Season 2 Trailer - Come Play", 109.375), ("Arcane: Season 2 'Geeked Week' Sneak Peek", 142.16), ("Arcane: Season 2 Trailer", 126.918),
                ("Arcane: Season 2 Teaser", 47.798), ("Arcane: Season 1 Teaser - Act III", 55.847), ("Arcane: Sneak Peek - A Score To Settle", 124.291),
                ("Arcane: Season 1 Trailer", 150.984), ("Arcane: Season 1 Final Trailer", 129.129)], 8),
            ("The Professional", true, [("Leon: The Professional: Trailer 1", 148.273)], 0),
            ("Marvel's the Avengers", true, [("Marvel's the Avengers: Featurette - Kevin Feige on The Avengers Entering the National Film Registry", 87.833),
                ("Avengers: Infinity War: Easter Eggs", 379.004), ("The Avengers: Trailer 2", 142.184), ("The Avengers: Trailer 1", 115.616)], 2),
            ("Birdman or (The Unexpected Virtue of Ignorance)", true, [("Birdman: Trailer 1", 164.164), ("Birdman: Teaser Trailer 1", 106.106)], 0),
            ("Birds of Prey (and the Fantabulous Emancipation of One Harley Quinn)", true, [("Birds of Prey: Trailer 2", 139.598),
                ("Birds of Prey (and the Fantabulous Emancipation of One Harley Quinn): Trailer 1", 120.996),
                ("Birds of Prey (and the Fantabulous Emancipation of One Harley Quinn): Teaser Trailer 1", 19.645)], 1),
            ("Terminator 2: Judgment Day", true, [("Terminator 2: Judgment Day 3D: Trailer 2", 93.594), ("Terminator 2: Judgment Day 3D: Trailer 1", 95.178),
                ("Terminator 2: Judgment Day: Trailer 1", 123.04), ("Terminator 2: Judgement Day 3D: Trailer 1", 95.178)], 2),
            ("Band of Brothers", false, [("Band of Brothers Legacy: Trailer", 94.928), ("Band of Brothers: Trailer", 124.958)], 1),
            ("The Witcher", false, [("The Witcher: Season 4 Trailer", 136.125), ("The Witcher: Season 2 Trailer", 156.698),
                ("Making The Witcher: Trailer", 59.601), ("The Witcher: Season 1 Final Trailer", 96.542)], 3),
            ("Monster", false, [("Monster: The Ed Gein Story: Limited Series Trailer", 160.16),
                ("Monsters: The Lyle and Erik Menendez Story: Limited Series Trailer", 150.317)], nil),
            ("American Crime Story", false, [("Impeachment: American Crime Story: Trailer - Someone Important", 94.803),
                ("Impeachment: American Crime Story: Season Trailer", 106.064), ("The Assassination of Gianni Versace: American Crime Story: Season 2 Trailer", 76.451),
                ("The People v. O.J. Simpson: American Crime Story: Episode 2 Trailer", 30.03)], nil)
        ]
        // These stand on the page of the show without its name.
        let others = ["Dawn of the Seven: Trailer 1", "The Making of The Rings of Power: Trailer"]
        let whole = lists.map { list in
            (list.name, list.isFilm, list.entries.map { (others.contains($0.0) ? $0.0 : list.name + ": " + $0.0, $0.1) }, list.pick)
        }
        for list in whole + renamed as [(name: String, isFilm: Bool, entries: [(String, Double)], pick: Int?)] {
            let titles = list.entries.enumerated().map { index, item in entry(item.0, "\(item.1)", id: "n\(index)") }
            // The clip of the store is the diner talk of Pulp Fiction, 168 seconds of it.
            let clip = await find([(graph, ids(store: list.isFilm ? "umc.cmc.film1" : nil, list: list.isFilm ? "m/a_film_2024" : "tv/a_show"))]
                + apple(segments: segments([168.46])) + tomatoes(titles, of: list.name, at: list.isFilm ? filmList : showList),
                type: list.isFilm ? "movie" : "series")
            precondition(clip?.seconds == list.pick.map { list.entries[$0].1 } && clip?.source ?? "rt" == "rt", "\(list.name): \(clip?.seconds ?? 0)")
        }
        print("Direct trailer recorded lists of \(lists.count + renamed.count) titles passed")
    }

    static func testLanguages() async {
        func ask(_ languages: [String], listed: [String], localized: Bool = false, named: Bool = true,
                 clip: Pages.Reply = segments()) async -> DirectTrailerSource.Clip? {
            let page = languages.first == "fr" ? filmPage.replacingOccurrences(of: "/us/", with: "/fr/") : filmPage
            return await find([known] + apple(at: page, list: list(sound: sounds(listed)), segments: clip) + (named ? tomatoes() : []),
                              languages: languages, localized: localized)
        }
        let foreign = await ask(["en"], listed: ["ja"], localized: true, named: false)
        precondition(foreign?.sound?.lastPathComponent == "audio-stereo-160-ja.m3u8", "English first takes what there is")
        let nobody = await ask([], listed: ["de-DE", "en"], named: false)
        precondition(nobody?.sound?.lastPathComponent == "audio-stereo-160-de-DE.m3u8", "without a wish, the clip's own first sound")
        let english = await ask(["en", "fr"], listed: ["de", "fr-FR", "en"], named: false)
        precondition(english?.sound?.lastPathComponent == "audio-stereo-160-en.m3u8")
        for localized in [true, false] {
            let own = await ask(["fr", "en"], listed: ["en", "fr-CA", "fr-FR"], localized: localized)
            precondition(own?.source == "apple" && own?.sound?.lastPathComponent == "audio-stereo-160-fr-CA.m3u8", "the viewer's own language wins")
        }
        let kept = await ask(["fr", "en"], listed: ["en"], localized: true)
        precondition(kept == nil && !pages.hosts.contains("www.rottentomatoes.com"), "a localized clip stays the choice")
        let named = await ask(["fr", "en"], listed: ["en"])
        precondition(named?.source == "rt", "with no localized clip at all, the order of English")
        let unnamed = await ask(["fr", "en"], listed: ["en"], named: false)
        precondition(unnamed?.source == "apple" && unnamed?.sound?.lastPathComponent == "audio-stereo-160-en.m3u8")
        let brief = await ask(["fr"], listed: ["fr"], clip: segments([31.7]))
        precondition(brief?.source == "rt", "whole before short in any language")
        let teaser = await find([known] + apple(at: filmPage.replacingOccurrences(of: "/us/", with: "/fr/"), list: list(sound: sounds(["fr"])),
                                                segments: segments([31.7])) + tomatoes(short), languages: ["fr"])
        precondition(teaser?.source == "apple", "and among short ones the viewer's language")
        let shelfOnly = await find([(graph, ids(store: nil))] + tomatoes(), languages: ["fr"])
        precondition(shelfOnly?.source == "rt")

        // Each size has a sound of its own. The language decides before the size.
        let split = list([.init(name: "large", group: "one"), .init(name: "small", group: "two", size: "1280x534"),
                          .init(name: "tiny", group: "two", size: "640x266")],
                         sound: sounds(["en"], groups: ["one"]) + sounds(["en", "fr"], groups: ["two"]))
        for (languages, localized, picture, sound) in [
            (["fr", "en"], false, "small", "two-fr"), (["fr", "en"], true, "small", "two-fr"), (["en", "fr"], false, "large", "one-en"),
            (["en", "fr"], true, "large", "one-en"), (["de", "fr", "en"], false, "small", "two-fr"), (["ja"], false, "large", "one-en"),
            ([], false, "large", "one-en")
        ] {
            let page = languages.first.flatMap { ["fr": "fr", "de": "de", "ja": "jp"][$0] } ?? "us"
            let clip = await find([known] + apple(at: filmPage.replacingOccurrences(of: "/us/", with: "/\(page)/"), list: split),
                                  languages: languages, localized: localized)
            precondition(clip?.picture.lastPathComponent == picture + ".m3u8" && clip?.sound?.lastPathComponent == sound + ".m3u8", "\(languages) \(localized)")
        }
        for (languages, country) in [(["de", "en"], "de"), (["pt"], "br"), (["ja"], "jp"), (["en", "de"], "us"), ([], "us"), (["xx"], "us")] {
            _ = await find([known], languages: languages)
            precondition(pages.requests.contains { $0.url!.path == "/\(country)/movie/umc.cmc.film1" }, "the page of a country speaks its language")
        }
        print("Direct trailer language rules passed")
    }

    static func testLayouts() async {
        let junk = Pages.Reply(body: "<html><head><title>Something new</title></head><body></body></html>")
        let huge = Pages.Reply(body: String(repeating: "#EXT-X-UNKNOWN\n", count: 100_000)), name = "<title>A Film - Trailers</title>"
        for (graphs, apples) in [(junk, apple()), (Pages.Reply(body: "{\"results\":{\"bindings\":[]}}"), apple()), (Pages.Reply(), apple()),
                                 (ids(), apple(junk)), (ids(), apple(.init(body: String(repeating: "h", count: 400_000)))),
                                 (ids(), apple(list: junk)), (ids(), apple(list: huge)), (ids(), apple(list: .init(status: 403))),
                                 (ids(), apple(segments: junk)), (ids(), apple(start: .init(status: 404)))] {
            let nothing = await find([(graph, graphs)] + apples)
            precondition(nothing == nil)
        }
        for shelves in [[(filmList, junk)], [(filmList, .init(body: name + "<script id=\"videos\">[{\"title\":"))],
                        [(filmList, .init(body: name + "<script id=\"videos\">{\"items\":[]}</script>"))],
                        [(filmList, .init(body: "<script id=\"videos\">[\(entry("A Film: Trailer 1"))]</script>")), (platform, menu())],
                        [(filmList, .init(body: name + "<script id=\"videos\">" + String(repeating: " ", count: 1_200_000) + "</script>"))],
                        tomatoes([]), tomatoes(of: "Another Film"), tomatoes(["{\"title\":\"A Film: Trailer\"}", "7"]), tomatoes(menu: junk),
                        tomatoes(menu: menu([])),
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
            precondition(nothing == nil && Set(pages.hosts) == ["query.wikidata.org", "tv.apple.com", "www.rottentomatoes.com"], address)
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
            precondition(query.contains(needle) && query.contains("wdt:P9586") == isFilm && query.contains("wdt:P1258"), query)
            precondition(pages.requests.dropFirst().map(\.url!.path) == [isFilm ? "/us/movie/umc.cmc.any1" : "/tv/a_show/videos"],
                         "a film never opens the list of a show, and the store shows a series by its newest season")
        }
        let strange = await find([(graph, ids(store: "umc.cmc.x/../../y", list: "m/a_film/../../x"))])
        precondition(strange == nil && pages.requests.count == 1)
        let localized = await find([known] + tomatoes(at: showList), type: "series", languages: ["fr", "en"], localized: true)
        precondition(localized == nil && pages.requests.isEmpty, "no page has a better clip of a series than a localized one")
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

        let busy = source()
        let meanwhile = await find([known, (filmList, .init(status: 503))] + apple(), in: busy)
        let named = await find([known] + apple() + tomatoes(), in: busy)
        precondition(meanwhile?.source == "apple" && named?.source == "rt", "a stand-in is played, not remembered")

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
        precondition(both[0] != nil && both[0] == both[1] && pages.requests.count == 7)
        print("Direct trailer memory, failures and one lookup at a time passed")
    }

    private static func quick() -> DirectTrailerSource { source(limit: .milliseconds(300)) }

    static func testLimits() async {
        let place = source(limit: .milliseconds(300))
        let started = Date()
        let hanging = [known, (filmPage, Pages.Reply(hangs: true)), (filmList, .init(hangs: true))]
        let late = await find(hanging, in: place)
        precondition(late == nil && Date().timeIntervalSince(started) < 1.5)
        let next = await find([known] + apple(), in: place)
        precondition(next != nil, "running out of time is not the same as finding nothing")
        for (one, source) in [([(filmList, Pages.Reply(hangs: true))] + apple(), "apple"), ([(filmPage, .init(hangs: true))] + tomatoes(short), "rt")] {
            let found = await find([known] + one, in: Self.quick())
            precondition(found?.source == source, "what was found before the time ran out still counts")
        }

        // Leaving ends the request that is open, and pressing again starts afresh.
        let left = source()
        pages.script(hanging)
        let press = Task { await left.clip(id: "tt0816692", type: "movie", languages: ["en"], hasLocalized: false) }
        while pages.requests.count < 3 { try? await Task.sleep(for: .milliseconds(10)) }
        press.cancel()
        let gone = await press.value
        precondition(gone == nil && Date().timeIntervalSince(started) < 4)
        for _ in 0..<100 where pages.stops < 2 { try? await Task.sleep(for: .milliseconds(10)) }
        precondition(pages.stops == 2 && pages.requests.count == 3, "nothing goes on in the background")
        let back = await find([known] + apple(), in: left)
        precondition(back != nil)
        print("Direct trailer time limit and cancellation passed")
    }

    static func testReport() {
        pages.script([])
        DirectTrailerSource.report(.init(source: "apple", picture: URL(string: media + "/a.m3u8")!, sound: nil, height: 800, seconds: 141.7), since: Date())
        DirectTrailerSource.report("none", since: Date())
        DirectTrailerSource.report("youtube", height: 1080, seconds: 174, opening: "first-minute", since: Date())
        precondition(pages.log[0].hasPrefix("lookup source=apple height=800 seconds=141 ms=") && !pages.log[0].contains("http"))
        precondition(pages.log[1].hasPrefix("lookup source=none height=0 seconds=0 ms="))
        precondition(pages.log[2].hasPrefix("lookup source=youtube height=1080 seconds=174 opening=first-minute ms="))
        print("Direct trailer log line passed")
    }
}

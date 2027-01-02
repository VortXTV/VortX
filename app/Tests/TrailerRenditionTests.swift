// Compiled beside the resolver so the fixture can exercise its private selection and cache.
import Foundation

enum TMDBClient { static let preferredTrailerLanguages = ["en"] }

enum DiagnosticsLog {
    static func log(_ category: String, _ message: String) {
        precondition(category == "trailer")
        Wire.shared.logged(message)
    }
}

/// The player endpoint and the media host. Every request this process makes ends here, never on a network.
final class Wire: @unchecked Sendable {
    struct Answer {
        var seconds: Int? = 174
        var height = 1080, limited = false, hls = false, urls = true
        /// Languages of the audio tracks. One track has no language tag, as on an ordinary clip.
        var dubs = [String]()
        /// The status at the end of a leg. nil never answers. 302 leads to another clip that answers 200,
        /// and 307 to the same track on another host.
        var end: Int? = 200
        /// The number of a track whose end never answers, whatever the other one says.
        var silent: Int?
        /// What a leg's end sends back, for a host that says yes without sending the asked bytes.
        var tail = Tail.asked
        /// The provider hands out this very address again.
        var issue: String?
        /// An address need not say which dub it carries. The listing does.
        var tagged = true
    }
    enum Tail: String { case asked, partial, described, empty, short, page, disguised, elsewhere, whole }
    static let shared = Wire()
    private let lock = NSLock()
    private var answer: (@Sendable (String, Int) -> Answer?) = { _, _ in nil }
    private var asked: [(client: String, at: Date)] = []
    private var ends: [URLRequest] = []
    private var lines: [String] = []
    /// Addresses are never shared between clips, just like the provider's.
    private var clip = 0
    /// Runs while a leg's end is being read.
    nonisolated(unsafe) var duringTail: (@Sendable () -> Void)?

    /// `answer` gets the client and how often it has been asked. nil refuses the call.
    func script(_ answer: @escaping @Sendable (String, Int) -> Answer?) {
        lock.withLock { self.answer = answer; asked = []; ends = []; lines = []; clip += 1 }
    }
    var clients: [String] { lock.withLock { asked.map(\.client) } }
    var times: [Date] { lock.withLock { asked.map(\.at) } }
    var tails: [URLRequest] { lock.withLock { ends } }
    var log: [String] { lock.withLock { lines } }
    func logged(_ line: String) { lock.withLock { lines.append(line) } }

    func respond(to request: URLRequest) -> (status: Int, body: Data, location: URL?, fields: [String: String])? {
        let plain = ["Content-Type": "application/octet-stream"]
        let url = request.url!
        if url.path == "/youtubei/v1/player" {
            let agent = request.value(forHTTPHeaderField: "User-Agent") ?? ""
            let client = agent.contains("ios.youtube") ? "IOS" : agent.contains("android.youtube") ? "ANDROID" : "TV"
            let (answer, turn, clip) = lock.withLock {
                asked.append((client, Date()))
                return (self.answer, asked.filter { $0.client == client }.count, self.clip)
            }
            guard let offer = answer(client, turn) else { return (403, Data(), nil, plain) }
            return (200, Self.body(offer, issue: offer.issue ?? "\(client)\(turn)-\(clip)"), nil, plain)
        }
        if url.path == "/watch" { return (403, Data(), nil, plain) }
        precondition(url.path == "/videoplayback", "only the player call and a leg's end are ever read")
        lock.withLock { ends.append(request) }
        duringTail?()
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        func value(_ name: String) -> String { query.first { $0.name == name }!.value! }
        guard let code = Int(value("end")) else { return nil }
        guard code == 302 || code == 307 else {
            let size = Int(value("clen"))!, range = value("range"), first = Int(range.split(separator: "-")[0])!
            let asked = Data(count: size - first)
            switch Tail(rawValue: value("tail"))! {
            case _ where code != 200: return (code, Data(count: 8), nil, plain)
            case .asked: return (200, asked, nil, plain)
            case .partial: return (206, asked, nil, ["Content-Type": "video/mp4", "Content-Range": "bytes \(range)/\(size)"])
            case .described: return (200, asked, nil, ["Content-Type": "Application/Octet-Stream ; charset=binary"])
            case .empty: return (200, Data(), nil, plain)
            case .short: return (200, Data(count: 8), nil, plain)
            case .page: return (200, asked, nil, ["Content-Type": "text/html"])
            case .disguised: return (200, asked, nil, ["Content-Type": "application/octet-stream-error"])
            case .elsewhere: return (206, asked, nil, ["Content-Type": "video/mp4", "Content-Range": "bytes 0-1023/\(size)"])
            case .whole: return (200, Data(count: 4096), nil, plain)
            }
        }
        let landed = url.absoluteString.replacingOccurrences(of: "end=\(code)", with: "end=200")
        return (code, Data(), URL(string: code == 302 ? landed.replacingOccurrences(of: "?id=", with: "?id=another")
                                                      : landed.replacingOccurrences(of: "//m.", with: "//mirror.")), plain)
    }

    private static func body(_ offer: Answer, issue: String) -> Data {
        let base = "https://m.googlevideo.com/videoplayback?id=\(issue)&lmt=5" + (offer.seconds.map { "&dur=\($0).007" } ?? "")
            + "&tail=\(offer.tail.rawValue)"
        let end = offer.limited ? "403" : offer.end.map(String.init) ?? "never"
        func track(_ itag: Int, _ size: Int, _ mime: String, height: Int? = nil, dub: String? = nil) -> [String: Any] {
            var fields: [String: Any] = ["itag": itag, "mimeType": mime]
            fields["height"] = height
            if let dub { fields["audioTrack"] = ["id": dub + ".1"] }
            if offer.urls { fields["url"] = base + "&end=\(itag == offer.silent ? "never" : end)&itag=\(itag)&clen=\(size)" + (dub.map { (offer.tagged ? "&xtags=" : "&voice=") + $0 } ?? "") }
            return fields
        }
        var tracks = [track(137, 35823579, "video/mp4; codecs=\"avc1.64\"", height: offer.height),
                      track(248, 20000000, "video/webm; codecs=\"vp9\"", height: 1080)]
        if offer.dubs.isEmpty { tracks.append(track(140, 2817735, "audio/mp4; codecs=\"mp4a\"")) }
        for dub in offer.dubs { tracks.append(track(140, 2817735, "audio/mp4; codecs=\"mp4a\"", dub: dub)) }
        var streaming: [String: Any] = ["adaptiveFormats": tracks]
        if offer.hls { streaming["hlsManifestUrl"] = "https://manifest.googlevideo.com/api/manifest/hls_variant/\(issue)/x.m3u8" }
        return try! JSONSerialization.data(withJSONObject: ["playabilityStatus": ["status": "OK"], "streamingData": streaming])
    }
}

final class WireProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let reply = Wire.shared.respond(to: request) else { return }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil,
                                       headerFields: reply.fields)!
        if let location = reply.location {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: location), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension YouTubeDirectResolver {
    static func testCache() {
        let store = ResolveCache()
        let video = URL(string: "https://media.example/video")!
        let voice = URL(string: "https://media.example/audio?expire=1900000200")!
        let current = URL(string: "https://media.example/audio2?expires=1900000300000")!
        let now = Date(timeIntervalSince1970: 1900000000)
        let idle = Resolved(videoURL: video, audioURL: voice, height: 1080, isMuxed: false)
        let fresh = Resolved(videoURL: video, audioURL: current, height: 1080, isMuxed: false)
        store.set("idle", idle, now: now)
        store.set("duplicate", idle, now: now)
        store.set("new", fresh, now: now)
        store.set("dub", Resolved(videoURL: video, audioURL: nil, height: 720, isMuxed: true), now: now)
        precondition(store.get("idle", now: now)?.audioURL == voice)
        store.remove(video: video, audio: voice)
        precondition(store.get("idle", now: now) == nil && store.get("duplicate", now: now) == nil)
        precondition(store.get("new", now: now)?.audioURL == current && store.get("dub", now: now) != nil)
        store.set("idle", idle, now: now)
        precondition(store.get("idle", now: now.addingTimeInterval(140)) == nil)
        precondition(store.get("new", now: now.addingTimeInterval(210)) != nil)
        precondition(store.get("new", now: now.addingTimeInterval(240)) == nil)
        precondition(store.get("dub", now: now.addingTimeInterval(7200)) == nil)
        print("Trailer failed pair eviction, refreshed tracks, sidecar deadlines and fallback TTL passed")
    }

    static func testDelivery() throws {
        let master = "https://manifest.googlevideo.com/api/manifest/hls_variant/key/main.m3u8"
        let combined = "https://m.googlevideo.com/combined"
        let split = "https://m.googlevideo.com/split"
        let voice = "https://m.googlevideo.com/audio"
        func select(_ manifest: String?, muxed: Bool = false, splitPair: Bool = true,
                    muxedOnly: Bool = false, dub: Bool = false, height: Int = 720) throws -> Resolved? {
            var source: [String: Any] = [:]
            if let manifest { source["hlsManifestUrl"] = manifest }
            if muxed { source["formats"] = [["itag": height == 720 ? 22 : 18, "url": combined, "height": height]] }
            if splitPair {
                var tracks: [[String: Any]] = [
                    ["url": split, "height": 1080, "mimeType": "video/mp4; codecs=avc1"],
                    ["url": voice, "mimeType": "audio/mp4", "audioTrack": ["id": "en.4", "audioIsDefault": true]]
                ]
                if dub { tracks.append(["url": voice + "2", "mimeType": "audio/mp4", "audioTrack": ["id": "fr.1"]]) }
                source["adaptiveFormats"] = tracks
            }
            let data = try JSONSerialization.data(withJSONObject: source)
            let streaming = try JSONDecoder().decode(PlayerResponse.StreamingData.self, from: data)
            return delivery(from: streaming, maxHeight: 1080, wantMuxedOnly: muxedOnly,
                            preferredLanguages: ["fr"], userAgent: "test-client")
        }
        let segmented = try select(master)
        precondition(segmented?.isManifest == true && segmented?.audioURL == nil)
        precondition(segmented?.videoURL.absoluteString == master && segmented?.alternate == nil)
        let only = try select(master, splitPair: false)
        precondition(only?.videoURL == segmented?.videoURL)
        let movie = try select(master, muxed: true)!
        precondition(movie.videoURL.absoluteString == combined && movie.isMuxed)
        precondition(movie.alternate?.absoluteString == master)
        uaRegistry.record(movie)
        precondition(alternateRendition(for: movie.videoURL) == movie.alternate)
        precondition(requiredUserAgent(for: movie.alternate!) == "test-client")
        precondition(alternateRendition(for: movie.alternate!) == nil)
        precondition(alternateRendition(for: URL(string: combined + "2")!) == nil)
        let localized = try select(master, muxed: true, dub: true)
        precondition(localized?.audioURL?.absoluteString == voice + "2" && localized?.alternate == movie.alternate)
        precondition(localized?.soundTrack == "fr.1" && localized?.isTagged == true && !movie.isTagged)
        // The master carries every size with its sound. A small combined file must not stand in front of it.
        for pair in [true, false] {
            let small = try select(master, muxed: true, splitPair: pair, height: 360)
            precondition(small?.isManifest == true && small?.videoURL.absoluteString == master, "a 360p file cannot hide the sharp stream")
        }
        let smallAlone = try select(master, muxed: true, splitPair: false, height: 360)!
        precondition(smallAlone.alternate?.absoluteString == combined, "the small file stays the way out when the stream fails")
        let smallDubbed = try select(master, muxed: true, dub: true, height: 360)
        precondition(smallDubbed?.audioURL?.absoluteString == voice + "2", "a matched dub still wins")
        let smallOnly = try select(nil, muxed: true, splitPair: false, height: 360)
        precondition(smallOnly?.videoURL.absoluteString == combined && smallOnly?.isMuxed == true, "without a master it still plays")
        let muxOnly = try select(master, muxedOnly: true)
        precondition(muxOnly == nil)
        let original = try select(nil)
        precondition(original?.videoURL.absoluteString == split && original?.audioURL?.absoluteString == voice)
        for rejected in ["http://m.googlevideo.com/x.m3u8", "https://m.googlevideo.com.invalid/x.m3u8",
                         "https://user@m.googlevideo.com/x.m3u8", "https://m.googlevideo.com/x.mp4",
                         "https://m.googlevideo.com:777/x.m3u8", "file:///x.m3u8"] {
            let result = try select(rejected, splitPair: false)
            precondition(result == nil)
        }
        // A small combined file must not hide the taller split pair beside it.
        func combinedPick(_ itag: Int, _ height: Int, beside split: Int?) throws -> Resolved? {
            var source: [String: Any] = ["formats": [["itag": itag, "height": height, "url": combined]]]
            if let split {
                source["adaptiveFormats"] = [["url": self.split, "height": split, "mimeType": "video/mp4; codecs=avc1"],
                                             ["url": voice, "mimeType": "audio/mp4"]]
            }
            let data = try JSONSerialization.data(withJSONObject: source)
            return delivery(from: try JSONDecoder().decode(PlayerResponse.StreamingData.self, from: data), maxHeight: 1080,
                            wantMuxedOnly: false, preferredLanguages: ["en"], userAgent: "test-client")
        }
        let taller = try combinedPick(18, 360, beside: 1080)
        precondition(taller?.height == 1080 && taller?.audioURL?.absoluteString == voice)
        let equal = try combinedPick(18, 360, beside: 360), alone = try combinedPick(18, 360, beside: nil)
        precondition(equal?.isMuxed == true && alone?.isMuxed == true)
        let steady = try combinedPick(22, 720, beside: 1080)
        precondition(steady?.isMuxed == true, "one HD file with its own sound stays first")
        print("Trailer master, combined and split tracks, language selection and bound fallback passed")
    }

    private static let split = "https://m.googlevideo.com/split"
    private static func key(_ id: String, _ languages: String = "en") -> String { "\(id)|1080|0|\(languages)" }
    private static func isKept(_ id: String, after seconds: Double) -> Bool {
        cache.get(key(id), now: Date().addingTimeInterval(seconds)) != nil
    }

    /// The trailer starts on the first usable answer. How long that answer is kept depends on what is known of its end.
    static func testFirstAnswer() async {
        let wire = Wire.shared
        wire.script { client, _ in client == "IOS" ? .init(limited: true) : nil }
        let first = await resolve(videoID: "long-clip")
        precondition(first?.videoURL.absoluteString.contains("id=IOS1") == true && first?.height == 1080)
        precondition(wire.clients == ["IOS"] && wire.tails.isEmpty, "nothing may stand between the answer and the first frame")
        // Focus can return to a title many times. It must not ask the provider each time.
        let again = await resolve(videoID: "long-clip")
        precondition(again?.videoURL == first?.videoURL && wire.clients == ["IOS"])
        precondition(isKept("long-clip", after: 60) && !isKept("long-clip", after: 900), "an unproven pair is not kept for hours")

        for (id, answer) in [("short-clip", Wire.Answer(seconds: 50)), ("segmented", Wire.Answer(hls: true))] {
            wire.script { _, _ in answer }
            _ = await resolve(videoID: id)
            precondition(isKept(id, after: 7000) && !isKept(id, after: 7300))
        }
        wire.script { _, _ in .init(seconds: nil) }
        _ = await resolve(videoID: "no-length")
        precondition(!isKept("no-length", after: 900))
        print("Trailer first answer, repeated focus and unproven lifetime passed")
    }

    static func testLog() async {
        let wire = Wire.shared
        wire.script { client, _ in client == "TV" ? nil : .init(height: 480, urls: client != "IOS") }
        _ = await resolve(videoID: "logged-clip")
        _ = await resolve(videoID: "logged-clip")
        let lines = wire.log
        let shape = "transport=pair height=480 codec=avc1 avc1=480 vp9=1080 av1=0 tail=unproven ms="
        precondition(lines.count == 3 && lines[0] == "resolve client=IOS result=no-url")
        precondition(lines[1].hasPrefix("resolve client=ANDROID hls=no cache=miss " + shape))
        precondition(lines[2].hasPrefix("resolve client=ANDROID hls=no cache=hit " + shape))
        wire.script { client, _ in client == "IOS" ? .init(hls: true) : nil }
        let master = await resolve(videoID: "logged-master")
        _ = await resolve(videoID: "logged-master", preferredAudioLanguages: ["fr"])
        precondition(wire.log[0].hasPrefix("resolve client=IOS hls=yes cache=miss transport=hls height=auto codec=auto avc1=1080"))
        wire.script { _, _ in nil }
        _ = await resolve(videoID: "logged-miss")
        precondition(wire.log.prefix(3) == ["resolve client=IOS result=no-answer", "resolve client=ANDROID result=no-answer",
                                            "resolve client=TVHTML5_SIMPLY_EMBEDDED_PLAYER result=no-answer"])
        for line in lines + wire.log {
            for secret in ["logged", "http", "googlevideo", "id=", "clen", master!.videoURL.lastPathComponent] {
                precondition(!line.contains(secret), line)
            }
        }
        print("Trailer log lines without titles, ids or addresses passed")
    }

    /// Only the player asks for this, once, while a trailer the viewer started is already running.
    /// The one look before a player opens on a device that has another app for the whole clip.
    static func testOpening() async {
        let wire = Wire.shared
        func check(_ id: String, _ offer: Wire.Answer, languages: [String] = ["en"]) async -> Bool {
            wire.script { _, _ in offer }
            let clip = await resolve(videoID: id, preferredAudioLanguages: languages)!
            return await stopsEarly(clip.videoURL)
        }
        let limited = await check("opening-limited", .init(limited: true))
        precondition(limited && wire.clients == ["IOS"] && !isKept("opening-limited", after: 900), "a refusal, and no second question")
        let whole = await check("opening-whole", .init())
        precondition(!whole && isKept("opening-whole", after: 7000), "a whole clip need not be read twice")
        let reads = wire.tails.count
        let known = await stopsEarly(resolve(videoID: "opening-whole", preferredAudioLanguages: ["en"])!.videoURL)
        precondition(!known && wire.tails.count == reads)
        for (id, end) in [("opening-broken", 503), ("opening-moved", 302)] {
            let odd = await check(id, .init(end: end))
            precondition(!odd, "only a refusal closes the door")
        }
        for (id, offer) in [("opening-short", Wire.Answer(seconds: 45, limited: true)), ("opening-master", .init(limited: true, hls: true))] {
            let safe = await check(id, offer)
            precondition(!safe && wire.tails.isEmpty, "nothing to read")
        }
        let silence = Date()
        let silent = await check("opening-silent", .init(end: nil))
        precondition(!silent && (1.5..<3).contains(Date().timeIntervalSince(silence)), "two seconds at most")
        // One refusal decides, whichever track it is for. One proof does not.
        for track in [137, 140] {
            let asked = Date()
            let refused = await check("opening-refused-\(track)", .init(limited: true, silent: track))
            precondition(refused && Date().timeIntervalSince(asked) < 1, "a refusal was lost behind silent track \(track)")
            let half = await check("opening-half-\(track)", .init(silent: track))
            precondition(!half && !isKept("opening-half-\(track)", after: 900), "half a proof is none")
        }
        let other = await stopsEarly(URL(string: "https://media.example/film.mp4")!)
        precondition(!other, "an address of another source is not asked about")
        let started = Date()
        wire.script { _, _ in .init(end: nil) }
        let left = await resolve(videoID: "opening-left", preferredAudioLanguages: ["en"])!
        let look = Task { await stopsEarly(left.videoURL) }
        try? await Task.sleep(for: .milliseconds(100))
        look.cancel()
        let gone = await look.value
        precondition(!gone && Date().timeIntervalSince(started) < 1.5, "it ends when the viewer leaves")
        print("Trailer end checked before the player opens passed")
    }

    static func testReplacement() async {
        let wire = Wire.shared
        func started(_ id: String, _ languages: [String] = ["en"]) async -> Resolved {
            await resolve(videoID: id, preferredAudioLanguages: languages)!
        }

        // Whole to its last byte: nothing to swap, and now it may be kept.
        wire.script { _, _ in .init() }
        let whole = await started("whole")
        var swap = await replacement(for: whole.videoURL)
        precondition(swap == nil && wire.clients == ["IOS"] && isKept("whole", after: 7000))
        precondition(Set(wire.tails.map { $0.url!.query!.components(separatedBy: "&range=").last! }) ==
                     ["35822555-35823578", "2816711-2817734"], "one small read at the end of each leg")
        precondition(wire.tails.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == googlevideoUserAgent
            && $0.value(forHTTPHeaderField: "Range") == nil })
        precondition(wire.log.last?.hasPrefix("replacement tail=proven answers=0 found=no ms=") == true)
        swap = await replacement(for: whole.videoURL)
        precondition(swap == nil && wire.tails.count == 2, "a proven pair is not read again")

        // A silent host, a server error or another clip proves nothing. Play on and ask for nothing.
        for (id, end) in [("silent", nil), ("broken", 503), ("moved", 302)] as [(String, Int?)] {
            wire.script { _, _ in .init(end: end) }
            let unknown = await started(id)
            swap = await replacement(for: unknown.videoURL)
            precondition(swap == nil && wire.clients == ["IOS"] && !isKept(id, after: 900), id)
            precondition(wire.log.last?.hasPrefix("replacement tail=unknown answers=0 found=no") == true)
        }

        // Saying yes is not enough. Only the exact last bytes of this track prove that it is whole.
        for tail in [Wire.Tail.empty, .short, .page, .disguised, .elsewhere, .whole] {
            wire.script { _, _ in .init(tail: tail) }
            let unproven = await started("tail-\(tail)")
            swap = await replacement(for: unproven.videoURL)
            precondition(swap == nil && !isKept("tail-\(tail)", after: 900), "\(tail) was taken as proof")
            precondition(wire.log.last?.hasPrefix("replacement tail=unknown answers=0 found=no") == true)
        }
        for tail in [Wire.Tail.partial, .described] {
            wire.script { _, _ in .init(tail: tail) }
            let exact = await started("tail-\(tail)")
            swap = await replacement(for: exact.videoURL)
            precondition(swap == nil && isKept("tail-\(tail)", after: 7000), "an exact answer is proof")
        }

        // The player gives up on the pair while its end is still being read. It is not remembered as good.
        wire.script { _, _ in .init() }
        let doubted = await started("doubted")
        wire.duringTail = { playbackFailed(video: doubted.videoURL, audio: doubted.audioURL) }
        let instead = Task { await replacement(for: doubted.videoURL)?.videoURL.absoluteString }
        let better = await instead.value
        wire.duringTail = nil
        precondition(better?.contains("id=IOS") == true && better != doubted.videoURL.absoluteString, "a failed pair is replaced")
        let after = await started("doubted")
        precondition(after.videoURL != doubted.videoURL, "a failed pair never comes back from memory")

        wire.script { _, _ in .init(end: 307) }
        let mirrored = await started("mirrored")
        swap = await replacement(for: mirrored.videoURL)
        precondition(swap == nil && isKept("mirrored", after: 7000), "another host may answer for the same track")

        // Limited: ask the same client once more.
        wire.script { client, turn in client == "IOS" ? .init(limited: turn < 2) : .init() }
        let limited = await started("limited")
        swap = await replacement(for: limited.videoURL)
        precondition(swap?.videoURL.absoluteString.contains("id=IOS2") == true)
        precondition(swap?.audioURL?.absoluteString.contains("id=IOS2") == true, "both legs come from one answer")
        precondition(wire.clients == ["IOS", "IOS"])
        precondition(wire.log.last?.hasPrefix("replacement tail=limited answers=1 found=yes ms=") == true)
        let next = await started("limited")
        precondition(next.videoURL == swap?.videoURL && isKept("limited", after: 7000), "the next press starts on the whole pair")

        // The client that answered is asked again, not one that already refused.
        wire.script { client, turn in client == "ANDROID" ? .init(limited: turn < 2) : nil }
        let second = await started("second-client")
        swap = await replacement(for: second.videoURL)
        precondition(swap?.videoURL.absoluteString.contains("id=ANDROID2") == true && wire.clients == ["IOS", "ANDROID", "ANDROID"])

        // Never more than one, and never a pair that stops at the same place.
        wire.script { _, _ in .init(limited: true) }
        let hopeless = await started("hopeless")
        swap = await replacement(for: hopeless.videoURL)
        precondition(swap == nil && wire.clients == ["IOS", "IOS"] && !isKept("hopeless", after: 900))

        // The dub the viewer chose is part of the clip. An answer without it is none, and neither is its master.
        wire.script { _, turn in .init(limited: turn == 1, hls: turn == 2, dubs: turn == 2 ? ["de", "es"] : ["de", "fr"]) }
        let undubbed = await started("undubbed", ["fr"])
        swap = await replacement(for: undubbed.videoURL)
        precondition(swap == nil && wire.clients == ["IOS", "IOS"])
        wire.script { _, turn in .init(limited: turn == 1, dubs: ["de", "fr"]) }
        let dubbed = await started("dubbed", ["fr"])
        swap = await replacement(for: dubbed.videoURL)
        precondition(swap?.videoURL.absoluteString.contains("id=IOS2") == true)
        precondition(swap?.audioURL?.absoluteString.contains("xtags=fr") == true)

        // The same when its address does not name the dub. The one that was listed for the viewer counts.
        wire.script { _, turn in .init(limited: turn == 1, dubs: ["de", "fr"], tagged: false) }
        let unnamed = await started("unnamed", ["fr"])
        precondition(unnamed.soundTrack == "fr.1" && field("xtags", in: unnamed.audioURL) == nil && unnamed.isTagged)
        swap = await replacement(for: unnamed.videoURL)
        precondition(swap?.videoURL.absoluteString.contains("id=IOS2") == true && swap?.soundTrack == "fr.1")
        precondition(swap?.audioURL?.absoluteString.contains("voice=fr") == true)
        wire.script { _, _ in .init(hls: true, dubs: ["de", "fr"], tagged: false) }
        let master = await started("unnamed-master", ["fr"])
        precondition(master.alternate != nil && master.needsTailCheck && alternateRendition(for: master.videoURL) == nil,
                     "a master must not quietly change the language")

        // A chosen dub is read to its end even when the answer also has a master, and that master comes last.
        wire.script { _, turn in .init(limited: turn == 1, hls: true, dubs: ["de", "fr"]) }
        let chosen = await started("chosen", ["fr"])
        precondition(!chosen.isManifest && chosen.alternate != nil && chosen.needsTailCheck)
        precondition(alternateRendition(for: chosen.videoURL) == nil && lastResort(for: chosen.videoURL) == chosen.alternate)
        // Once that master has failed too, it is not offered again.
        if let master = chosen.alternate { playbackFailed(video: master, audio: nil) }
        precondition(lastResort(for: chosen.videoURL) == nil, "a master that failed came back")
        swap = await replacement(for: chosen.videoURL)
        precondition(swap?.audioURL?.absoluteString.contains("id=IOS2") == true && swap?.audioURL?.absoluteString.contains("xtags=fr") == true)

        // A master cannot be told which dub to play. Keep the same track, even one the viewer did not ask for.
        wire.script { _, turn in .init(limited: turn == 1, hls: turn > 1, dubs: ["de", "fr"]) }
        let original = await started("original")
        swap = await replacement(for: original.videoURL)
        precondition(swap?.audioURL?.absoluteString.contains("id=IOS2") == true && swap?.isManifest == false)
        precondition(field("xtags", in: swap?.audioURL) == field("xtags", in: original.audioURL))
        wire.script { _, turn in .init(limited: turn == 1, hls: turn > 1) }
        let plain = await started("plain")
        swap = await replacement(for: plain.videoURL)
        precondition(swap?.isManifest == true && swap?.audioURL == nil && wire.tails.count == 2)
        _ = await started("plain")
        precondition(wire.log.last?.contains("cache=hit transport=hls") == true && wire.log.last?.contains("tail=skipped") == true)

        // After a real failure the end need not be read first.
        wire.script { _, turn in .init(limited: turn == 1) }
        let failed = await started("failed")
        playbackFailed(video: failed.videoURL, audio: failed.audioURL)
        swap = await replacement(for: failed.videoURL)
        precondition(swap?.videoURL.absoluteString.contains("id=IOS2") == true && wire.tails.count == 2)
        precondition(wire.log.last?.hasPrefix("replacement tail=failed answers=1 found=yes") == true)

        // A clip that only stands still is looked up the same way, but its address is not given up for that.
        wire.script { _, turn in .init(limited: turn == 1) }
        let standing = await started("standing")
        swap = await replacement(for: standing.videoURL, stalled: true)
        precondition(swap?.videoURL.absoluteString.contains("id=IOS2") == true && wire.tails.count == 2,
                     "a stall is reason enough to ask, without reading the old end first")
        wire.script { _, turn in turn == 1 ? .init() : nil }
        let resumed = await started("resumed")
        swap = await replacement(for: resumed.videoURL, stalled: true)
        let again = await started("resumed")
        precondition(swap == nil && again.videoURL == resumed.videoURL && wire.log.last?.contains("cache=hit") == true,
                     "a clip that plays on is opened from the same address next time")

        // An address the player gave up on is not played again, wherever it comes back from.
        wire.script { client, _ in client == "IOS" ? .init(issue: "again") : .init() }
        let once = await started("reissued")
        playbackFailed(video: once.videoURL, audio: once.audioURL)
        cache.set(key("reissued"), once)   // a slower check stores it a moment after it failed
        let twice = await started("reissued")
        precondition(once.videoURL.absoluteString.contains("id=again") && twice.videoURL.absoluteString.contains("id=ANDROID1"))
        precondition(wire.log.contains("resolve client=IOS result=failed-before"))
        let third = await started("reissued")
        precondition(third.videoURL == twice.videoURL && wire.clients == ["IOS", "IOS", "ANDROID"])
        wire.script { _, _ in .init(issue: "again") }
        let nothing = await resolve(videoID: "reissued-everywhere")
        precondition(nothing == nil, "every client hands out the address that failed")

        // The second resolver keeps the same promise.
        UserDefaults.standard.register(defaults: [v2FlagKey: true])
        wire.script { client, _ in .init(hls: true, issue: client == "ANDROID" ? nil : "stale") }
        let stale = await started("second-resolver")
        precondition(stale.isManifest && stale.videoURL.absoluteString.contains("/stale/"))
        playbackFailed(video: stale.videoURL, audio: nil)
        let other = await started("second-resolver")
        precondition(other.videoURL.absoluteString.contains("/ANDROID1-"), "the next client gets its turn")
        UserDefaults.standard.register(defaults: [v2FlagKey: false])

        // Leaving the player ends it.
        wire.script { _, _ in .init(limited: true) }
        let left = await started("left")
        let pending = Task { await replacement(for: left.videoURL)?.videoURL }
        try? await Task.sleep(for: .milliseconds(300))
        pending.cancel()
        let late = await pending.value
        let calls = wire.clients.count
        try? await Task.sleep(for: .milliseconds(1300))
        precondition(late == nil && calls <= 2 && wire.clients.count == calls)

        wire.script { _, _ in .init() }
        swap = await replacement(for: URL(string: "https://m.googlevideo.com/videoplayback?id=unknown&dur=99&clen=9")!)
        precondition(swap == nil && wire.clients.isEmpty && wire.tails.isEmpty, "only an address issued here")
        print("Trailer replacement, end reads, pacing, dub, failure and cancellation passed")
    }

    static func testEarlyEnd() {
        let clip = URL(string: "https://m.googlevideo.com/videoplayback?id=a&dur=174.007")!
        precondition(endedEarly(clip, at: 61) && !endedEarly(clip, at: 171) && !endedEarly(clip, at: 174))
        precondition(!endedEarly(URL(string: "https://m.googlevideo.com/x.m3u8")!, at: 3), "an unknown length proves nothing")
        print("Trailer early end passed")
    }
}

@main enum TrailerRenditionTests {
    static func main() async throws {
        precondition(URLProtocol.registerClass(WireProtocol.self))
        YouTubeDirectResolver.testCache()
        YouTubeDirectResolver.testEarlyEnd()
        await YouTubeDirectResolver.testFirstAnswer()
        await YouTubeDirectResolver.testLog()
        await YouTubeDirectResolver.testReplacement()
        await YouTubeDirectResolver.testOpening()
        try YouTubeDirectResolver.testDelivery()
    }
}

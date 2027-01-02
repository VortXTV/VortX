import Foundation

// Only unrelated application dependencies are stubbed in this standalone executable.
struct CoreStream {
    var communityPlaybackGrant: UUID?
    let isCommunityJavaScriptProvider = false
    let requestHeaders: [String: String]? = nil
    let vortxProvider: String? = nil
}
enum DiagnosticsLog { static func log(_ category: String, _ text: String) {} }
enum DebridPublicURLPolicy { static func permits(_ url: URL) -> Bool { false } }

private enum Mode: String { case cold, split, full }
// The high-bitrate fixture crosses the actual production window. The compact fixture
// also exercises loading an entire file and advancing at double speed.
private let uhd = CommandLine.arguments.contains("--uhd")
private let prefix = uhd ? 8 << 20 : 768 * 1024
private let suffix = uhd ? 1 << 20 : 384 * 1024
private let source = URL(string: "https://addon.example/next.mkv")!
private let delivery = URL(string: "https://media.example/next.mkv")!
private let tag = "\"synthetic\""
private func now() -> Double { ProcessInfo.processInfo.systemUptime }
private func ms(_ start: Double) -> Int { Int((now() - start) * 1000) }
private func fail(_ message: String) -> Never { print("FAIL \(message)"); exit(1) }
private func check(_ ok: Bool, _ message: String) { if !ok { fail(message) } }

// The two example addresses are callback identifiers. Only the player's connection
// to the gateway uses HTTP. Both paths pay one resolver delay and a delay per range.
private actor Origin {
    let data: Data
    let mode: Mode
    var armed = false, advanced = false
    var opens = 0, active = 0, bytes = 0
    var ranges = [Range<Int>]()
    var covered = IndexSet()

    init(_ data: Data, _ mode: Mode) { self.data = data; self.mode = mode }

    func arm() {
        check(opens == 0 && ranges.isEmpty && bytes == 0, "contact before six minutes")
        armed = true
    }

    func advance() {
        let expected: [Range<Int>]
        switch mode {
        case .cold: expected = []
        case .full: expected = [0..<data.count]
        case .split: expected = [0..<prefix, (data.count - suffix)..<data.count]
        }
        check(ranges == expected && bytes == expected.reduce(0) { $0 + $1.count }, "wrong preload")
        check(opens == (mode == .cold ? 0 : 1), "unexpected resolver count")
        print("ready remaining=360 resolver=\(opens) bytes=\(bytes)")
        advanced = true
    }

    func verify() {
        check(active == 0 && opens == 1, "unfinished request or duplicate resolver")
        check(ranges.filter { $0.lowerBound == 0 }.count == 1, "opening read again")
        if mode == .split { check(ranges.count > 2, "missing continuation") }
        print("origin ranges=\(ranges.count) offered=\(bytes) repeated=\(bytes - covered.count)")
    }

    nonisolated var stream: CommunityStreamGateway.StreamOperation {
        { request, head, body in try await self.serve(request, head, body) }
    }

    private func serve(_ request: PinnedHTTPClient.Request,
                       _ head: @Sendable (PinnedHTTPClient.ResponseHead) async throws -> Void,
                       _ body: @Sendable (Data) async throws -> Void) async throws {
        check(armed && [source, delivery].contains(request.url), "unexpected request")
        active += 1
        defer { active -= 1 }
        if request.url == source && (mode != .cold || opens == 0) {
            opens += 1
            check(opens == 1 && advanced == (mode == .cold), "wrong resolver phase")
            try await Task.sleep(for: .milliseconds(480))
            if mode != .cold {
                try await head(.init(statusCode: 302, headers: ["location": delivery.absoluteString]))
                return
            }
        }

        let field = request.headers["Range"]
        let parts = (field ?? "bytes=0-").dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let lo = Int(parts[0]), data.indices.contains(lo) else { fail("bad range") }
        let last = min(Int(parts[1]) ?? data.count - 1, data.count - 1)
        check(last >= lo, "inverted range")
        if mode != .cold && !ranges.isEmpty { check(request.headers["If-Range"] == tag, "lost validator") }
        if advanced && mode != .cold {
            check(mode == .split && lo >= prefix && last < data.count - suffix, "cached bytes re-requested")
        }
        ranges.append(lo..<(last + 1))
        try await Task.sleep(for: .milliseconds(105))
        var headers = ["content-type": "video/x-matroska", "content-length": String(last - lo + 1),
                       "accept-ranges": "bytes", "etag": tag]
        if field != nil { headers["content-range"] = "bytes \(lo)-\(last)/\(data.count)" }
        try await head(.init(statusCode: field == nil ? 200 : 206, headers: headers))
        if request.method == "HEAD" { return }
        for offset in stride(from: lo, through: last, by: 32768) {
            try await Task.sleep(for: .milliseconds(4))
            let chunk = offset..<min(offset + 32768, last + 1)
            covered.insert(integersIn: chunk)
            bytes += chunk.count
            try await body(data.subdata(in: chunk))
        }
    }
}

@main @MainActor
private enum NextVideoPlaybackTests {
    static func main() async {
        do {
            check(AudioLanguagePolicy.mpvFileOptions(start: nil, episodeAudio: nil) == nil, "plain load")
            check(AudioLanguagePolicy.mpvFileOptions(start: 8.5, episodeAudio: nil) == "start=8.500", "resume only")
            check(AudioLanguagePolicy.mpvFileOptions(start: 8.5, episodeAudio: "ENG") == "start=8.500,alang=en",
                  "resume and audio share one option list")
            for tag in ["", "und", "x", "mul", "zxx", "en,start=6", "a,b", "a=b", "abc,aid=2"] {
                check(AudioLanguagePolicy.mpvFileOptions(start: nil, episodeAudio: tag) == nil, "invalid tag")
            }
            let data = try Data(contentsOf: URL(fileURLWithPath: "synthetic.mkv"))
            let sizes = uhd ? (10 << 20 ... 64 << 20) : (2 << 20 ... 8 << 20)
            check(sizes.contains(data.count), "unexpected fixture size")
            let cues = Data([0x1c, 0x53, 0xbb, 0x6b])
            check(data.suffix(suffix).range(of: cues) != nil, "Matroska seek index missing from suffix")
            try await CommunityStreamGateway.shared.start()
            defer { CommunityStreamGateway.shared.stop() }
            let pairs = uhd ? [(false, true), (true, true), (false, false)]
                            : [(true, false), (true, true), (false, false)]
            for (small, eof) in pairs {
                let cold = try await run(data, .cold, small, eof)
                let warm = try await run(data, .split, small, eof)
                check(cold - warm > 300, "preparation did not hide the resolver delay")
            }
            if !uhd { _ = try await run(data, .full, false, false) }
            print("PASS next video playback")
        } catch { fail("fixture error \(type(of: error))") }
    }

    private static func run(_ data: Data, _ mode: Mode, _ small: Bool, _ eof: Bool) async throws -> Int {
        print("case \(mode.rawValue) \(small ? "small" : "normal") \(eof ? "eof" : "manual")")
        guard let p = nvCreate(small, uhd) else { fail("libmpv init") }
        let gateway = CommunityStreamGateway.shared
        let origin = Origin(data, mode)
        let key = NextVideoPreloader.Key(episode: "2", generation: 1, source: source)
        let loader = NextVideoPreloader(prepare: { url, size, permits, current in
            if mode == .full || uhd {
                return try await NextVideoBuffer.load(source: url, expectedSize: size, stream: origin.stream, permitsMediaLocation: permits, current: current)
            }
            return try await NextVideoBuffer.load(source: url, expectedSize: size, headBytes: prefix,
                                                  tailBytes: suffix, stream: origin.stream, permitsMediaLocation: permits, current: current)
        })
        defer { loader.stop() }
        var state = NVState()
        func until(_ label: String, _ done: (NVState) -> Bool) async throws {
            let start = now()
            while ms(start) < 15000 {
                check(nvPoll(p, &state), "player error during \(label)")
                if done(state) { return }
                try await Task.sleep(for: .milliseconds(4))
            }
            fail("timeout during \(label)")
        }

        // Scale only the preloader clock to a 24 minute episode. Insert the two
        // exact boundary samples between real frames. Also reject the old 75% rule.
        var grants = 0
        func tick(_ elapsed: Double, duration: Double = 1440) {
            loader.update(key, position: elapsed, duration: duration, eligible: true, expectedSize: Int64(data.count),
                          permitsMediaLocation: { _ in true }, authorized: { true }, allow: { grants += 1; return true }, current: { true })
        }
        tick(2700, duration: 3600)
        try await until("first episode") { s in
            guard s.duration > 0 && s.position > 0 else { return false }
            let elapsed = s.position / s.duration * 1440
            if elapsed >= 1080 { return true }
            tick(elapsed)
            return false
        }
        check(nvHasAudio(p, "jpn"), "fixture audio default")
        tick(1079)
        check(grants == 0 && !loader.busy, "acquisition with 361 seconds remaining")
        if small { check(nvStillReading(p), "first demuxer already at EOF") }
        await origin.arm()
        if mode != .cold {
            tick(1080)
            check(grants == 1 && loader.busy, "no acquisition at 360 seconds")
        }
        try await until("advance") { s in
            if mode != .cold && s.duration > 0 { tick(s.position / s.duration * 1440) }
            return eof ? s.ends == 1 : (s.duration > 0 && s.position >= s.duration * 0.93)
        }
        check(state.starts == 1 && state.restarts == 1 && state.frames > 100, "primary playback interrupted")
        check(!loader.busy && grants == (mode == .cold ? 0 : 1), "late or duplicate preload")
        await origin.advance()

        let start = now()
        let url: URL
        if mode == .cold {
            url = try gateway.registerBufferedFile(upstream: source, file: .init { _ in origin.stream })
        } else {
            guard let mounted = loader.open(loader.take(key), episode: key.episode, source: source) else { fail("no adoption") }
            url = mounted
        }
        // The MKV defaults to Japanese. A post-load aid change can starve the new file at 80 ms.
        // Use the actual production per-file option so the first moving frame already has English.
        guard let option = AudioLanguagePolicy.mpvFileOptions(start: nil, episodeAudio: "en") else {
            fail("missing file-scoped language")
        }
        check(url.host == "127.0.0.1" && url.scheme == "http" && nvReplace(p, url.absoluteString, option), "replacement")
        loader.didLoad(url)
        var pixels = -1, restart = -1
        try await until("second episode") { s in
            if s.loads == 2 && s.frames > 0 && pixels < 0 { pixels = ms(start) }
            if s.restarts == 2 && restart < 0 { restart = ms(start) }
            return pixels >= 0 && restart >= 0
        }
        check(state.starts == 2 && (0..<0.5).contains(state.position), "wrong episode")
        check(nvHasAudio(p, "eng"), "audio did not match at first frame")
        var position = state.position, changed = now(), gap = 0
        try await until("continuous decode past prefix") { s in
            check(!s.buffering && s.restarts == 2, "second episode stalled")
            if s.position > position {
                gap = max(gap, ms(changed))
                position = s.position
                changed = now()
            }
            return position > 4.25
        }
        check(state.frames > 90 && gap < 300, "video failed to cross the buffer boundary")
        print("pixelsMs=\(pixels) restartMs=\(restart) frames=\(state.frames) position=\(position) maxGapMs=\(gap)")

        for target in [13.33, 6.77] {
            let before = state, seekStart = now()
            check(nvSeek(p, target), "seek rejected")
            try await until("seek") { $0.seeks > before.seeks && $0.restarts > before.restarts }
            check(abs(state.position - target) < 0.12, "inaccurate seek")
            print("seek=\(state.position) restartMs=\(ms(seekStart))")
            try await until("post-seek decode") { $0.position > target + 0.12 && $0.frames > before.frames }
        }
        try await until("midpoint progress") { $0.position > 7.30 }
        check(nvHasAudio(p, "eng"), "audio changed on seek")
        if mode == .full {
            check(nvNewTitle(p), "fresh title")
            try await until("fresh title") { $0.loads == 3 && $0.frames > 0 }
            check(nvHasAudio(p, "jpn"), "the episode language leaked into another title")
        }
        nvDestroy(p)
        gateway.retireBufferedFile(url)
        for _ in 0..<100 {
            if await origin.active == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await origin.verify()
        fflush(nil)
        return restart
    }
}

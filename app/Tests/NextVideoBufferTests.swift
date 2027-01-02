import Foundation

private let source = URL(string: "https://addon.example/api/next/video.mkv")!
private let target = URL(string: "https://delivery.example/video.mkv")!
private let tag = "\"edition-42\""
private let headBytes = 64
private let tailBytes = 16
private let content = Data([0x1a, 0x45, 0xdf, 0xa3] + (4..<240).map(UInt8.init))

private actor Origin {
    enum Fault: CaseIterable {
        case insecure, credentials, loopback, loop, badStatus, missingRange, differentRange
        case noValidator, weakValidator, html, badMedia, truncated, tooLong, changed, compressed
        case ambiguousType, foldedType, foldedLocation, emptySubtype, conflictingLength
    }
    var calls: [PinnedHTTPClient.Request] = []
    var revokeDuringBody = false
    var switched = false
    var busy = false
    private var stallCount = 0
    private var released = false
    private(set) var stalled = 0
    private(set) var cancelled = 0
    func stall(_ count: Int) { stallCount = count; released = false }
    func release() { released = true }
    var useDate = false
    private var mediaType: String?
    func advertise(_ type: String) { mediaType = type }
    var dateAge = 0
    var playlist = false
    var redirected: URL?
    var intermediate: URL?
    func signed(_ url: URL, via: URL? = nil) {
        intermediate = via
        redirected = url
    }
    var fault: Fault?

    func useDate(age: Int) { useDate = true; dateAge = age }
    func revokeAfterHead() { revokeDuringBody = true }
    func redirectToPlaylist() { playlist = true }
    var valid = true

    init(_ fault: Fault? = nil) { self.fault = fault }
    func revoke() { valid = false }
    func replace() { fault = .changed; switched = true }
    func busy(_ value: Bool) { busy = value }

    var stream: CommunityStreamGateway.StreamOperation {
        get {
            { request, head, body in
                try await self.serve(request, head, body)
            }
        }
    }

    private func serve(_ req: PinnedHTTPClient.Request,
                       _ head: @Sendable (PinnedHTTPClient.ResponseHead) async throws -> Void,
                       _ body: @Sendable (Data) async throws -> Void) async throws {
        calls.append(req)
        if stallCount > 0 {
            stallCount -= 1
            stalled += 1
            defer { stalled -= 1 }
            do {
                for _ in 0..<500 where !released { try await Task.sleep(nanoseconds: 5_000_000) }
            } catch {
                cancelled += 1
                throw error
            }
            guard released else { throw URLError(.timedOut) }
        }
        if req.url == intermediate, let redirected {
            try await head(.init(statusCode: 307, headers: ["location": redirected.absoluteString]))
            return
        }
        guard req.url == source || req.url == target || req.url == redirected else { throw URLError(.unsupportedURL) }
        if req.url == source {
            var location = playlist ? "https://delivery.example/playlist.m3u8" : target.absoluteString
            if let next = intermediate ?? redirected { location = next.absoluteString }
            switch fault {
            case .credentials: location = "https://user:pw@delivery.example/video.mkv"
            case .insecure: location = "http://delivery.example/video.mkv"
            case .loopback: location = "https://127.0.0.1/video.mkv"
            case .loop: location = source.absoluteString
            case .foldedLocation:
                let wire = "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nLocation: /other\r\n\r\n"
                guard let response = try PinnedHTTPClient.decodeHead(Data(wire.utf8), limits: .init()) else {
                    throw URLError(.badServerResponse)
                }
                try await head(response.head)
                return
            default: break
            }
            try await head(.init(statusCode: 302, headers: ["location": location]))
            return
        }
        if busy {
            try await head(.init(statusCode: 503, headers: [:]))
            return
        }
        let range = req.headers["Range"]!.dropFirst(6).split(separator: "-").compactMap { Int($0) }
        let first = range[0], last = min(range[1], content.count - 1)
        var bytes = content.subdata(in: first..<(last + 1))
        var fields = [
            "content-type": mediaType ?? "video/x-matroska", "content-length": String(bytes.count),
            "content-range": "bytes \(first)-\(last)/\(content.count)", "etag": tag,
        ]
        if redirected != nil { fields["content-type"] = "video/mp4; codecs=\"avc1, mp4a\"" }
        if useDate {
            fields.removeValue(forKey: "etag")
            fields["last-modified"] = "Sun, 06 Nov 1994 08:49:37 GMT"
            fields["date"] = dateAge == 90 ? "Sun, 06 Nov 1994 08:51:07 GMT" : "Sun, 06 Nov 1994 08:49:37 GMT"
        }
        switch fault {
        case .missingRange: fields.removeValue(forKey: "content-range")
        case .differentRange: fields["content-range"] = "bytes 1-64/240"
        case .noValidator: fields.removeValue(forKey: "etag")
        case .weakValidator: fields["etag"] = "W/" + tag
        case .html: fields["content-type"] = "text/html"
        case .badMedia: bytes = Data(repeating: 0, count: bytes.count)
        case .truncated: bytes.removeLast()
        case .tooLong: bytes.append(0)
        case .changed: if first != 0 || switched { fields["etag"] = "\"different\"" }
        case .compressed: fields["content-encoding"] = "gzip"
        case .ambiguousType: fields["content-type"] = "video/mp4, text/html"
        case .foldedType: fields["content-type"] = "video/mp4; charset=utf-8, text/html"
        case .emptySubtype: fields["content-type"] = "video/"
        case .conflictingLength: fields["transfer-encoding"] = "chunked"
        default: break
        }
        try await head(.init(statusCode: fault == .badStatus ? 200 : 206, headers: fields))
        try await body(bytes.prefix(3))
        if revokeDuringBody { valid = false }
        try await body(bytes.dropFirst(3))
    }
}

@main
private enum NextVideoBufferTests {
    @MainActor private static var checks = 0
    @MainActor private static var failures = 0

    @MainActor private static func check(_ ok: Bool, _ message: String) {
        if !ok { print("FAIL \(message)"); failures += 1 }
        checks += 1
    }

    static func load(_ origin: Origin, size: Int64? = nil,
                     permits: NextVideoLocationCheck = { _ in true }) async throws -> NextVideoBuffer {
        try await NextVideoBuffer.load(source: source, expectedSize: size, headBytes: headBytes,
                                       tailBytes: tailBytes, stream: await origin.stream,
                                       permitsMediaLocation: permits, current: { await origin.valid })
    }

    static func get(_ url: URL, _ range: String?, head: Bool = false) async throws -> (Data, Int, String?) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        req.httpMethod = head ? "HEAD" : "GET"
        req.setValue(range.map { "bytes=" + $0 }, forHTTPHeaderField: "Range")
        let (bytes, response) = try await URLSession.shared.data(for: req)
        let http = response as! HTTPURLResponse
        return (bytes, http.statusCode, http.value(forHTTPHeaderField: "Content-Range"))
    }

    @MainActor private final class Viewer {
        var valid = true
        var now = Date()
        var opens = 0
        var retiring: URL?
        func retireDuringRead(_ gateway: CommunityStreamGateway) -> Bool {
            opens += 1
            if opens == 3, let retiring { gateway.retireBufferedFile(retiring) }
            return true
        }
        var approved = true
    }

    private actor Delay {
        var calls = 0
        func begin() { calls += 1 }
    }

    @MainActor private static func socketDeadlines() async throws {
        let delay = Delay()
        let gateway = CommunityStreamGateway(streamOperation: { _, head, body in
            await delay.begin()
            try await Task.sleep(nanoseconds: 630_000_000)
            try await head(.init(statusCode: 200, headers: ["content-length": "3"]))
            try await body(Data("one".utf8))
        })
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 { group.addTask { try await gateway.start() } }
            try await group.waitForAll()
        }
        defer { gateway.stop() }
        let url = try gateway.register(upstream: source)
        do {
            try await PinnedHTTPClient.delayedSingleSend(url, delayBudget: 2.4)
            check(true, "one resolver can use the remaining response budget")
        } catch { check(false, "lost the only resolver request after one eighth of the response budget") }
        do {
            try await PinnedHTTPClient.delayedSingleSend(url, delayBudget: 0.25)
            check(false, "a slow resolver still obeys the total deadline")
        } catch PinnedHTTPClient.Failure.timedOut { check(true, "total deadline still enforced") }
        check(await delay.calls == 2, "no retries after either request was sent")
        gateway.stop()
        try await gateway.start()
        check((try? gateway.register(upstream: target)) != nil, "listener restarts after stopping")
    }

    @MainActor private static func episodeLocations() async throws {
        for (suffix, reason) in [("/show/movie.mkv", nil), ("/show/movie.mkv?episode=3", "query"),
                                 ("/wrong/movie.mkv", "folder"), ("/wrong.mkv?episode=3", "filename"),
                                 ("/show/wrong%2Emkv", "filename"), ("/wrong/movie.mkv?episode=3", "folder")] {
            let location = URL(string: "https://media.example.org" + suffix)!
            var checks = 0
            do {
                let accepted = try NextVideoReadPolicy.checkEpisode(location) { sample in
                    checks += 1
                    return !sample.path.contains("wrong") && sample.query == nil
                }
                check(accepted && reason == nil && checks == 1, "only the original location can admit the opening")
            } catch let refusal as NextVideoReadPolicy.Conflict {
                check(refusal.rawValue == reason, "only a fixed category is retained for a conflicting address")
            }
        }
        let key = NextVideoPreloader.Key(episode: "s1e2", generation: 8, source: source)
        for suffix in ["?s=1&e=3", "?file=Show.S01E03.mkv", "?s=1&e=2", "?opaque=token", "?busy=1", "?s=1&e=3#fragment"] {
            let origin = Origin()
            let destination = URL(string: target.absoluteString + suffix)!
            let disagrees = suffix.contains("e=3") || suffix.contains("S01E03")
            let busy = suffix == "?busy=1"
            let via = suffix.contains("file=") ? URL(string: "https://cdn.example/opaque.mkv") : nil
            await origin.signed(destination, via: via)
            await origin.busy(busy)
            let slot = NextVideoPreloader(prepare: { _, _, permits, _ in
                try await PinnedHTTPClient.withTimeout(2) { try await load(origin, permits: permits) }
            })
            defer { slot.stop() }
            var conflicts = 0
            slot.update(key, position: 850, duration: 1_000, eligible: true, expectedSize: nil,
                        permitsMediaLocation: { $0 != destination || !disagrees },
                        onConflict: { conflicts += 1 }, allow: { true }, current: { true })
            for _ in 0..<200 where slot.busy { try await Task.sleep(nanoseconds: 5_000_000) }
            let requests = await origin.calls
            check(!disagrees || requests.map(\.url) == [source, via].compactMap { $0 },
                  "a contradictory destination receives no request \(suffix)")
            check(conflicts == (disagrees ? 1 : 0) &&
                  slot.conflictingSource(episode: key.episode, generation: 8) == (disagrees ? source : nil) &&
                  slot.conflictingSource(episode: key.episode, generation: 9) == nil &&
                  slot.conflictingSource(episode: "s1e3", generation: 8) == nil,
                  "the refusal belongs only to the prepared episode and generation")
            check(slot.canUseSource(key) == !disagrees, "known wrong media cannot fall through to ordinary playback \(suffix)")
            check((slot.take(key) != nil) == (!disagrees && !busy),
                  "only matching and opaque playable redirects can hand off \(suffix)")
        }
        for retired in [false, true] {
            let viewer = Viewer(), origin = Origin()
            let slot = NextVideoPreloader(prepare: { _, _, permits, _ in
                if retired { viewer.valid = false }
                return try await load(origin, permits: permits)
            })
            defer { slot.stop() }
            var conflicts = 0
            slot.update(key, position: 850, duration: 1_000, eligible: true, expectedSize: nil,
                        permitsMediaLocation: { _ in false }, onConflict: { conflicts += 1 },
                        allow: { true }, current: { viewer.valid })
            for _ in 0..<200 where slot.busy { try await Task.sleep(nanoseconds: 5_000_000) }
            check(await origin.calls.isEmpty, "a contradictory initial location receives no request")
            check(slot.canUseSource(key) == retired && conflicts == (retired ? 0 : 1),
                  "a retired owner cannot retire a new episode pick")
            slot.invalidate()
            check(slot.canUseSource(key) && slot.conflictingSource(episode: key.episode, generation: 8) == nil,
                  "a retired generation cannot block a fresh lookup")
        }
    }

    @MainActor private static func anotherVerifiedFileBeforeCredits() async throws {
        let first = NextVideoPreloader.Key(episode: "s1e2", generation: 8, source: source)
        let second = NextVideoPreloader.Key(episode: first.episode, generation: first.generation, source: target)
        let other = URL(string: "https://delivery.example/C.mkv")!
        for secondConflicts in [false, true] {
            let viewer = Viewer(), origin = Origin()
            let wrong = URL(string: target.absoluteString + "?s=1&e=3")!
            await origin.signed(wrong)
            let slot = NextVideoPreloader(prepare: { url, _, permits, current in
                try await NextVideoBuffer.load(source: url, expectedSize: nil, headBytes: headBytes,
                    tailBytes: tailBytes, stream: await origin.stream, permitsMediaLocation: permits, current: current)
            })
            defer { slot.stop() }
            func warm(_ key: NextVideoPreloader.Key) async throws {
                slot.update(key, position: 700, duration: 1_000, eligible: true, expectedSize: nil,
                            permitsMediaLocation: { $0 != wrong && (!secondConflicts || $0 != target) },
                            allow: { true }, current: { viewer.valid })
                for _ in 0..<200 where slot.busy { try await Task.sleep(for: .milliseconds(5)) }
            }
            try await warm(first)
            check(!slot.allowReplacement(for: first, with: source) &&
                  !slot.allowReplacement(for: second, with: other),
                  "a different or stale pick cannot consume the replacement slot")
            viewer.valid = false
            check(!slot.allowReplacement(for: first, with: target), "a profile switch cancels the second read")
            viewer.valid = true
            check(slot.allowReplacement(for: first, with: target) && !slot.allowReplacement(for: first, with: other),
                  "one replacement can be armed for this episode")
            try await warm(second)
            check(!slot.allowReplacement(for: second, with: other), "a second conflict cannot fan out")
            check(!slot.canUseSource(first) && slot.canUseSource(second) != secondConflicts,
                  "the original and any additional contradictory file stay blocked")
            let refused: Set<URL> = secondConflicts ? [source, target] : [source]
            check(slot.beginAdvance(episode: first.episode, generation: first.generation) == refused,
                  "every conflicting source survives the switch")
            check((slot.take(second) != nil) != secondConflicts,
                  "only the verified alternative can supply the opening bytes")
            check(slot.beginAdvance(episode: first.episode, generation: 9) == refused &&
                  !refused.contains(other), "audio failover must skip both failures and allow another valid source")
            check(await origin.calls.allSatisfy { $0.url != wrong }, "no read reaches the wrong episode")
            slot.stop()
            check(slot.rejectedSources(episode: first.episode).isEmpty, "a new playback session has no stale refusals")
        }
    }

    @MainActor private static func automaticRetryAfterConflict() async throws {
        let key = NextVideoPreloader.Key(episode: "s1e2", generation: 12, source: source)
        let other = URL(string: "https://delivery.example/C.mkv")!
        let viewer = Viewer(), origin = Origin()
        await origin.signed(URL(string: target.absoluteString + "?s=1&e=3")!)
        let slot = NextVideoPreloader(prepare: { _, _, permits, _ in try await load(origin, permits: permits) })
        defer { slot.stop() }
        func advance(_ target: String, generation: Int) -> Set<URL> {
            slot.beginAdvance(episode: target, generation: generation)
        }
        func prepare() async throws {
            slot.update(key, position: 850, duration: 1_000, eligible: true, expectedSize: nil,
                        permitsMediaLocation: { $0 == source }, allow: { true }, current: { viewer.valid })
            for _ in 0..<200 where slot.busy { try await Task.sleep(nanoseconds: 5_000_000) }
            check(advance(key.episode, generation: key.generation) == [source], "A is refused on first advance")
            _ = slot.take(nil)
        }
        try await prepare()
        // B has no matching audio. The player invalidates preparation and acquires a new generation
        // before trying the same episode again. The add-on may change A's display name and row ID.
        slot.invalidate()
        let blocked = advance(key.episode, generation: key.generation + 1)
        let rows = [("A renamed", source), ("B", target), ("C", other)]
        let audioFailures: Set<String> = ["B"]
        let candidates = EpisodeRedirectVeto.$resolving.withValue(blocked) {
            rows.filter {
                !audioFailures.contains($0.0)
                    && EpisodeRedirectVeto.permits($0.1.absoluteString, excluding: EpisodeRedirectVeto.resolving)
            }
        }
        check(candidates.map { $0.0 } == ["C"] && audioFailures.count == 1,
              "B failing audio cannot re-admit A or consume another audio retry")
        let ordinary = slot.rejectedSources(episode: key.episode)
        check(rows.filter { EpisodeRedirectVeto.permits($0.1.absoluteString, excluding: ordinary) }
                .map { $0.0 } == ["B", "C"],
              "ordinary automatic failover excludes a renamed A from a new listing")
        check(EpisodeRedirectVeto.resolving.isEmpty && slot.rejectedSources(episode: "s1e3").isEmpty,
              "the rejection cannot filter a manual listing or another episode")
        check(!slot.canUseSource(.init(episode: key.episode, generation: 14, source: source)),
              "a new preparation generation cannot be used to reopen A")
        slot.clearRejectedSource()
        check(advance(key.episode, generation: 14).isEmpty && slot.canUseSource(key),
              "an accepted manual selection clears the refusal")
        try await prepare()
        check(advance("s1e3", generation: 14).isEmpty && advance(key.episode, generation: 15).isEmpty,
              "changing episode retires a previous refusal for a later visit")
        try await prepare()
        viewer.valid = false
        check(slot.rejectedSources(episode: key.episode).isEmpty, "the original source owner retired")
        viewer.valid = true
        check(advance(key.episode, generation: 15).isEmpty, "a replacement owner cannot inherit a stale refusal")
        try await prepare()
        slot.stop()
        check(slot.rejectedSources(episode: key.episode).isEmpty, "leaving playback retires the in-memory refusal")
    }

    @MainActor private static func pauseAfterBuffering() async throws {
        // The origin survives the initial 150 s countdown, but no longer does after a 200 s pause.
        // Use both a complete direct file and a partial opening with its own delivery deadline.
        for deliveryLifetime in [nil, 900, 478] as [Int?] {
            let viewer = Viewer(), origin = Origin()
            let issued = Date(timeIntervalSince1970: 1_800_000_000)
            viewer.now = issued
            let selection = URL(string: source.absoluteString + "?expires=1800000300")!
            let redirect = deliveryLifetime.map { URL(string: target.absoluteString + "?expires=\(1_800_000_000 + $0)")! }
            await origin.signed(redirect ?? selection)
            let upstream = await origin.stream
            let slot = NextVideoPreloader(now: { viewer.now }, prepare: { url, _, permits, current in
                try await NextVideoBuffer.load(source: url, expectedSize: nil,
                    headBytes: redirect == nil ? content.count : headBytes, tailBytes: tailBytes,
                    stream: { request, head, body in
                        if let redirect, request.url == selection {
                            try await head(.init(statusCode: 302, headers: ["location": redirect.absoluteString]))
                        } else {
                            try await upstream(request, head, body)
                        }
                    }, permitsMediaLocation: permits, current: current)
            })
            defer { slot.stop() }
            let key = NextVideoPreloader.Key(episode: "s1e2", generation: 7, source: selection)
            slot.update(key, position: 850, duration: 1_000, eligible: true, expectedSize: nil,
                        permitsMediaLocation: { _ in true }, allow: { true }, current: { viewer.valid })
            for _ in 0..<200 where slot.busy { try await Task.sleep(nanoseconds: 5_000_000) }
            viewer.now.addTimeInterval(200)
            func shouldReplace(_ candidate: NextVideoPreloader.Key) -> Bool {
                slot.needsSignedRenewal(candidate, preparedAt: issued, position: 850, duration: 1_000)
            }
            if deliveryLifetime == 478 {
                check(shouldReplace(key), "a redirect reaching the margin still needs a fresh selection")
                continue
            }
            check(!shouldReplace(key), "a pause retains a complete file or long-lived delivery through the countdown")
            let other = URL(string: selection.absoluteString + "&other=1")!
            check(shouldReplace(.init(episode: "s1e3", generation: 7, source: selection)) &&
                  shouldReplace(.init(episode: key.episode, generation: 8, source: selection)) &&
                  shouldReplace(.init(episode: key.episode, generation: 7, source: other)),
                  "another episode, generation or source cannot suppress renewal")
            viewer.valid = false
            check(shouldReplace(key), "a retired owner cannot vouch for a ready delivery")
            viewer.valid = true
            viewer.now.addTimeInterval(150)
            check(!slot.canUseSource(.init(episode: key.episode, generation: 8, source: selection)),
                  "another generation cannot use this opening after its own link expires")
            guard slot.canUseSource(key), let ready = slot.take(key),
                  let local = slot.open(ready, episode: key.episode, source: key.source) else {
                check(false, "Next consumes the retained file after the origin expires")
                continue
            }
            slot.didLoad(local)
            let middle = try await get(local, "80-95")
            check(middle.1 == 206 && middle.0 == content.subdata(in: 80..<96),
                  "Next serves the retained file after the origin expires")
        }
    }

    @MainActor private static func episodeExpiry() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let origin = Origin()
        let slot = NextVideoPreloader(now: { now }, prepare: { url, _, permits, current in
            try await NextVideoBuffer.load(source: url, expectedSize: nil, headBytes: headBytes,
                                           tailBytes: tailBytes, stream: await origin.stream,
                                           permitsMediaLocation: permits, current: current)
        })
        defer { slot.stop() }
        func episode(_ query: String) -> NextVideoPreloader.Key {
            .init(episode: "s1e2", generation: 1, source: URL(string: source.absoluteString + "?" + query)!)
        }
        for query in ["s=1&e=2&expires=1799999990", "e=2&EXP=1799999990000&expires=1800000500",
                      "e=2&e=1799999990"] {
            let candidate = episode(query)
            check(slot.sourceExpiry(candidate.source) == now.addingTimeInterval(-10) && !slot.canUseSource(candidate),
                  "the earliest signed deadline survives an episode field in \(query)")
        }
        for query in ["e=2&expires=invalid", "e=2&X-Amz-Expires=120", "e=2&exp=2", "e=invalid"] {
            check(!slot.canUseSource(episode(query)), "invalid or expired deadline fails closed in \(query)")
        }
        let key = episode("s=1&e=2")
        let selection = key.source
        await origin.signed(selection)
        slot.update(key, position: 800, duration: 1000, eligible: true, expectedSize: nil,
                    permitsMediaLocation: { _ in true }, allow: { true }, current: { true })
        for _ in 0..<200 where slot.busy { try await Task.sleep(nanoseconds: 5_000_000) }
        guard let ready = slot.take(key), let local = slot.open(ready, episode: key.episode, source: selection) else {
            check(false, "a partial same-URL opening with s=1&e=2 can reach playback")
            return
        }
        slot.didLoad(local)
        let middle = try await get(local, "80-95")
        let calls = await origin.calls
        check(middle.1 == 206 && middle.0 == content.subdata(in: 80..<96) &&
              calls.count == 3 && calls.allSatisfy { $0.url == selection },
              "a partial episode opening serves an uncached range from the unmodified URL")
    }

    @MainActor private static func sessions() async throws {
        let viewer = Viewer(), origin = Origin(), gateway = CommunityStreamGateway.shared
        let key = NextVideoPreloader.Key(episode: "episode-2", generation: 7, source: source)
        let other = NextVideoPreloader.Key(episode: "episode-2", generation: 8, source: source)
        let slot = NextVideoPreloader(now: { viewer.now }, prepare: { _, _, _, _ in
            viewer.opens += 1
            return try await load(origin)
        })
        func tick(_ position: Double, healthy: Bool = true) {
            slot.update(key, position: position, duration: 1000, eligible: healthy, expectedSize: nil,
                        permitsMediaLocation: { _ in true }, authorized: { viewer.approved }, allow: { true }, current: { viewer.valid })
        }
        func settle() async throws {
            for _ in 0..<200 where slot.busy { try await Task.sleep(nanoseconds: 5_000_000) }
            check(!slot.busy, "operation completed")
        }
        tick(639)
        tick(640, healthy: false)
        viewer.approved = false
        tick(641)
        try await settle()
        check(viewer.opens == 0, "no preparation before admission")
        viewer.approved = true
        for _ in 0..<100 { tick(642) }
        try await settle()
        tick(753)
        check(viewer.opens == 1, "one opener for the same source")
        check(slot.take(other) == nil, "cannot adopt a different generation")
        for reconnect in [false, true] {
            var policy = PreparedEpisodeAttemptPolicy()
            let initial = policy.evaluate(targetEpisodeID: key.episode, position: 1_600, duration: 3_000,
                                          now: 0, retainedRefreshesTransport: true)!
            _ = policy.complete(initial, succeeded: true, now: 10)
            let refresh = policy.evaluate(targetEpisodeID: key.episode, position: 2_650, duration: 3_000,
                                          now: 2_640, retainedRefreshesTransport: true)!
            check(refresh.refreshesReadyValue, "a rewarm is in flight with the selected source still held")
            slot.invalidate()
            tick(650)
            try await settle()
            let beforePause = viewer.opens
            slot.pauseSpeculation()
            _ = policy.complete(refresh, succeeded: false, now: 2_641)
            check(policy.ready && policy.readyAt == 10, "the constraint keeps the retained source and its age")
            if reconnect { tick(700) }
            try await settle()
            check(viewer.opens == beforePause, "restoring the connection cannot reopen the retained file")
            check(slot.take(key) != nil, "Next can claim the original bytes during a constraint or after it clears")
        }
        slot.invalidate()
        tick(780)
        try await settle()
        viewer.valid = false
        check(slot.take(key) == nil, "owner change")
        viewer.valid = true
        slot.invalidate()
        tick(800)
        try await settle()
        viewer.now.addTimeInterval(601)
        check(slot.take(key) == nil, "sleep expired the buffer")
        slot.invalidate()
        tick(814)
        try await settle()
        let opens = viewer.opens
        tick(639)
        tick(640)
        try await settle()
        check(viewer.opens == opens && slot.take(key) != nil, "scrubbing across six minutes keeps one prepared file")
        slot.invalidate()
        tick(642)
        try await settle()
        viewer.approved = false
        tick(643)
        check(slot.take(key) == nil, "revoked permission discarded the ready file")
        viewer.approved = true
        slot.invalidate()
        tick(822)
        try await settle()
        let prepared = slot.take(key)
        check(prepared != nil, "current generation can pass its receipt to playback")
        func renewedReceipt() async throws -> NextVideoPreloader.Ready {
            tick(822)
            try await settle()
            return slot.take(key)!
        }
        check(slot.open(prepared, episode: "episode-3", source: source) == nil, "wrong episode")
        check(slot.open(prepared, episode: key.episode, source: target) == nil, "wrong URL")
        slot.pauseSpeculation() // A cost change after Play Next cannot revoke a claimed handoff.
        let countBeforeHandoff = viewer.opens
        tick(822)
        try await settle()
        check(viewer.opens == countBeforeHandoff, "a delayed tick cannot warm the handed-off episode again")
        let local = slot.open(prepared, episode: key.episode, source: key.source)!
        check(slot.openingInput(matching: target) == nil, "a redirect is not a buffered remux input")
        check(slot.openingInput(matching: nil) == nil, "a normal retry does not consume the opening")
        let input = slot.openingInput(matching: local)!
        func consume(_ url: URL, headers: [String: String]? = nil, live: Bool = false,
                     sidecar: URL? = nil, localMount: Bool = true) -> URL? {
            input.take(source: url, headers: headers, live: live, audioSidecar: sidecar,
                       remux: .plain, localMount: localMount)
        }
        check(consume(target) == nil, "wrong add-on")
        check(consume(key.source, headers: ["X-Test": "denied"]) == nil, "no request headers on loopback")
        check(consume(key.source, live: true) == nil, "no live remux")
        check(consume(key.source, sidecar: target) == nil, "no secondary audio")
        check(consume(key.source, localMount: false) == nil, "no external receiver")
        check(!input.adopted, "rejected routes do not retain the opening")
        check(consume(key.source) == local && input.adopted, "the plain remuxer gets exactly the mounted file")
        check(consume(key.source) == nil, "no implicit reuse on retry")
        slot.didLoad(local)
        check(slot.open(prepared, episode: key.episode, source: key.source) == nil,
              "a copied receipt cannot mount a second transport")
        check(slot.take(key) == nil, "single use")
        check(slot.openingInput(matching: local) == nil, "a mounted input is no longer an opening")
        let started = try await get(local, "0-10")
        check(started.1 == 206, "adopted generation is independent of the old preparation")
        gateway.invalidateCommunity()
        check(try await get(local, "0-1").1 == 206, "provider refresh kept active playback")
        let refused = slot.open(try await renewedReceipt(), episode: key.episode, source: key.source)!
        let discarded = slot.openingInput(matching: refused)!
        slot.discardOpening()
        check(discarded.takeForAether(active: true, source: key.source, headers: nil, live: false,
                                     audioSidecar: nil) == nil, "captured input cannot revive a discarded opening")
        let changed = slot.open(try await renewedReceipt(), episode: key.episode, source: key.source)!
        let staleInput = slot.openingInput(matching: changed)!
        viewer.valid = false
        check(staleInput.takeForAether(active: true, source: key.source, headers: nil, live: false,
                                  audioSidecar: nil) == nil, "owner must still match at actual Aether claim")
        slot.discardOpening()
        viewer.valid = true
        let held = try await renewedReceipt()
        slot.invalidate()
        check(slot.open(held, episode: key.episode, source: key.source) == nil,
              "revoked receipt cannot mount even at identical episode and source")
        check(try await get(refused, "0-1").1 == 404, "rejected candidate removed")
        check(try await get(local, "0-1").1 == 206, "rejected candidate kept previous playback")
        slot.didLoad(nil)
        let gone = try await get(local, "0-10")
        check(gone.1 == 404, "next load retired the previous file")
        let older = try await renewedReceipt()
        slot.update(other, position: 822, duration: 1000, eligible: false, expectedSize: nil,
                    permitsMediaLocation: { _ in true }, allow: { true }, current: { true })
        check(slot.open(older, episode: key.episode, source: key.source) == nil,
              "a changed episode generation revokes an unopened same-URL handoff")
        let remount = slot.open(try await renewedReceipt(), episode: key.episode, source: key.source)!
        let attached = slot.openingInput(matching: remount)!
        check(attached.take(source: key.source, headers: nil, live: false, audioSidecar: nil,
                            remux: .plain, localMount: true) == remount, "local input adopted")
        slot.didLoad(remount)
        check(try await get(remount, "0-1").1 == 206, "mounted HLS can keep reading the input")
        attached.retire()
        check(try await get(remount, "0-1").1 == 404, "internal audio or seek remount releases its input")
        let dv = slot.open(try await renewedReceipt(), episode: key.episode, source: key.source)!
        let dvInput = slot.openingInput(matching: dv)!
        func takeDV(_ url: URL = source, headers: [String: String]? = nil, live: Bool = false,
                    sidecar: URL? = nil, local: Bool = true) -> URL? {
            dvInput.take(source: url, headers: headers, live: live, audioSidecar: sidecar,
                         remux: .dolbyVision, localMount: local)
        }
        check(takeDV(target) == nil && takeDV(headers: ["X-Session": "test"]) == nil &&
              takeDV(live: true) == nil && takeDV(sidecar: target) == nil && takeDV(local: false) == nil,
              "DV cannot change source, carry headers or target a live, sidecar or external route")
        let beforeDV = await origin.calls.count
        check(!dvInput.adopted && takeDV() == dv && dvInput.adopted && takeDV() == nil,
              "one local DV opening for the exact MKV")
        slot.didLoad(dv)
        check(try await get(dv, "0-63").0 == content.prefix(headBytes), "local DV remux reads original prefix")
        check(try await get(dv, "-16").0 == content.suffix(tailBytes), "local DV remux reads original tail")
        check(await origin.calls.count == beforeDV, "DV opening and tail need no second origin request")
        dvInput.retire()
        check(try await get(dv, "0-1").1 == 404, "retiring DV releases the local file")
        let oldDV = slot.open(try await renewedReceipt(), episode: key.episode, source: key.source)!
        let oldDVInput = slot.openingInput(matching: oldDV)!
        viewer.valid = false
        check(oldDVInput.take(source: source, headers: nil, live: false, audioSidecar: nil,
                              remux: .dolbyVision, localMount: true) == nil, "DV owner must survive until claim")
        slot.discardOpening()
        viewer.valid = true
        let accepted = try await renewedReceipt()
        let reads = await origin.calls.count
        let aether = slot.open(accepted, episode: key.episode, source: key.source)!
        let direct = slot.openingInput(matching: aether)!
        func consumeDirect(_ source: URL, active: Bool = true, headers: [String: String]? = nil,
                           live: Bool = false, sidecar: URL? = nil) -> URL? {
            direct.takeForAether(active: active, source: source, headers: headers, live: live, audioSidecar: sidecar)
        }
        check(consumeDirect(target) == nil, "no other Aether source")
        check(consumeDirect(key.source, active: false) == nil, "no Aether transport after a player change")
        check(consumeDirect(key.source, headers: ["X-Session": "test"]) == nil, "no Aether request headers")
        check(consumeDirect(key.source, live: true) == nil, "no live Aether playback")
        check(consumeDirect(key.source, sidecar: target) == nil, "no separate audio for Aether")
        check(!direct.adopted && consumeDirect(key.source) == aether, "Aether gets the retained opening once")
        check(consumeDirect(key.source) == nil && direct.adopted, "no direct replay")
        check(direct.take(source: key.source, headers: nil, live: false, audioSidecar: nil,
                          remux: .plain, localMount: true) == nil, "no remux reuse after direct playback")
        slot.didLoad(aether)
        check(try await get(aether, "0-1").1 == 206, "Aether input survives the handoff")
        check(await origin.calls.count == reads, "reading the prepared Aether prefix opens no second origin request")
        tick(835)
        try await settle()
        slot.didLoad(nil)
        check(try await get(aether, "0-1").1 == 404, "a player change retires the Aether input")
        check(slot.take(key) != nil, "a player change preserves a separate upcoming preparation")
        slot.stop()
        let slow = NextVideoPreloader(prepare: { _, _, _, _ in
            try? await Task.sleep(nanoseconds: 500_000_000)
            return try await load(origin)
        })
        slow.update(key, position: 780, duration: 1000, eligible: true, expectedSize: nil,
                    permitsMediaLocation: { _ in true }, allow: { true }, current: { true })
        await Task.yield()
        check(slow.take(key) == nil, "pressing Next never waits")
        try await Task.sleep(nanoseconds: 10_000_000)
        check(slow.take(key) == nil, "a late opener cannot publish")
        let discontinuity = NextVideoPreloader(prepare: { _, _, _, _ in
            viewer.opens += 1
            try await Task.sleep(nanoseconds: 12_000_000)
            return try await load(origin)
        })
        let before = viewer.opens
        func progress(_ healthy: Bool, _ permission: Bool) {
            discontinuity.update(key, position: 680, duration: 1000, eligible: healthy, expectedSize: nil,
                                 permitsMediaLocation: { _ in true }, authorized: { permission }, allow: { true }, current: { viewer.valid })
        }
        progress(true, true)
        progress(false, true)
        progress(true, true)
        for _ in 0..<200 where discontinuity.busy { try await Task.sleep(nanoseconds: 5_000_000) }
        check(viewer.opens == before + 1 && discontinuity.take(key) != nil,
              "transient buffering tick does not abandon the only opener")
        progress(true, true)
        try await Task.sleep(nanoseconds: 3_000_000)
        progress(true, false)
        try await Task.sleep(nanoseconds: 50_000_000)
        check(discontinuity.take(key) == nil, "disabling preload while reading stops publication")
        progress(true, true)
        try await Task.sleep(nanoseconds: 3_000_000)
        let sent = viewer.opens
        discontinuity.pauseSpeculation()
        check(!discontinuity.busy, "a metered handover stops an in-flight read")
        progress(true, true)
        try await Task.sleep(nanoseconds: 30_000_000)
        check(viewer.opens == sent && discontinuity.take(key) == nil,
              "restoring Wi-Fi does not duplicate a request for the same generation")
        // A signed add-on selection is different from its downstream redirect. An expiring
        // selection must be refreshed by the original source owner before opening media.
        let initial = viewer.opens
        let directSlot = NextVideoPreloader(now: { viewer.now }, prepare: { _, _, _, _ in
            viewer.opens += 1
            return try await load(origin)
        })
        let expiredURL = URL(string: source.absoluteString + "?expires=\(Int(viewer.now.timeIntervalSince1970)-10)")!
        let episodeURL = URL(string: source.absoluteString + "?s=1&e=2")!
        func directKey(_ url: URL) -> NextVideoPreloader.Key {
            .init(episode: key.episode, generation: key.generation, source: url)
        }
        check(!directSlot.canUseSource(directKey(expiredURL)), "an expired signed link cannot reach the player after a pause")
        check(directSlot.canUseSource(directKey(episodeURL)) && directSlot.sourceExpiry(episodeURL) == nil,
              "a short episode query is not a signed timestamp")
        func visitSigned(remaining: Double, lifetime: Int) async throws {
            let expires = Int(viewer.now.timeIntervalSince1970) + lifetime
            let selected = directKey(URL(string: source.absoluteString + "?expires=\(expires)")!)
            directSlot.update(selected, position: 1000 - remaining, duration: 1000, eligible: true, expectedSize: nil,
                          permitsMediaLocation: { _ in true }, allow: { true }, current: { true })
            for _ in 0..<100 where directSlot.busy { try await Task.sleep(nanoseconds: 3_000_000) }
        }
        try await visitSigned(remaining: 360, lifetime: 300)
        try await visitSigned(remaining: 50, lifetime: 100)
        check(viewer.opens == initial, "do not spend an opening on a link expiring before handoff or its first reads")
        try await visitSigned(remaining: 150, lifetime: 300)
        check(viewer.opens == initial + 1, "the renewed selection buffers once on the same generation")
        directSlot.stop()

        let long = Origin()
        let recheck = NextVideoPreloader(now: { viewer.now }, prepare: { _, _, _, _ in try await load(long) })
        func watch(_ pos: Double) async throws {
            recheck.update(key, position: pos, duration: 3000, eligible: true, expectedSize: nil,
                           permitsMediaLocation: { _ in true }, allow: { true }, current: { viewer.valid })
            for _ in 0..<100 where recheck.busy { try await Task.sleep(nanoseconds: 3_000_000) }
        }
        try await watch(2250)
        try await watch(2639)
        check(await long.calls.isEmpty, "start at six minutes remaining even on a long episode")
        try await watch(2640)
        check(await long.calls.count == 3, "range read starts at six minutes")
        viewer.now.addTimeInterval(500)
        try await watch(2840)
        try await watch(2841)
        let requests = await long.calls
        check(requests.count == 4 && requests.last?.headers["Range"] == "bytes=0-15" &&
              requests.last?.headers["If-Range"] == tag, "one small validation on a long episode")
        check(requests.filter { $0.url == source }.count == 1, "no second add-on open")
        viewer.now.addTimeInterval(151)
        check(recheck.take(key) != nil, "long episode stayed prepared")
        try await watch(2640)
        await long.replace()
        viewer.now.addTimeInterval(501)
        try await watch(2751)
        check(recheck.take(key) == nil, "changed file cannot renew")
        let signed = Origin()
        let expiry = Int(viewer.now.timeIntervalSince1970) + 300
        await signed.signed(URL(string: target.absoluteString + "?expires=\(expiry)")!)
        let expiring = NextVideoPreloader(now: { viewer.now }, prepare: { _, _, _, _ in try await load(signed) })
        expiring.update(key, position: 640, duration: 1000, eligible: true, expectedSize: nil,
                        permitsMediaLocation: { _ in true }, allow: { true }, current: { true })
        for _ in 0..<100 where expiring.busy { try await Task.sleep(nanoseconds: 3_000_000) }
        viewer.now.addTimeInterval(301)
        check(expiring.take(key) == nil, "an expired delivery URL cannot strand playback after the cached prefix")
        for lifetime in [30, 90, 120, 180, 300, 900] {
            let delivery = Origin()
            let signedSlot = NextVideoPreloader(now: { viewer.now }, prepare: { _, _, _, _ in try await load(delivery) })
            for remaining in stride(from: 360, through: 5, by: -5) {
                let stamp = Int(viewer.now.timeIntervalSince1970) + lifetime
                await delivery.signed(URL(string: target.absoluteString + "?expires=\(stamp)")!)
                signedSlot.update(key, position: Double(1000 - remaining), duration: 1000, eligible: true,
                                  expectedSize: nil, permitsMediaLocation: { _ in true }, allow: { true }, current: { true })
                for _ in 0..<100 where signedSlot.busy { try await Task.sleep(nanoseconds: 3_000_000) }
                viewer.now.addTimeInterval(5)
            }
            viewer.now.addTimeInterval(6)
            check((signedSlot.take(key) != nil) == (lifetime > 120),
                  "a partial \(lifetime)-second redirect needs runway for uncached ranges after handoff")
            let calls = await delivery.calls
            check(calls.filter { $0.url == source }.count == (lifetime > 120 && lifetime < 480 ? 2 : 1),
                  "only one renewal for a \(lifetime)-second link that cannot survive the advance")
        }
        let stale = Origin()
        let changedSlot = NextVideoPreloader(now: { viewer.now }, prepare: { _, _, _, _ in try await load(stale) })
        for pos in [640, 960, 980] {
            if pos == 960 { await stale.replace() }
            await stale.signed(URL(string: target.absoluteString + "?exp=\(Int(viewer.now.timeIntervalSince1970) + 300)")!)
            changedSlot.update(key, position: Double(pos), duration: 1000, eligible: true, expectedSize: nil,
                               permitsMediaLocation: { _ in true }, allow: { true }, current: { true })
            for _ in 0..<100 where changedSlot.busy { try await Task.sleep(nanoseconds: 3_000_000) }
            viewer.now.addTimeInterval(pos == 640 ? 320 : 20)
        }
        check(changedSlot.take(key) == nil, "a changed file cannot replace the confirmed video during link renewal")
        check(await stale.calls.filter { $0.url == source }.count == 2, "a failed renewal never loops")
        let untrusted = URL(string: "https://addon.example/access/secret.mkv?token=private")!
        var rejected = false
        do {
            try await PinnedHTTPClient.stream(.init(url: untrusted), resolver: { _ in
                fatalError("revoked before resolution")
            }, current: { false }, onHead: { _ in }, onBody: { _ in })
        } catch { rejected = true }
        check(rejected, "owner checked before resolving")
        gateway.stop()
    }

    @MainActor private static func directMovies() async throws {
        let movie = URL(string: "https://addon.example/next.MP4")!
        let brand = Data([0,0,0,16]) + Data("ftypisom".utf8) + Data(count: 4)
        let media = Data([0,0,0,16]) + Data("mdat".utf8) + Data(count: 8)
        let index = Data([0,0,0,20]) + Data("moov".utf8) + Data(count: 12)
        let fragment = Data([0,0,0,8]) + Data("moof".utf8)
        let video = brand + media + index
        var unknown = brand
        unknown.replaceSubrange(8..<12, with: "avif".utf8)
        let cases: [(Data, String, Bool)] = [
            (video, "video/mp4", true), (brand + index + media, "application/octet-stream", true),
            (video, "video/x-matroska", false), (content, "video/mp4", false),
            (unknown + index + media, "video/mp4", false), (brand + media, "video/mp4", false),
            (video + index, "video/mp4", false), (video + fragment, "video/mp4", false),
            (video + Data([0,0,0,255]), "video/mp4", false)
        ]
        var inputs = cases.map { (movie, $0.0, $0.1, $0.2) }
        inputs.append((source, video, "video/x-matroska", false)) // MP4 bytes under a .mkv URL
        for (movie, bytes, type, valid) in inputs {
            let key = NextVideoPreloader.Key(episode: "episode-2", generation: 7, source: movie)
            let viewer = Viewer()
            let slot = NextVideoPreloader(prepare: { url, size, permits, current in
                try await NextVideoBuffer.load(source: url, expectedSize: size, stream: { request, head, body in
                    precondition(request.url == movie && request.headers["Range"] == "bytes=0-8388607")
                    try await head(.init(statusCode: 206, headers: [
                        "content-type": type, "content-length": String(bytes.count),
                        "content-range": "bytes 0-\(bytes.count - 1)/\(bytes.count)"
                    ]))
                    try await body(bytes)
                }, permitsMediaLocation: permits, current: current)
            })
            defer { slot.stop() }
            slot.update(key, position: 640, duration: 1000, eligible: true, expectedSize: Int64(bytes.count),
                        permitsMediaLocation: { _ in true }, allow: { true }, current: { viewer.valid })
            for _ in 0..<200 where slot.busy { try await Task.sleep(nanoseconds: 5_000_000) }
            guard let local = slot.open(slot.take(key), episode: key.episode, source: key.source),
                  let input = slot.openingInput(matching: local) else { check(false, "missing movie receipt"); continue }
            func take(_ url: URL = movie, headers: [String:String]? = nil, live: Bool = false,
                      sidecar: URL? = nil, device: Bool = true) -> URL? {
                input.takeForDirectMovie(source: url, headers: headers, live: live, audioSidecar: sidecar, localMount: device)
            }
            check(input.take(source: movie, headers: nil, live: false, audioSidecar: nil,
                             remux: .dolbyVision, localMount: true) == nil, "a direct movie cannot claim a DV remux")
            check(!input.ownsDirectMovie(source: movie, transport: local), "an offer alone cannot enable PiP")
            check(take(target) == nil && take(headers: ["X-User": "test"]) == nil && take(live: true) == nil &&
                  take(sidecar: target) == nil && take(device: false) == nil, "direct movie metadata must match")
            check(take() == (valid ? local : nil) && input.adopted == valid, "movie format and index verified")
            guard valid else { continue }
            slot.didLoad(local)
            let (received, response) = try await URLSession.shared.data(from: local)
            check(response.mimeType == "video/mp4" && received == bytes, "AVPlayer receives typed movie data")
            check(take() == nil && input.ownsDirectMovie(source: movie, transport: local), "exact receipt is one-use")
            check(!input.ownsDirectMovie(source: target, transport: local) &&
                  !input.ownsDirectMovie(source: movie, transport: target), "neither end can be substituted")
            viewer.valid = false
            check(!input.ownsDirectMovie(source: movie, transport: local), "retired viewer cannot change outputs")
            viewer.valid = true
            input.retire()
            check(!input.ownsDirectMovie(source: movie, transport: local) && input.adopted, "retired mount loses output authority")
            check(try await get(local, "0-1").1 == 404, "direct movie released on replacement")
        }
    }

    @MainActor private static func competingReads() async throws {
        let origin = Origin(), gateway = CommunityStreamGateway.shared
        let video = try await load(origin)
        let local = try video.mount(on: gateway, current: { true })
        defer { gateway.retireBufferedFile(local) }
        let pending = Origin()
        await pending.stall(1)
        let preparation = Task { try? await load(pending) }
        await origin.stall(3)
        let readers = (0..<3).map { _ in Task { try? await get(local, "64-79") } }
        for _ in 0..<200 {
            let active = await origin.stalled
            if active == 3, await pending.stalled == 1 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        check(await origin.stalled == 3, "three live readers reached the origin")
        check(await pending.stalled == 1, "one pending opening reached the origin")
        let extra = Origin()
        _ = try? await load(extra)
        check(await extra.calls.isEmpty, "a saturated opening budget makes no extra connection")
        check(try await get(local, "0-8").0 == content.prefix(9), "cached bytes do not need a connection")
        check(await pending.stalled == 1, "a cache hit never cancels a network transfer")
        check(try await get(local, "90-99").0 == content[90...99], "active seek gets the pending slot")
        check(await pending.cancelled == 1, "seek retired the pending transfer first")
        check(await origin.cancelled == 0, "the other active reads were not displaced")
        await pending.release()
        await origin.release()
        _ = await preparation.value
        for reader in readers { check(await reader.value?.0 == content[64...79], "live read completed") }
        let other = try await load(extra)
        let otherURL = try other.mount(on: gateway, current: { true })
        defer { gateway.retireBufferedFile(otherURL) }
        await origin.stall(4)
        let seeks = (0..<4).map { _ in Task { try? await get(local, "100-119") } }
        for _ in 0..<200 {
            if await origin.stalled == 4 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        check(await origin.stalled == 4, "all four slots become reusable")
        _ = try? await get(otherURL, "72-90")
        check(await extra.calls.count == 3, "another player cannot cut off unrelated reads")
        check(try await get(local, "76-79").0 == content[76...79], "a new seek retires its own oldest read")
        check(await origin.cancelled == 1, "one superseded request was cancelled")
        await origin.release()
        for seek in seeks { _ = await seek.value }
    }

    @MainActor private static func edgeCases() async throws {
        // A URL can be eligible at the actual episode switch without being safe
        // for a background GET. Check the live slot and every delivery hop.
        for path in ["resolve/123/show.mkv", "service/PlayBack/folder/Episode.mp4",
                     "%72esolve%2Fname/video.mkv", "a%252fplayback%252fshow.mkv",
                     "debrid/unrestrict/video.mkv", "route/play/video.mkv", "stream/opaque",
                     "view/episode.mkv?url=https%3A%2F%2Fmedia.example%2Ffile.mkv",
                     "view/episode.mkv?infohash=" + String(repeating: "a0", count: 20),
                     "view/episode.mkv?link=" + String(repeating: "%42", count: 40),
                     "view/episode.mkv?key=fixture&h=" + String(repeating: "Ef", count: 32),
                     "view/episode.mkv?hash=" + String(repeating: "CE", count: 20),
                     "realdebrid/key/" + String(repeating: "a", count: 40) + "/null/2/Episode.mkv",
                     "files/" + String(repeating: "A0", count: 32) + "/episode.mp4",
                     String(repeating: "0", count: 40) + "/episode.mkv", "nzb/my-id/episode.mkv",
                     "settings/UseNet/file/episode.mkv", "media/TorBox/next.mkv", "AllDebrid/id/next.mp4",
                     "real-debrid/next.mp4", "easynews/file/episode.mkv", "Premiumize/episode.mp4",
                     "episode.mkv?action=resolve", "magnet/next.mkv", "opaque"] {
            let blocked = URL(string: "https://addon.example/" + path)!
            let key = NextVideoPreloader.Key(episode: "s1e2", generation: 35, source: blocked)
            let direct = Origin()
            let slot = NextVideoPreloader(prepare: { url, _, permits, current in
                try await NextVideoBuffer.load(source: url, expectedSize: nil, headBytes: headBytes,
                                               tailBytes: tailBytes, stream: await direct.stream,
                                               permitsMediaLocation: permits, current: current)
            })
            slot.update(key, position: 650, duration: 1_000, eligible: true, expectedSize: nil,
                        permitsMediaLocation: { _ in true }, allow: { true }, current: { true })
            for _ in 0..<100 where slot.busy { try await Task.sleep(nanoseconds: 3_000_000) }
            check(await direct.calls.isEmpty, "no early request for provider action \(path)")
            check(slot.canUseSource(key), "defer to the real advance without rejecting the episode")
            slot.stop()
            let redirected = Origin()
            await redirected.signed(blocked)
            _ = try? await load(redirected)
            check(await redirected.calls.map(\.url) == [source], "no early provider action via redirect \(path)")
        }
        let base = "https://provider.example/settings123/manifest.json?key=viewer99"
        let independent: NextVideoLocationCheck = {
            try NextVideoReadPolicy.requireIndependentDelivery($0, addonBase: base)
            return true
        }
        for path in ["PROVIDER.example./rd/config/next.mkv", "provider.example/different/path/E02.mp4",
                     "provider.example/streaming_provider/item.mkv", "edge.example/dl/%73ettings123/E02.mkv",
                     "edge.example/files/viewer99/item.mp4",
                     "edge.example/files/item.mp4?cfg=%73ettings123", "edge.example/vod/item.mkv?mirror=viewer99",
                     "edge.example/E02.mkv?cfg=media%2Fsettings123%2FE02.mkv"] {
            let blocked = URL(string: "https://" + path)!
            let origin = Origin()
            await origin.signed(blocked)
            let key = NextVideoPreloader.Key(episode: "s1e2", generation: 36, source: source)
            let slot = NextVideoPreloader(prepare: { _, _, permits, _ in
                try await load(origin, permits: permits)
            })
            slot.update(key, position: 650, duration: 1_000, eligible: true, expectedSize: nil,
                        permitsMediaLocation: independent, allow: { true }, current: { true })
            for _ in 0..<100 where slot.busy { try await Task.sleep(nanoseconds: 3_000_000) }
            check(await origin.calls.map(\.url) == [source], "stop before contacting the configured provider")
            check(slot.canUseSource(key) && slot.take(key) == nil, "deferral preserves the source at the switch")
            slot.stop()
            let direct = Origin()
            _ = try? await NextVideoBuffer.load(source: blocked, expectedSize: nil, stream: await direct.stream,
                                               permitsMediaLocation: independent, current: { true })
            check(await direct.calls.isEmpty, "the initial request checks the installed add-on too")
        }
        check((try? await load(Origin(), permits: independent)) != nil, "ordinary CDN read remains available")
        for url in ["https://localhost./file", "https://local.media.local./file",
                    "https://delivery.example/file?token=" + String(repeating: "a", count: 32 * 1024)] {
            let origin = Origin()
            await origin.signed(URL(string: url)!)
            check((try? await load(origin)) == nil, "invalid or oversized destination")
            check(await origin.calls.count == 1, "no transfer to an excluded destination")
        }
        let signed = Origin()
        let exact = URL(string: "https://delivery.example/Part%2F1.mp4?signature=x%2By,z%20w&flag=one&flag=two")!
        await signed.signed(exact)
        _ = try await load(signed)
        let signedReads = await signed.calls
        check(signedReads.map(\.url) == [source, exact, exact], "a signed delivery is never rewritten")
        check(signedReads.allSatisfy { $0.headers["Cookie"] == nil && $0.headers["Authorization"] == nil },
              "a delivery never inherits browser or account credentials")
        let interrupted = Origin()
        await interrupted.revokeAfterHead()
        check((try? await load(interrupted)) == nil, "revoked between chunks")
        let playlist = Origin()
        await playlist.redirectToPlaylist()
        _ = try? await load(playlist)
        check(await playlist.calls.count == 1, "playlist redirect must stop before sending")
        let unknown = Origin()
        check((try? await load(unknown, size: 0)) != nil, "zero videoSize means unknown")
        let dated = Origin()
        await dated.useDate(age: 90)
        let receipt = try? await load(dated)
        check(receipt != nil, "unambiguous modification date")
        check(await dated.calls.last?.headers["If-Range"] == "Sun, 06 Nov 1994 08:49:37 GMT", "conditional by date")
        let sameSecond = Origin()
        await sameSecond.useDate(age: 0)
        check((try? await load(sameSecond)) == nil, "ambiguous modification date")
        let small = Origin(.noValidator)
        let whole = try? await NextVideoBuffer.load(source: source, expectedSize: nil, stream: await small.stream,
                                                   permitsMediaLocation: { _ in true }, current: { true })
        check(whole?.byteCount == content.count, "one complete response needs no splice")
        let mid = Origin(), gateway = CommunityStreamGateway.shared
        let buffered = try await load(mid)
        let url = try buffered.mount(on: gateway, current: { await mid.valid })
        defer { gateway.retireBufferedFile(url) }
        await mid.revokeAfterHead()
        let attempt = try? await get(url, "64-150")
        check(attempt == nil || attempt!.0.count <= 3, "owner revoked during the open GET")
    }

    @MainActor static func main() async throws {
        for (position, duration, expect) in [(639.9, 1000.0, false), (640, 1000, true),
                                              (4320, 5760, false), (5400, 5760, true),
                                              (0, 300, false), (1, 300, true), (1, 361, true),
                                              (0, 0, false), (-1, 300, false), (10, .nan, false),
                                              (875, 1000, true), (1000, 1000, false),
                                              (.nan, 1000, false), (400, 0, false), (800, .infinity, false)] {
            check(NextVideoBuffer.inWindow(position: position, duration: duration) == expect, "at \(position)/\(duration)")
        }
        check(NextVideoBuffer.failureReason(PinnedHTTPClient.Failure.timedOut) == "timeout",
              "timeout and file mismatches must be distinguishable")
        check(NextVideoBuffer.failureReason(URLError(.unknown, userInfo: [NSURLErrorKey: source])) == "transport",
              "diagnostics never repeat an arbitrary error or signed URL")
        let mkv = Origin()
        await mkv.advertise("application/x-matroska")
        let mkvBytes = try? await load(mkv).byteCount
        check(mkvBytes == headBytes + tailBytes, "a validated Matroska application response can warm")
        for fault in Origin.Fault.allCases {
            let origin = Origin(fault)
            do {
                _ = try await load(origin)
                check(false, "accepted \(fault)")
            } catch {
                let reason = NextVideoBuffer.failureReason(error)
                switch fault {
                case .missingRange, .differentRange, .compressed, .conflictingLength:
                    check(reason == "range", "identify refused ranges")
                case .noValidator, .weakValidator: check(reason == "validator", "identify unverifiable objects")
                case .badStatus: check(reason == "status", "identify a server that ignored Range")
                case .changed: check(reason == "changed", "identify a file change without logging a tag")
                case .badMedia: check(reason == "container", "identify unsupported bytes")
                case .html, .ambiguousType, .foldedType, .emptySubtype:
                    check(reason == "mediaType", "identify unusable MIME responses")
                case .tooLong, .truncated: check(reason == "body", "identify a byte count mismatch")
                default: check(["invalid", "destination"].contains(reason), "hide redirect addresses")
                }
            }
            if [.insecure, .credentials, .loopback, .loop, .foldedLocation].contains(fault) {
                check(await origin.calls.count == 1, "contacted a rejected redirect")
            }
        }
        let invalid = Origin()
        await invalid.revoke()
        check((try? await load(invalid)) == nil, "revoked owner")
        check(await invalid.calls.isEmpty, "network after revocation")
        let wrong = Origin()
        check((try? await load(wrong, size: 1000)) == nil, "wrong size")
        let origin = Origin(), gateway = CommunityStreamGateway.shared
        let video = try await load(origin, size: Int64(content.count))
        let calls = await origin.calls
        check(calls.map(\.url) == [source, target, target], "only one add-on resolution")
        check(calls.map { $0.headers["Range"] } == ["bytes=0-63", "bytes=0-63", "bytes=224-239"], "bounded header and index")
        check(calls.last?.headers["If-Range"] == tag, "same file at end")
        check(calls.allSatisfy { $0.headers["User-Agent"] == PlayerMediaRequestIdentity.defaultUserAgent }, "same media identity")
        try await gateway.start()
        defer { gateway.stop() }
        let handoff = Viewer()
        let interrupted = try video.mount(on: gateway, current: { await handoff.retireDuringRead(gateway) })
        handoff.retiring = interrupted
        _ = try? await get(interrupted, nil)
        check(handoff.opens >= 3, "retired while crossing from prefix to network")
        check(await origin.calls.count == 3, "retiring the route blocked a new origin request")
        let local = try video.mount(on: gateway, current: { await origin.valid })
        check(local.host == "127.0.0.1" && !local.absoluteString.contains("example"), "private route")
        let meta = try await get(local, nil, head: true)
        check(meta.1 == 200 && meta.0.isEmpty, "local HEAD")
        for (range, start, end) in [("0-63", 0, 63), ("8-11", 8, 11), ("-12", 228, 239), ("224-", 224, 239)] {
            let (bytes, code, returned) = try await get(local, range)
            check(code == 206 && returned == "bytes \(start)-\(end)/240", "range \(range)")
            check(bytes == content.subdata(in: start..<(end + 1)), "cached \(range)")
        }
        check(await origin.calls.count == 3, "no second file open for first bytes or end index")
        let eof = try await get(local, "240-")
        check(eof.1 == 416 && eof.2 == "bytes */240", "end of file is not an expired route")
        for index in 0..<260 {
            _ = try gateway.register(upstream: URL(string: "https://origin.example/item/\(index)")!)
        }
        check(try await get(local, "0-5").1 == 206, "a large source list cannot evict active playback")
        gateway.invalidateCommunity()
        let full = try await get(local, nil)
        check(full.1 == 200 && full.0 == content, "exact file with no gaps or duplicate bytes")
        let continuation = await origin.calls.last!
        check(continuation.url == target && continuation.headers["Range"] == "bytes=64-223"
              && continuation.headers["If-Range"] == tag, "continue only missing bytes with the same validator")
        let span = try await get(local, "60-71")
        check(span.0 == content.subdata(in: 60..<72), "overlapping range")
        await origin.busy(true)
        _ = try? await get(local, "88-99")
        await origin.busy(false)
        check(try await get(local, "0-8").0 == content.prefix(9), "a busy origin does not retire proven bytes")
        check(try await get(local, "88-99").0 == content[88...99], "a transient failure allows a fresh seek")
        await origin.replace()
        do {
            let changed = try await get(local, "88-99")
            check(changed.1 >= 400, "changed bytes delivered")
        } catch { check(true, "truncated changed response") }
        let hits = await origin.calls.count
        check(try await get(local, "0-8").1 >= 400, "a changed file invalidates the cached prefix")
        check(try await get(local, "-12").1 >= 400, "a changed file invalidates the cached tail")
        _ = try? await get(local, "90-109")
        check(await origin.calls.count == hits, "a rejected file never reopens on a later seek")
        let stale = try? video.mount(on: gateway, current: { true })
        check(stale == nil, "a rejected opening cannot be mounted on a fresh route")
        if let stale { gateway.retireBufferedFile(stale) }
        await origin.revoke()
        let after = try await get(local, "0-8")
        check(after.1 >= 400, "old viewer cannot reuse even a local hit")
        gateway.retireBufferedFile(local)
        let retired = try await get(local, "0-8")
        check(retired.1 == 404, "explicit removal")
        try await edgeCases()
        try await directMovies()
        try await competingReads()
        try await episodeExpiry()
        try await episodeLocations()
        try await anotherVerifiedFileBeforeCredits()
        try await automaticRetryAfterConflict()
        try await pauseAfterBuffering()
        try await sessions()
        try await socketDeadlines()
        if failures > 0 { exit(1) }
        print("Next video buffer passed \(checks) checks")
    }
}

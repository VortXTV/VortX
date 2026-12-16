import Foundation

#if TORBOX_USENET_BASELINE
// Reproduce the pre-fix coordinator admission condition for the baseline run. It ignored an already
// acknowledged job and treated a stale negative cache snapshot as terminal for this source.
enum TorBoxUsenetCacheGate {
    static func permitsResolve(nzbURL: String, confirmedUsenetURLs: Set<String>?,
                               hasAcknowledgedJob _: Bool) -> Bool {
        confirmedUsenetURLs?.contains(nzbURL) ?? true
    }
}
#endif

// Actual TorBox resolver, request builder, selector and public-URL policy; URLProtocol intercepts every
// API request. The inert gateway never starts the app, contacts a provider, or downloads media.
enum CommunityStreamGateway {
    static let shared = Gateway()
    actor Gateway {
        func registerNativeDebrid(upstream: URL) throws -> URL { upstream }
    }
}
enum VXProbe {
    static let enabled = true
    static func log(_ category: StaticString, _ text: @autoclosure () -> String) {
        ProbeLines.shared.append(text())
    }
}
final class ProbeLines: @unchecked Sendable {
    static let shared = ProbeLines()
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    func snapshot() -> [String] { lock.withLock { lines } }
}
final class TorBoxFixture: @unchecked Sendable {
    static let shared = TorBoxFixture()
    let lock = NSLock()
    struct Video: Sendable {
        let id: Int
        let name: String
        let size: Int
        var shortName: String? = nil
    }
    struct State {
        var requests: [URLRequest] = []
        var creates = 0
        var polls = 0
        var readyAt = Int.max
        var hash = "fixture-hash"
        var existing = false
        var omitCreatedID = false
        var lookupStatus = 200
        var jobState: String? = nil
        var videos: [Video] = [
            .init(id: 7, name: "Show.S02E33.mkv", size: 3000),
            .init(id: 9, name: "Show.S02E34.mkv", size: 2000)
        ]
        var expectedFileID: Int? = 9
        var onLookup: (@Sendable () -> Void)? = nil
        var onRequestDL: (@Sendable () -> Void)? = nil
        /// The create reply: a refused create answers success=false, a failed one a non-2xx status.
        var createStatus = 200
        var createSuccess = true
        /// What a pending job reports: TorBox sends progress from 0 to 1 and the ETA in seconds.
        var pendingProgress: Any? = nil
        var pendingETA: Any? = nil
        /// Job looks (by count) that answer `blipStatus` instead of the job, like a brief TorBox or network blip.
        /// A status of 0 drops the connection instead.
        var blipPolls: Set<Int> = []
        var blipStatus = 503
    }
    private var state = State()
    func reset(_ value: State = .init()) { lock.withLock { state = value } }
    func snapshot() -> State { lock.withLock { state } }
    func ready() { lock.withLock { state.readyAt = 0 } }
    /// The connection is back: no more blips, and the job is ready.
    func reconnectReady() { lock.withLock { state.blipPolls = []; state.readyAt = 0 } }
    func setStatus(_ status: Int) { lock.withLock { state.lookupStatus = status } }
    func response(_ request: URLRequest) -> (Int, Data) {
        lock.withLock {
            state.requests.append(request)
            let url = request.url!
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let body: [String: Any]
            switch url.lastPathComponent {
            case "createusenetdownload":
                if state.createStatus != 200 { return (state.createStatus, Data("{}".utf8)) }
                guard state.createSuccess else {
                    body = ["success": false, "error": "fixture refusal", "data": NSNull()]
                    break
                }
                state.creates += 1
                body = ["success": true, "data": state.omitCreatedID ? [:] : ["usenetdownload_id": "42"]]
            case "mylist":
                state.onLookup?()
                if state.lookupStatus != 200 { return (state.lookupStatus, Data("{}".utf8)) }
                if query.contains(where: { $0.name == "id" }) || state.creates > 0 {
                    state.polls += 1
                    if state.blipPolls.contains(state.polls) { return (state.blipStatus, Data("{}".utf8)) }
                }
                let ready = state.polls >= state.readyAt
                var item: [String: Any] = [
                    "id": 42, "hash": state.hash, "download_finished": ready,
                    "download_present": ready, "download_state": state.jobState ?? (ready ? "completed" : "downloading"),
                    "files": ready ? state.videos.map { video -> [String: Any] in
                        var file: [String: Any] = ["id": video.id, "name": video.name, "size": video.size]
                        if let shortName = video.shortName { file["short_name"] = shortName }
                        return file
                    } : []
                ]
                item["progress"] = ready ? 1 : (state.pendingProgress ?? NSNull())
                item["eta"] = ready ? 0 : (state.pendingETA ?? NSNull())
                if query.contains(where: { $0.name == "id" }) {
                    precondition(query.first(where: { $0.name == "id" })?.value == "42")
                    body = ["success": true, "data": item]
                } else {
                    body = ["success": true, "data": state.existing || state.creates > 0 ? [item] : []]
                }
            case "requestdl":
                state.onRequestDL?()
                precondition(query.first(where: { $0.name == "usenet_id" })?.value == "42")
                if let expected = state.expectedFileID {
                    precondition(query.first(where: { $0.name == "file_id" })?.value == String(expected),
                                 "must preserve semantic episode choice")
                }
                body = ["success": true, "data": "https://1.1.1.1/fixture-video.mkv"]
            default: preconditionFailure("Unexpected API request \(url.path)")
            }
            return (200, try! JSONSerialization.data(withJSONObject: body))
        }
    }
}
#if !TORBOX_USENET_BASELINE && !TORBOX_USENET_SELECTOR_BASELINE
/// Every update one wait published, in order.
final class WaitUpdates: @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [TorBoxUsenetWait.Update] = []
    func append(_ update: TorBoxUsenetWait.Update) { lock.withLock { updates.append(update) } }
    func snapshot() -> [TorBoxUsenetWait.Update] { lock.withLock { updates } }
}
#endif
final class FixtureOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var current = true
    func retire() { lock.withLock { current = false } }
    func isCurrent() -> Bool { lock.withLock { current } }
}
final class FixtureAuthority: @unchecked Sendable {
    struct Capture: Equatable, Sendable { let key: String; let revision: UInt64 }
    private let lock = NSLock()
    private var current = Capture(key: "fixture-key-a", revision: 1)
    func capture() -> Capture { lock.withLock { current } }
    func rotate(key: String) { lock.withLock { current = Capture(key: key, revision: current.revision &+ 1) } }
    func matches(_ capture: Capture) -> Bool { lock.withLock { current == capture } }
}
final class TorBoxFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, data) = TorBoxFixture.shared.response(request)
        // Status 0 stands for a dropped connection: no reply at all.
        if status == 0 { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main private enum TorBoxUsenetRecoveryTests {
    static let nzb = "https://fixture.invalid/selected.nzb?apikey=secret-fixture"
    static let fixture = TorBoxFixture.shared
    static func resolve(_ resolver: TorBoxUsenetResolver) async throws -> URL {
        try await resolver.resolve(nzbUrl: nzb, knownHash: "fixture-hash", fileMustInclude: nil,
                                   fileIdx: 0, episode: .init(season: 2, episode: 34))
    }
    static func selectorCase(_ label: String, selector: String?, selected: Int?,
                             videos: [TorBoxFixture.Video], session: URLSession,
                             invalid: Bool = false, episode: DebridEpisode? = nil) async throws {
        fixture.reset(.init(readyAt: 0, existing: true, videos: videos, expectedFileID: nil))
        let resolver = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        var noMatch = false
        do {
            _ = try await resolver.resolve(nzbUrl: nzb, knownHash: "fixture-hash",
                                           fileMustInclude: selector, fileIdx: 0, episode: episode)
        } catch {
            guard error as? DebridError == .noMatchingFile else { throw error }
            noMatch = true
        }
        let state = fixture.snapshot()
        let downloads = state.requests.filter { $0.url?.lastPathComponent == "requestdl" }
        let picked = downloads.first.flatMap { request in
            URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "file_id" })?.value
        }
        let correct = selected.map { !noMatch && downloads.count == 1 && picked == String($0) }
            ?? (noMatch && downloads.isEmpty)
        guard correct, state.creates == 0, !invalid || state.requests.isEmpty else {
            print("FAIL file selector: \(label), expected=\(selected.map(String.init) ?? "no match"), actual=\(picked ?? "none")")
            exit(1)
        }
        print("PASS file selector: \(label)")
    }

    static func selectorCases(session: URLSession) async throws {
        let videos: [TorBoxFixture.Video] = [
            .init(id: 7, name: "Movie.mkv", size: 3000),
            .init(id: 9, name: "Special.mkv", size: 2000)
        ]
        try await selectorCase("an unselected movie with multiple cuts cannot use size or raw NZB index",
                               selector: nil, selected: nil, videos: [
                                .init(id: 7, name: "Film.mkv", size: 2000),
                                .init(id: 9, name: "Film.Directors.Cut.mkv", size: 3000)
                               ], session: session)
        try await selectorCase("a lone movie remains selectable when a smaller sample is present",
                               selector: nil, selected: 7, videos: [
                                .init(id: 7, name: "Film.mkv", size: 2000),
                                .init(id: 9, name: "Film.Sample.mkv", size: 500)
                               ], session: session)
        try await selectorCase("an unselected movie cannot presume that another video is an extra", selector: nil,
                               selected: nil, videos: videos, session: session)
        try await selectorCase("slash-delimited i chooses Special rather than larger Movie",
                               selector: "/special/i", selected: 9, videos: videos, session: session)
        try await selectorCase("bare selector is case-sensitive", selector: "^Special\\.mkv$",
                               selected: 9, videos: videos, session: session)
        try await selectorCase("bare nonmatching case cannot borrow unrelated Movie", selector: "^special\\.mkv$",
                               selected: nil, videos: videos, session: session)
        try await selectorCase("slash-delimited no-flags selector", selector: "/^Special\\.mkv$/",
                               selected: 9, videos: videos, session: session)
        try await selectorCase("escaped slash matches provider path", selector: "/Folder\\/Special\\.mkv/",
                               selected: 9, videos: [
                                .init(id: 7, name: "Movie.mkv", size: 3000),
                                .init(id: 9, name: "Folder/Special.mkv", size: 2000, shortName: "Special.mkv")
                               ], session: session)
        try await selectorCase("m anchors match a line", selector: "/^Special\\.mkv$/m",
                               selected: 9, videos: [
                                .init(id: 7, name: "Movie.mkv", size: 3000),
                                .init(id: 9, name: "Title\nSpecial.mkv", size: 2000)
                               ], session: session)
        try await selectorCase("s dot matches newline", selector: "/^Title.Special\\.mkv$/s",
                               selected: 9, videos: [
                                .init(id: 7, name: "Movie.mkv", size: 3000),
                                .init(id: 9, name: "Title\nSpecial.mkv", size: 2000)
                               ], session: session)
        try await selectorCase("all supported flags", selector: "/^special\\.mkv$/ims",
                               selected: 9, videos: videos, session: session)
        try await selectorCase("valid selector without matching file never falls through", selector: "/Missing/i",
                               selected: nil, videos: videos, session: session)
        for (label, selector) in [
            ("invalid flag", "/Special/g"), ("duplicate flag", "/Special/ii"),
            ("empty pattern", "//i"), ("missing delimiter", "/Special"),
            ("invalid regex", "/[/i"), ("empty supplied selector", ""),
            ("overlong supplied selector", String(repeating: "x", count: 513))
        ] {
            try await selectorCase(label, selector: selector, selected: nil, videos: videos,
                                   session: session, invalid: true)
        }
        try await selectorCase("selector precedes semantic episode without provider-array fileIdx",
                               selector: "/S02E34/i", selected: 9, videos: [
                                .init(id: 7, name: "Show.S02E33.mkv", size: 3000),
                                .init(id: 9, name: "Show.S02E34.mkv", size: 2000)
                               ], session: session, episode: .init(season: 2, episode: 34))
        try await conflictingEpisodeCase(session: session)
        for name in ["Show.S02E34E35.mkv", "Show.S02E34-35.mkv", "Show.S02E34 and E35.mkv",
                     "Show.2x34x35.mkv", "Show.S02E34.S02E34.mkv", "Show.S02E34000.mkv",
                     "Show.Season 2 Episode 33.mkv"] {
            // Strict catalogue numbers miss, so the add-on's unique pick is its own episode mapping
            // (the Stremio `fileMustInclude` contract an anime pack relies on).
            try await selectorCase("unique add-on selector is trusted when catalogue numbers disagree: \(name)",
                                   selector: "/Show/i", selected: 9,
                                   videos: [.init(id: 9, name: name, size: 2000)], session: session,
                                   episode: .init(season: 2, episode: 34))
        }
        try await selectorCase("explicit selector admits unique opaque anime filename",
                               selector: "/Naruto - 034/i", selected: 9,
                               videos: [.init(id: 9, name: "Naruto - 034.mkv", size: 2000)],
                               session: session, episode: .init(season: 2, episode: 34))
        try await selectorCase("short_name alone satisfies explicit anchored selector",
                               selector: "/^Special\\.mkv$/", selected: 9,
                               videos: [.init(id: 9, name: "Folder/Special.mkv", size: 2000,
                                              shortName: "Special.mkv")], session: session)
        try await selectorCase("same episode folder plus basename is not a combined episode",
                               selector: "/S02E34/i", selected: 9,
                               videos: [.init(id: 9, name: "Show.S02E34/Show.S02E34.mkv", size: 2000,
                                              shortName: "Show.S02E34.mkv")], session: session,
                               episode: .init(season: 2, episode: 34))
        try await selectorCase("pack folder cannot override authoritative episode basename",
                               selector: "/Show/i", selected: 9,
                               videos: [.init(id: 9, name: "Show.S02E01-E40/Show.S02E34.mkv", size: 2000,
                                              shortName: "Show.S02E34.mkv")], session: session,
                               episode: .init(season: 2, episode: 34))
        try await selectorCase("unique add-on selector is trusted over a disagreeing basename",
                               selector: "/Show/i", selected: 9,
                               videos: [.init(id: 9, name: "Show.S02E34/Show.S02E33.mkv", size: 2000,
                                              shortName: "Show.S02E33.mkv")], session: session,
                               episode: .init(season: 2, episode: 34))
        try await selectorCase("unique add-on selector is trusted over contradictory provider basenames",
                               selector: "/Show/i", selected: 9,
                               videos: [.init(id: 9, name: "Show.S02E34.mkv", size: 2000,
                                              shortName: "Show.S02E33.mkv")], session: session,
                               episode: .init(season: 2, episode: 34))
        try await pendingSelectorCase(session: session)
    }

    static func conflictingEpisodeCase(session: URLSession) async throws {
        // An anime pack numbers episodes differently from the catalogue: the add-on maps catalogue
        // S02E34 to the file it names, and that unique pick is followed once strict numbers miss.
        try await selectorCase("unique add-on selector supplies its own episode mapping",
                               selector: "/S02E33/i", selected: 7, videos: [
                                .init(id: 7, name: "Show.S02E33.mkv", size: 3000),
                                .init(id: 9, name: "Show.S02E34.mkv", size: 2000)
                               ], session: session, episode: .init(season: 2, episode: 34))
        try await selectorCase("broad add-on selector naming several videos stays fail-closed",
                               selector: "/Show/i", selected: nil, videos: [
                                .init(id: 7, name: "Show.S02E33.mkv", size: 3000),
                                .init(id: 9, name: "Show.S02E35.mkv", size: 2000)
                               ], session: session, episode: .init(season: 2, episode: 34))
        let target = DebridEpisode(season: 2, episode: 34)
        try await selectorCase("folder only is not episode evidence", selector: nil, selected: nil,
                               videos: [.init(id: 9, name: "Show.S02E34/opaque.mkv", size: 2000)],
                               session: session, episode: target)
        try await selectorCase("a parent-only regex cannot identify an opaque member", selector: "/S02E34/i", selected: nil,
                               videos: [.init(id: 9, name: "Show.S02E34/opaque.mkv", size: 2000)],
                               session: session, episode: target)
        try await selectorCase("a selector spanning the actual member preserves an explicit remap",
                               selector: "/^Show.S02E34\\/opaque.mkv$/", selected: 9,
                               videos: [.init(id: 9, name: "Show.S02E34/opaque.mkv", size: 2000)],
                               session: session, episode: target)
        try await selectorCase("removing a sample cannot manufacture a unique wrong-episode remap", selector: "/Show/i",
                               selected: nil, videos: [.init(id: 7, name: "Show.S02E34.sample.mkv", size: 3000),
                                                       .init(id: 9, name: "Show.S02E33.mkv", size: 2000)],
                               session: session, episode: target)
        try await selectorCase("unique selector cannot promote a sample", selector: "/Show/i", selected: nil,
                               videos: [.init(id: 9, name: "Show.S02E34.SampleClip.mkv", size: 2000)],
                               session: session, episode: target)
        for name in ["Show.S02E34Sample.mkv", "Show.S02E34.1080pSample.mkv", "Show.S02E34.4KSample.mkv",
                     "Show.S02E34.Sample4K.mkv", "Show.S02E34.SampleClip01.mkv"] {
            try await selectorCase("a unique remap cannot select \(name)", selector: "/Show/i", selected: nil,
                                   videos: [.init(id: 9, name: name, size: 2000)], session: session, episode: target)
        }
        try await selectorCase("select a complete episode alongside a sample", selector: nil, selected: 9,
                               videos: [.init(id: 7, name: "Show.S02E34.sample720p.mkv", size: 3000),
                                        .init(id: 9, name: "Sample Pack/Show.S02E34.mkv", size: 2000)],
                               session: session, episode: target)
        try await selectorCase("overlong unrelated path vetoes even an explicit selection", selector: "/Show/i", selected: nil,
                               videos: [.init(id: 7, name: String(repeating: "a", count: 4097), size: 100),
                                        .init(id: 9, name: "Show.S02E34.mkv", size: 2000)],
                               session: session, episode: target)
    }

    static func pendingSelectorCase(session: URLSession) async throws {
        fixture.reset()
        let resolver = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session,
                                           pollInterval: .zero, pollAttempts: 3)
        do { _ = try await resolve(resolver); preconditionFailure("fixture must remain pending") }
        catch { precondition(error as? DebridError == .notReady) }
        let requestsBefore = fixture.snapshot().requests.count
        let waitingBefore = await resolver.isWaiting(nzbURL: nzb, knownHash: "fixture-hash")
        precondition(waitingBefore && fixture.snapshot().creates == 1)
        do {
            _ = try await resolver.resolve(nzbUrl: nzb, knownHash: "fixture-hash", fileMustInclude: "/Special/g",
                                           fileIdx: 0, episode: .init(season: 2, episode: 34))
            preconditionFailure("invalid local selector must fail")
        } catch {
            guard error as? DebridError == .noMatchingFile else {
                print("FAIL invalid local selector must reject before polling pending job: \(error)")
                exit(1)
            }
        }
        let waitingAfter = await resolver.isWaiting(nzbURL: nzb, knownHash: "fixture-hash")
        let acknowledged = await resolver.hasJob(nzbURL: nzb, knownHash: "fixture-hash")
        guard waitingAfter && acknowledged && fixture.snapshot().requests.count == requestsBefore else {
            print("FAIL invalid local selector retired or polled an existing pending job")
            exit(1)
        }
        fixture.ready()
        _ = try await resolve(resolver)
        precondition(fixture.snapshot().creates == 1)
        print("PASS invalid local selector preserves pending job and same-ID Retry")
    }

    #if !TORBOX_USENET_BASELINE && !TORBOX_USENET_SELECTOR_BASELINE
    static func require(_ condition: Bool, _ label: String) {
        guard condition else { print("FAIL \(label)"); exit(1) }
    }

    static func makeWait(_ updates: WaitUpdates, token: TorBoxUsenetWaitToken = TorBoxUsenetWaitToken(),
                         limit: Duration = .seconds(60), pause: Duration = .zero,
                         offlineGrace: Duration = .seconds(60)) -> TorBoxUsenetWait {
        TorBoxUsenetWait(token: token, limit: limit,
                         schedule: .init(early: pause, earlyCount: 10, later: pause, offlineGrace: offlineGrace),
                         onUpdate: { updates.append($0) })
    }

    static func waitResolve(_ resolver: TorBoxUsenetResolver, _ wait: TorBoxUsenetWait) async throws -> URL {
        try await resolver.resolve(nzbUrl: nzb, knownHash: "fixture-hash", fileMustInclude: nil,
                                   fileIdx: 0, episode: .init(season: 2, episode: 34), wait: wait)
    }

    static func replayGuards(session: URLSession) async {
        var failures = 0
        func verify(_ ok: Bool, _ label: String) {
            if !ok { failures += 1 }
            print(ok ? "PASS" : "FAIL", label)
        }
        let api = DebridHTTPSession.make()
        defer { api.invalidateAndCancel() }
        let delegate = api.delegate as! DebridRedirectPolicyDelegate
        let source = URL(string: "https://8.8.8.8/fixture")!
        for method in ["GET", "POST"] {
            var initial = URLRequest(url: source)
            initial.httpMethod = method
            let task = api.dataTask(with: initial) // Never resumed. Invoke the actual delegate directly.
            for status in [302, 307, 308] {
                var proposed = URLRequest(url: URL(string: "https://1.1.1.1/replay")!)
                proposed.httpMethod = method
                let response = HTTPURLResponse(url: source, statusCode: status, httpVersion: nil, headerFields: nil)!
                var rejected = false
                delegate.urlSession(api, task: task, willPerformHTTPRedirection: response, newRequest: proposed) {
                    rejected = $0 == nil
                }
                verify(rejected, "API rejects \(status) replay of \(method)")
            }
        }
        let stop = TorBoxUsenetWaitToken()
        fixture.reset(.init(readyAt: 0, onLookup: { stop.stop() }))
        let interrupted = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        let stopped = try? await waitResolve(interrupted, makeWait(WaitUpdates(), token: stop))
        verify(stopped == nil && fixture.snapshot().creates == 0, "Stop during lookup prevents create")
        let lateStop = TorBoxUsenetWaitToken()
        fixture.reset(.init(readyAt: 0, existing: true, onRequestDL: { lateStop.stop() }))
        let late = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        let updates = WaitUpdates()
        let rejected = try? await waitResolve(late, makeWait(updates, token: lateStop))
        verify(rejected == nil && !updates.snapshot().contains(.ready), "Stop before link return suppresses ready")
        for (label, input) in [
            ("contradictory hash", TorBoxFixture.State(readyAt: 0, hash: "other")),
            ("nonvideo", TorBoxFixture.State(readyAt: 0, videos: [.init(id: 9, name: "note.txt", size: 40)])),
            ("duplicate file ID", TorBoxFixture.State(readyAt: 0, videos: [
                .init(id: 9, name: "Show.S02E33.mkv", size: 901), .init(id: 9, name: "Show.S02E34.mkv", size: 902)]))
        ] {
            fixture.reset(input)
            let resolver = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
            let result = try? await resolve(resolver)
            verify(result == nil && !fixture.snapshot().requests.contains(where: { $0.url?.lastPathComponent == "requestdl" }),
                   "Usenet rejects " + label)
        }
        if failures > 0 { exit(1) }
    }

    static func progressCases() {
        typealias P = TorBoxUsenetProgress
        let downloading = P.observe(state: "Downloading", progress: 0.256, eta: 125, ready: false)
        require(downloading.stage == .downloading && downloading.percent == 25 && downloading.secondsRemaining == 125,
                "progress reads TorBox's state, 0 to 1 progress and ETA seconds")
        for state in ["queued", "fetching", "paused"] {
            require(P.observe(state: state, progress: nil, eta: nil, ready: false).stage == .queued,
                    "\(state) is shown as waiting for TorBox")
        }
        for state in ["verifying", "repairing", "extracting", "processing"] {
            require(P.observe(state: state, progress: 1, eta: nil, ready: false).stage == .finishing,
                    "\(state) is shown as finishing")
        }
        require(P.observe(state: "completed", progress: 1, eta: nil, ready: false).stage == .finishing,
                "a completed job still listing its files is finishing, not ready")
        let ready = P.observe(state: "cached", progress: 0.2, eta: 40, ready: true)
        require(ready.stage == .ready && ready.percent == 100 && ready.secondsRemaining == nil,
                "a ready job is complete with nothing left to wait for")
        for state in ["failed", "failed (encrypted)", "failed (uploading)", "missing", "reported missing", "error", "cancelled"] {
            require(P.observe(state: state, progress: 0.5, eta: 30, ready: false).stage == .failed
                    && P.isTerminalFailure(state), "\(state) ends the wait")
        }
        require(!P.isTerminalFailure("downloading") && !P.isTerminalFailure(nil), "live states keep the wait going")
        require(P.observe(state: "downloading", progress: 1.7, eta: nil, ready: false).percent == 100
                && P.observe(state: "downloading", progress: -0.2, eta: nil, ready: false).percent == 0
                && P.observe(state: "downloading", progress: .nan, eta: nil, ready: false).fraction == nil,
                "progress outside 0 to 1 is clamped and a non-number is dropped")
        require(P.observe(state: "downloading", progress: 0.1, eta: 0, ready: false).secondsRemaining == nil
                && P.observe(state: "downloading", progress: 0.1, eta: -4, ready: false).secondsRemaining == nil
                && P.observe(state: "downloading", progress: 0.1, eta: 9_000_000, ready: false).secondsRemaining == nil,
                "an unknown or unusable ETA is left out")
        require(P.observe(state: "something new", progress: 0.3, eta: nil, ready: false).stage == .downloading
                && P.observe(state: nil, progress: nil, eta: nil, ready: false).stage == .queued,
                "an unknown live state is shown as downloading once it moves, else waiting")
        print("PASS progress reads state, percent and ETA and classifies every TorBox state")
    }

    @MainActor static func boardCases() async {
        let board = TorBoxUsenetWaitBoard()
        let a = "owner-a", b = "owner-b"
        let key = TorBoxUsenetWait.key(nzbURL: nzb, knownHash: "Fixture-Hash")
        require(key == "fixture-hash" && TorBoxUsenetWait.key(nzbURL: nzb, knownHash: nil)
                == TorBoxUsenetResolver.identifier(forNzbURL: nzb), "the board keys a release like the job ledger")
        let first = board.begin(key, owner: a)
        let progress = TorBoxUsenetProgress.observe(state: "downloading", progress: 0.4, eta: 60, ready: false)
        first.onUpdate(.progress(progress))
        for _ in 0..<200 where board.status(key, owner: a) != .waiting(progress) { await Task.yield() }
        require(board.status(key, owner: a) == .waiting(progress) && board.isWaiting(key, owner: a),
                "the board shows live progress")
        first.onUpdate(.ready)
        for _ in 0..<200 where board.status(key, owner: a) != .ready { await Task.yield() }
        require(board.status(key, owner: a) == .ready && !board.isWaiting(key, owner: a), "the board offers to play when ready")
        // A late progress line from the same wait never takes the offer away.
        board.apply(.progress(progress), key: key, token: first.token, sequence: 1)
        require(board.status(key, owner: a) == .ready, "an out-of-order progress update cannot replace ready")
        // Back after the job is ready, or a late end, keeps the offer to play.
        board.stop(key, owner: a)
        require(board.status(key, owner: a) == .ready, "Back after ready keeps the offer to play")
        board.apply(.ended, key: key, token: first.token, sequence: 50)
        first.onUpdate(.ended)
        for _ in 0..<200 { await Task.yield() }
        require(board.status(key, owner: a) == .ready, "an ended wait keeps its final status")

        let second = board.begin(key, owner: a)
        require(first.token.isStopped && !second.token.isStopped, "a new wait for the same release replaces the old one")
        board.apply(.failed, key: key, token: first.token, sequence: 99)
        require(board.status(key, owner: a) == .waiting(nil), "a replaced wait cannot publish")
        board.stop(key, owner: a)
        require(second.token.isStopped && board.status(key, owner: a) == .stopped, "Back stops waiting and says so")
        board.apply(.ready, key: key, token: second.token, sequence: 5)
        require(board.status(key, owner: a) == .stopped, "a stopped wait cannot publish")

        // Still preparing and failed are final too: a later Back never replaces them.
        for (label, final, shown) in [("still preparing", TorBoxUsenetWait.Update.stillPreparing(progress),
                                       TorBoxUsenetWaitBoard.Status.stillPreparing(progress)),
                                      ("failed", .failed, .failed)] {
            let wait = board.begin(key, owner: a)
            board.apply(final, key: key, token: wait.token, sequence: 1)
            board.stop(key, owner: a)
            require(board.status(key, owner: a) == shown, "Back after \(label) keeps it")
        }
        // A wait that ends with no word from TorBox is forgotten, not left spinning.
        let ending = board.begin(key, owner: a)
        board.apply(.progress(progress), key: key, token: ending.token, sequence: 1)
        board.apply(.ended, key: key, token: ending.token, sequence: 2)
        require(board.status(key, owner: a) == nil && !board.isWaiting(key, owner: a),
                "a wait that ends without a TorBox verdict is forgotten")

        // Another account never sees, stops or keeps this account's waits.
        let mine = board.begin(key, owner: a)
        require(board.status(key, owner: b) == nil && !board.isWaiting(key, owner: b),
                "another account never sees this account's wait")
        board.stop(key, owner: b)
        board.clear(key, owner: b)
        require(!mine.token.isStopped && board.isWaiting(key, owner: a), "another account cannot stop this account's wait")
        let theirs = board.begin("other-release", owner: b)
        require(mine.token.isStopped && board.status(key, owner: a) == nil && board.isWaiting("other-release", owner: b),
                "a wait under a new account forgets the earlier account's waits")
        board.clearAll()
        require(theirs.token.isStopped && board.status("other-release", owner: b) == nil,
                "a sign-out or key change forgets every wait")
        _ = board.begin(key, owner: a)
        board.clear(key, owner: a)
        require(board.status(key, owner: a) == nil && !board.isWaiting(key, owner: a), "clearing forgets the release")
        print("PASS the wait board keeps final statuses, forgets ended waits and never shows one account's wait to another")
    }

    static func waitCases(session: URLSession) async throws {
        progressCases()
        await boardCases()

        // An uncached NZB keeps waiting past the old bounded poll, publishing progress, then plays.
        fixture.reset(.init(readyAt: 15, pendingProgress: 0.25, pendingETA: 120))
        let waiting = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        let updates = WaitUpdates()
        let url = try await waitResolve(waiting, makeWait(updates))
        let waited = fixture.snapshot()
        let seen = updates.snapshot()
        let readyEvents = seen.filter { $0 == .ready }.count
        let firstProgress: TorBoxUsenetProgress? = seen.lazy.compactMap { if case .progress(let p) = $0 { return p } else { return nil } }.first
        require(url.path == "/fixture-video.mkv" && waited.polls == 15 && waited.creates == 1,
                "a wait outlasts the bounded poll and plays the same job")
        require(firstProgress?.stage == .downloading && firstProgress?.percent == 25 && firstProgress?.secondsRemaining == 120,
                "the wait publishes TorBox's state, percent and ETA")
        require(readyEvents == 1 && seen.last == .ready, "the ready callback runs once, after the link is ready")
        require(seen.contains { if case .progress(let p) = $0 { return p.stage == .ready } else { return false } },
                "the last progress shows the job ready")
        print("PASS the wait reads progress past the old 30 second poll and calls ready once")

        // TorBox may send numbers as text or decimals; a progress line never breaks the job read.
        fixture.reset(.init(readyAt: 2, pendingProgress: "0.5", pendingETA: 12.6))
        let lenient = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        let lenientUpdates = WaitUpdates()
        _ = try await waitResolve(lenient, makeWait(lenientUpdates))
        let lenientProgress: TorBoxUsenetProgress? = lenientUpdates.snapshot().lazy.compactMap { if case .progress(let p) = $0 { return p } else { return nil } }.first
        require(lenientProgress?.percent == 50 && lenientProgress?.secondsRemaining == 13,
                "text and decimal numbers are read, not rejected")
        print("PASS text and decimal progress values are read without failing the job")

        // Back stops waiting at once and keeps the TorBox job, so a later play continues it.
        fixture.reset(.init(pendingProgress: 0.1))
        let stopping = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        let token = TorBoxUsenetWaitToken()
        let stopUpdates = WaitUpdates()
        let stopTask = Task { try await waitResolve(stopping, makeWait(stopUpdates, token: token, pause: .seconds(30))) }
        while fixture.snapshot().polls == 0 { try await Task.sleep(for: .milliseconds(1)) }
        let clock = ContinuousClock()
        let stoppedAt = clock.now
        token.stop()
        var stoppedAsCancellation = false
        do { _ = try await stopTask.value } catch is CancellationError { stoppedAsCancellation = true } catch {}
        let stopElapsed = clock.now - stoppedAt
        let stoppedWaiting = await stopping.isWaiting(nzbURL: nzb, knownHash: "fixture-hash")
        let stoppedHasJob = await stopping.hasJob(nzbURL: nzb, knownHash: "fixture-hash")
        require(stoppedAsCancellation && stopElapsed < .seconds(5), "Back ends the wait at once")
        require(fixture.snapshot().polls == 1 && fixture.snapshot().creates == 1,
                "Back sends no further request and never cancels the TorBox job")
        require(stoppedWaiting && stoppedHasJob, "Back keeps the job for the next play")
        require(!stopUpdates.snapshot().contains(.ready), "a stopped wait never offers to play")
        fixture.ready()
        _ = try await resolve(stopping)
        require(fixture.snapshot().creates == 1, "the next play continues the same TorBox job")
        let early = TorBoxUsenetWaitToken()
        early.stop()
        fixture.reset()
        do { _ = try await waitResolve(stopping, makeWait(WaitUpdates(), token: early)); require(false, "a stopped wait must not start") }
        catch is CancellationError {}
        require(fixture.snapshot().requests.isEmpty, "a wait stopped before it starts sends nothing")
        print("PASS Back stops waiting at once and keeps the TorBox job for the next play")

        // The wait limit ends the wait, says TorBox is still preparing, and keeps the job.
        fixture.reset(.init(pendingProgress: 0.5))
        let limited = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        let limitUpdates = WaitUpdates()
        let limitStarted = clock.now
        do {
            _ = try await waitResolve(limited, makeWait(limitUpdates, limit: .milliseconds(60), pause: .milliseconds(5)))
            require(false, "a job that never finishes must not play")
        } catch { require(error as? DebridError == .notReady, "the limit ends as still preparing") }
        let limitedWaiting = await limited.isWaiting(nzbURL: nzb, knownHash: "fixture-hash")
        let lastLimit = limitUpdates.snapshot().last
        require(clock.now - limitStarted < .seconds(5) && fixture.snapshot().creates == 1 && limitedWaiting,
                "the limit stops polling and keeps the job")
        if case .stillPreparing(let last) = lastLimit {
            require(last?.percent == 50, "the limit reports the last progress")
        } else { require(false, "the limit reports still preparing") }
        require(TorBoxUsenetWait.standardLimit == .seconds(600), "the owner's wait is ten minutes")
        print("PASS the wait limit says still preparing and keeps the job")

        // Every TorBox failure state ends the wait at once, with or without a viewer waiting.
        for state in ["failed (encrypted)", "missing", "reported missing"] {
            fixture.reset(.init(jobState: state))
            let failing = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
            let failUpdates = WaitUpdates()
            do { _ = try await waitResolve(failing, makeWait(failUpdates)); require(false, "\(state) must not play") }
            catch { require(error as? DebridError == .providerError("TorBox Usenet job failed"), "\(state) is a failed job") }
            let retired = await failing.hasJob(nzbURL: nzb, knownHash: "fixture-hash")
            require(!retired && fixture.snapshot().polls == 1 && failUpdates.snapshot().last == .failed,
                    "\(state) ends the wait after one look and retires the job")
            fixture.reset(.init(jobState: state))
            let bounded = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
            do { _ = try await resolve(bounded); require(false, "\(state) must not play") }
            catch { require(error as? DebridError == .providerError("TorBox Usenet job failed") && fixture.snapshot().polls == 1,
                            "\(state) ends an unattended poll too") }
        }
        print("PASS failed, missing and other TorBox failure states end the wait at once")

        // A ten-minute wait rides out a spell offline or a busy TorBox, however many looks fail in it, and never a
        // refused key.
        for (label, status) in [("a dropped connection", 0), ("a busy TorBox", 503)] {
            fixture.reset(.init(readyAt: 7, blipPolls: [2, 3, 4, 5], blipStatus: status))
            let blipped = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
            let blipUpdates = WaitUpdates()
            do {
                _ = try await waitResolve(blipped, makeWait(blipUpdates))
                require(fixture.snapshot().creates == 1 && blipUpdates.snapshot().last == .ready,
                        "four failed looks in a row from \(label) do not end a wait")
            } catch { require(false, "four failed looks in a row from \(label) do not end a wait") }
        }
        // A long spell offline ends as still preparing: TorBox keeps the job, and nothing says TorBox failed.
        fixture.reset(.init(pendingProgress: 0.3, blipPolls: Set(2...400), blipStatus: 0))
        let outage = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        let outageUpdates = WaitUpdates()
        do {
            _ = try await waitResolve(outage, makeWait(outageUpdates, pause: .milliseconds(5),
                                                       offlineGrace: .milliseconds(80)))
            require(false, "an outage must not play")
        } catch { require(error as? DebridError == .notReady, "a long spell offline ends as still preparing") }
        let outageWaiting = await outage.isWaiting(nzbURL: nzb, knownHash: "fixture-hash")
        let outageSeen = outageUpdates.snapshot()
        if case .stillPreparing(let last) = outageSeen.last {
            require(last?.percent == 30 && outageWaiting && !outageSeen.contains(.failed),
                    "a long spell offline keeps the job and never says TorBox failed")
        } else { require(false, "a long spell offline ends as still preparing") }
        fixture.reconnectReady()
        _ = try await resolve(outage)
        require(fixture.snapshot().creates == 1, "after an outage the next play continues the same TorBox job")
        fixture.reset(.init(blipPolls: [2], blipStatus: 401))
        let refusedKey = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        let refusedUpdates = WaitUpdates()
        do { _ = try await waitResolve(refusedKey, makeWait(refusedUpdates)); require(false, "a refused key must not play") }
        catch { require(error as? DebridError == .invalidKey && fixture.snapshot().polls == 2
                        && refusedUpdates.snapshot().last == .failed, "a refused key ends the wait at once") }
        print("PASS a wait rides out a spell offline, ends a long one as still preparing, and ends at once on a refused key")

        // TorBox never asked (the download was withheld): the wait does not claim TorBox failed.
        fixture.reset()
        let withheld = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        let withheldUpdates = WaitUpdates()
        do {
            _ = try await withheld.resolve(nzbUrl: nzb, knownHash: "fixture-hash", fileMustInclude: nil, fileIdx: 0,
                                           episode: .init(season: 2, episode: 34), allowCreate: false,
                                           wait: makeWait(withheldUpdates))
            require(false, "a withheld create must not play")
        } catch { require(error as? DebridError == .notCached, "a withheld create is not cached") }
        require(withheldUpdates.snapshot() == [.ended] && fixture.snapshot().creates == 0,
                "a wait TorBox was never asked about ends without reporting a TorBox failure")
        print("PASS a wait TorBox was never asked about reports no TorBox failure")

        // Only TorBox's own verdict says failed: a create that never reached TorBox, or met a busy TorBox, just ends.
        for (label, state, expected) in [("a dropped connection", TorBoxFixture.State(createStatus: 0), TorBoxUsenetWait.Update.ended),
                                         ("a busy TorBox", TorBoxFixture.State(createStatus: 503), .ended),
                                         ("a refused create", TorBoxFixture.State(createSuccess: false), .failed)] {
            fixture.reset(state)
            let creating = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
            let createUpdates = WaitUpdates()
            do { _ = try await waitResolve(creating, makeWait(createUpdates)); require(false, "\(label) must not play") }
            catch {}
            require(createUpdates.snapshot() == [expected], "\(label) on the create ends the wait as \(expected)")
        }
        print("PASS only TorBox's own verdict reports a failure; a create that never reached TorBox just ends")

        // An account change while waiting ends the wait without a TorBox verdict.
        fixture.reset(.init(pendingProgress: 0.2))
        let changing = FixtureOwner()
        let owned = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        let ownedUpdates = WaitUpdates()
        let ownedWait = makeWait(ownedUpdates, pause: .milliseconds(5))
        let ownedTask = Task {
            try await owned.resolve(nzbUrl: nzb, knownHash: "fixture-hash", fileMustInclude: nil, fileIdx: 0,
                                    episode: .init(season: 2, episode: 34), ownerIsCurrent: { changing.isCurrent() },
                                    wait: ownedWait)
        }
        while fixture.snapshot().polls < 2 { try await Task.sleep(for: .milliseconds(1)) }
        changing.retire()
        do { _ = try await ownedTask.value; require(false, "a wait for a retired account must not play") } catch {}
        require(ownedUpdates.snapshot().last == .ended && !ownedUpdates.snapshot().contains(.failed),
                "an account change ends the wait without a TorBox verdict")
        print("PASS an account change ends the wait without a TorBox verdict")

        // An already-finished job plays at once and still calls ready.
        fixture.reset(.init(readyAt: 0, existing: true))
        let finished = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        let finishedUpdates = WaitUpdates()
        _ = try await waitResolve(finished, makeWait(finishedUpdates))
        require(finishedUpdates.snapshot().last == .ready && fixture.snapshot().creates == 0,
                "a finished job is ready at once")
        print("PASS an already finished job calls ready at once")

        // The one fallback download is spent only by a create TorBox acknowledged.
        for (label, failure) in [("failed", TorBoxFixture.State(createStatus: 500)),
                                 ("refused", TorBoxFixture.State(createSuccess: false))] {
            fixture.reset(failure)
            let claims = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
            let claimed = await claims.claimFallbackCreate(nzbURL: nzb, knownHash: "fixture-hash")
            do { _ = try await resolve(claims); require(false, "a \(label) create must not play") } catch {}
            await claims.releaseFallbackCreate(nzbURL: nzb, knownHash: "fixture-hash")
            let reclaimed = await claims.claimFallbackCreate(nzbURL: nzb, knownHash: "fixture-hash")
            require(claimed && reclaimed && fixture.snapshot().creates == 0,
                    "a \(label) create gives the one download back")
            fixture.reset()
            do { _ = try await resolve(claims); require(false, "a pending job must not play") }
            catch { require(error as? DebridError == .notReady, "an acknowledged create is pending") }
            await claims.releaseFallbackCreate(nzbURL: nzb, knownHash: "fixture-hash")
            let spent = await claims.claimFallbackCreate(nzbURL: nzb, knownHash: "fixture-hash")
            require(!spent && fixture.snapshot().creates == 1, "an acknowledged create spends the one download")
        }
        print("PASS a failed or refused create gives the one fallback download back; an acknowledged one spends it")
    }
    #endif

    static func main() async throws {
        #if TORBOX_USENET_BASELINE || TORBOX_USENET_SELECTOR_BASELINE
        try await run()
        #else
        try await DebridResolve.$submissionOwner.withValue({ true }) { try await run() }
        #endif
    }

    static func run() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TorBoxFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        if CommandLine.arguments.dropFirst().first == "--pending-selector-state" {
            try await pendingSelectorCase(session: session)
            return
        }
        if CommandLine.arguments.dropFirst().first == "--conflicting-episode-selector" {
            try await conflictingEpisodeCase(session: session)
            return
        }
        #if !TORBOX_USENET_BASELINE && !TORBOX_USENET_SELECTOR_BASELINE
        if CommandLine.arguments.dropFirst().first == "--torbox-wait" {
            try await waitCases(session: session)
            return
        }
        #endif

        #if TORBOX_USENET_BASELINE
        fixture.reset(.init(readyAt: 0, existing: true))
        let baseline = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session)
        _ = try await resolve(baseline)
        if fixture.snapshot().creates != 0 {
            print("FAIL baseline POSTs create for an already-completed job instead of adopting it")
            exit(1)
        }
        fixture.reset()
        let pendingBaseline = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session,
                                                   pollInterval: .zero, pollAttempts: 3)
        do { _ = try await resolve(pendingBaseline); preconditionFailure("pending job must not mint media") }
        catch { precondition(error as? DebridError == .notReady) }
        let baselineOwnsPendingJob = await pendingBaseline.hasJob(nzbURL: nzb, knownHash: "fixture-hash")
        precondition(baselineOwnsPendingJob)
        let negativeSnapshot: Set<String> = ["https://fixture.invalid/different-source.nzb"]
        precondition(TorBoxUsenetCacheGate.permitsResolve(nzbURL: nzb,
                                                           confirmedUsenetURLs: negativeSnapshot,
                                                           hasAcknowledgedJob: baselineOwnsPendingJob),
                     "baseline incorrectly lets a stale negative cache snapshot hide its acknowledged job")
        #else
        try await selectorCases(session: session)
        #if !TORBOX_USENET_SELECTOR_BASELINE
        await replayGuards(session: session)
        try await waitCases(session: session)
        #endif
        fixture.reset()
        let resolver = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero, pollAttempts: 3)
        do { _ = try await resolve(resolver); preconditionFailure("pending must not mint media") }
        catch { precondition(error as? DebridError == .notReady) }
        let waiting = await resolver.isWaiting(nzbURL: nzb, knownHash: "fixture-hash")
        precondition(waiting && fixture.snapshot().creates == 1)
        fixture.setStatus(401)
        do { _ = try await resolve(resolver); preconditionFailure("auth failure must be terminal") }
        catch { precondition(error as? DebridError == .invalidKey) }
        let waitingAfterAuthFailure = await resolver.isWaiting(nzbURL: nzb, knownHash: "fixture-hash")
        precondition(!waitingAfterAuthFailure, "failed polling must not leave a stale preparation message")
        fixture.setStatus(200)
        fixture.ready()
        _ = try await resolve(resolver)
        precondition(fixture.snapshot().creates == 1, "Retry must reuse the acknowledged job, no second create")
        precondition(fixture.snapshot().requests.last?.url?.lastPathComponent == "requestdl")
        print("PASS pending timeout -> completion -> Retry uses same job and requested episode")

        fixture.reset(.init(readyAt: 0, existing: true))
        let fresh = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        _ = try await resolve(fresh)
        precondition(fixture.snapshot().creates == 0, "existing authoritative hash must skip create")
        precondition(fixture.snapshot().requests.count == 2, "completed lookup should mint directly without redundant poll")
        print("PASS pre-existing completed job adopted by hash without create")

        fixture.reset(.init(readyAt: 0, existing: true, jobState: "downloading"))
        let contradictory = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero, pollAttempts: 1)
        let rejected = try? await resolve(contradictory)
        if rejected != nil || fixture.snapshot().requests.contains(where: { $0.url?.lastPathComponent == "requestdl" }) {
            print("FAIL conflicting Usenet transfer evidence must not mint a link")
            exit(1)
        }
        print("PASS conflicting Usenet transfer evidence withheld")

        fixture.reset(.init(readyAt: 11))
        let boundary = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        _ = try await resolve(boundary)
        precondition(fixture.snapshot().polls == 11 && fixture.snapshot().creates == 1)
        print("PASS final polling observation can resolve a newly ready job")

        fixture.reset(.init(readyAt: 3, omitCreatedID: true))
        let noID = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        _ = try await resolve(noID)
        let requests = fixture.snapshot().requests
        precondition(requests.filter { $0.url?.lastPathComponent == "mylist" && $0.url?.query?.contains("id=42") == true }.count == 2,
                     "promote discovered pending hash to exact ID before ready")
        print("PASS missing create ID adopts pending list ID before completion")

        fixture.reset()
        let cancelled = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .seconds(30))
        let task = Task { try await resolve(cancelled) }
        while fixture.snapshot().polls == 0 { try await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        do { _ = try await task.value; preconditionFailure("cancelled resolve returned media") }
        catch { precondition(error is CancellationError || (error as? URLError)?.code == .cancelled) }
        precondition(fixture.snapshot().polls == 1 && fixture.snapshot().creates == 1,
                     "cancel during polling sleep must not send one last request")
        fixture.ready()
        _ = try await resolve(cancelled)
        precondition(fixture.snapshot().creates == 1)
        print("PASS cancellation stops polling immediately and later Retry reuses job")

        // A manual same-source tap carries a possibly stale negative cache snapshot. Preserve the explicit
        // cold/uncached gate when no job exists, but let the owned resolver resume its acknowledged job.
        fixture.reset()
        let cacheRetry = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session,
                                              pollInterval: .zero, pollAttempts: 3)
        do { _ = try await resolve(cacheRetry); preconditionFailure("pending job must not mint media") }
        catch { precondition(error as? DebridError == .notReady) }
        let negativeSnapshot: Set<String> = ["https://fixture.invalid/different-source.nzb"]
        precondition(!TorBoxUsenetCacheGate.permitsResolve(nzbURL: nzb,
                                                           confirmedUsenetURLs: negativeSnapshot,
                                                           hasAcknowledgedJob: false),
                     "a cold not-confirmed source must remain zero-network")
        let ownsPendingJob = await cacheRetry.hasJob(nzbURL: nzb, knownHash: "fixture-hash")
        precondition(ownsPendingJob)
        precondition(TorBoxUsenetCacheGate.permitsResolve(nzbURL: nzb,
                                                          confirmedUsenetURLs: negativeSnapshot,
                                                          hasAcknowledgedJob: ownsPendingJob),
                     "a stale negative cache snapshot must not suppress the same owned pending job")
        fixture.ready()
        let cacheRetriedURL = try await resolve(cacheRetry)
        precondition(cacheRetriedURL.path == "/fixture-video.mkv")
        let afterCacheRetry = fixture.snapshot()
        precondition(afterCacheRetry.creates == 1, "same-source cache retry must not duplicate the job")
        precondition(afterCacheRetry.requests.filter { $0.url?.lastPathComponent == "requestdl" }.count == 1)
        precondition(afterCacheRetry.requests.allSatisfy {
            $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key-a"
        })
        print("PASS stale negative cache snapshot cannot hide same-account pending source; cold uncached gate remains")

        let differentOwner = TorBoxUsenetResolver(apiKey: "fixture-key-b", session: session, pollInterval: .zero)
        let inherited = await differentOwner.hasJob(nzbURL: nzb, knownHash: "fixture-hash")
        precondition(!inherited, "credential replacement must not inherit account-scoped IDs")
        fixture.reset(.init(readyAt: 0))
        _ = try await resolve(differentOwner)
        precondition(fixture.snapshot().creates == 1)
        precondition(fixture.snapshot().requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key-b" })
        print("PASS account resolver replacement starts with no inherited job")

        fixture.reset(.init(lookupStatus: 401))
        let denied = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        do { _ = try await resolve(denied); preconditionFailure("failed lookup permitted create") }
        catch { precondition(error as? DebridError == .invalidKey) }
        precondition(fixture.snapshot().creates == 0)
        print("PASS failed existing-job lookup never creates another download")

        let owner = FixtureOwner()
        fixture.reset(.init(onLookup: { owner.retire() }))
        let retired = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        do {
            _ = try await retired.resolve(nzbUrl: nzb, knownHash: "fixture-hash", fileMustInclude: nil,
                                          fileIdx: 0, episode: .init(season: 2, episode: 34),
                                          ownerIsCurrent: { owner.isCurrent() })
            preconditionFailure("retired owner submitted cloud work")
        } catch is CancellationError {}
        precondition(fixture.snapshot().creates == 0)
        print("PASS owner retired during existing-job lookup cannot submit a new cloud job")

        // Model the coordinator's captured credential scope/revision across a resolver await. The same
        // credential value returning after an A -> B -> A switch is not the original authority: revision
        // 3 must not satisfy the captured A/revision-1 admission closure.
        let authority = FixtureAuthority()
        let capturedAuthority = authority.capture()
        fixture.reset(.init(onLookup: {
            authority.rotate(key: "fixture-key-b")
            authority.rotate(key: "fixture-key-a")
        }))
        let abaResolver = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        do {
            _ = try await abaResolver.resolve(nzbUrl: nzb, knownHash: "fixture-hash", fileMustInclude: nil,
                                              fileIdx: 0, episode: .init(season: 2, episode: 34),
                                              ownerIsCurrent: { authority.matches(capturedAuthority) })
            preconditionFailure("A -> B -> A credential ABA must invalidate the original resolve")
        } catch is CancellationError {}
        let abaState = fixture.snapshot()
        precondition(authority.capture().key == capturedAuthority.key
                     && authority.capture().revision != capturedAuthority.revision,
                     "fixture must return to the original key with a newer authority revision")
        precondition(abaState.creates == 0 && abaState.requests.count == 1,
                     "stale A/revision-1 work must stop after the awaited lookup, before create")
        precondition(abaState.requests.allSatisfy {
            $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key-a"
        })
        print("PASS controlled A -> B -> A credential ABA fences create after awaited lookup")

        // A newly captured B resolver is likewise not usable by an intent that retained A/revision-1.
        // This is the cloud-only case: no native-owner lease exists to provide a second fence.
        authority.rotate(key: "fixture-key-b")
        fixture.reset()
        let replacementResolver = TorBoxUsenetResolver(apiKey: "fixture-key-b", session: session,
                                                       pollInterval: .zero)
        do {
            _ = try await replacementResolver.resolve(
                nzbUrl: nzb, knownHash: "fixture-hash", fileMustInclude: nil,
                fileIdx: 0, episode: .init(season: 2, episode: 34),
                ownerIsCurrent: { authority.matches(capturedAuthority) }
            )
            preconditionFailure("old cloud intent must not admit the replacement account resolver")
        } catch is CancellationError {}
        precondition(fixture.snapshot().requests.isEmpty && fixture.snapshot().creates == 0,
                     "old cloud intent must not send a request using the replacement key")
        print("PASS cloud-only old intent cannot admit replacement credential resolver")

        // The provider may finish requestdl after authority changes. Its syntactically valid link must not
        // escape the resolver under the original capture, including an A -> B -> A key-value ABA.
        authority.rotate(key: "fixture-key-a")
        let linkCapture = authority.capture()
        fixture.reset(.init(readyAt: 0, onRequestDL: {
            authority.rotate(key: "fixture-key-b")
            authority.rotate(key: "fixture-key-a")
        }))
        let linkResolver = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        do {
            _ = try await linkResolver.resolve(
                nzbUrl: nzb, knownHash: "fixture-hash", fileMustInclude: nil,
                fileIdx: 0, episode: .init(season: 2, episode: 34),
                ownerIsCurrent: { authority.matches(linkCapture) }
            )
            preconditionFailure("stale requestdl response must not return its media link")
        } catch is CancellationError {}
        let linkState = fixture.snapshot()
        precondition(linkState.requests.filter { $0.url?.lastPathComponent == "requestdl" }.count == 1)
        precondition(authority.capture().key == linkCapture.key
                     && authority.capture().revision != linkCapture.revision)
        print("PASS credential ABA after requestdl fences returned playback link")

        fixture.reset(.init(readyAt: 0))
        let concurrent = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        async let first = resolve(concurrent)
        async let second = resolve(concurrent)
        _ = try await (first, second)
        precondition(fixture.snapshot().creates == 1)
        print("PASS concurrent resolves serialize creation without duplicating the job")

        fixture.reset(.init(jobState: "failed"))
        let failed = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero)
        do { _ = try await resolve(failed); preconditionFailure("failed job must stop") }
        catch { precondition(error as? DebridError == .providerError("TorBox Usenet job failed")) }
        let stillWaiting = await failed.isWaiting(nzbURL: nzb, knownHash: "fixture-hash")
        let failedJobResumable = await failed.hasJob(nzbURL: nzb, knownHash: "fixture-hash")
        precondition(!stillWaiting && !failedJobResumable && fixture.snapshot().polls == 1)
        let negativeAfterFailure: Set<String> = ["https://fixture.invalid/different-source.nzb"]
        precondition(!TorBoxUsenetCacheGate.permitsResolve(nzbURL: nzb,
                                                           confirmedUsenetURLs: negativeAfterFailure,
                                                           hasAcknowledgedJob: failedJobResumable),
                     "terminal failed jobs must not bypass the cold negative-cache gate")
        print("PASS failed provider job is terminal, not displayed as still preparing")

        fixture.reset(.init(jobState: "cancelled"))
        let providerCancelled = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session,
                                                     pollInterval: .zero)
        do { _ = try await resolve(providerCancelled); preconditionFailure("cancelled provider job must stop") }
        catch { precondition(error as? DebridError == .providerError("TorBox Usenet job failed")) }
        let cancelledJobResumable = await providerCancelled.hasJob(nzbURL: nzb, knownHash: "fixture-hash")
        precondition(!cancelledJobResumable)
        print("PASS provider-cancelled job is retired from retry admission")

        // The coordinator rebuilds the resolver on every credential revision. For the same account the job
        // ledger moves over, so the acknowledged ID is polled without a new download, even when TorBox's own
        // hash for the job does not match the link's.
        fixture.reset(.init(hash: "provider-derived-hash"))
        let beforeRebuild = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session,
                                                 pollInterval: .zero, pollAttempts: 2)
        // Without an authoritative indexer hash, provider and URL digests need not agree.
        do {
            _ = try await beforeRebuild.resolve(nzbUrl: nzb, knownHash: nil, fileMustInclude: nil,
                                                fileIdx: 0, episode: .init(season: 2, episode: 34))
            preconditionFailure("pending job must not mint media")
        }
        catch { precondition(error as? DebridError == .notReady) }
        precondition(fixture.snapshot().creates == 1)
        fixture.ready()
        let rebuilt = TorBoxUsenetResolver(apiKey: "fixture-key-a", session: session, pollInterval: .zero,
                                           jobLedger: beforeRebuild.ledgerForReplacement(apiKey: "fixture-key-a"))
        let rebuiltHasJob = await rebuilt.hasJob(nzbURL: nzb, knownHash: nil)
        let resumedAfterRebuild = try await rebuilt.resolve(nzbUrl: nzb, knownHash: nil, fileMustInclude: nil,
                                                            fileIdx: 0, episode: .init(season: 2, episode: 34),
                                                            allowCreate: false)
        precondition(rebuiltHasJob && resumedAfterRebuild.path == "/fixture-video.mkv"
                     && fixture.snapshot().creates == 1,
                     "a rebuilt resolver for the same account must resume the acknowledged job")
        precondition(beforeRebuild.ledgerForReplacement(apiKey: "fixture-key-b") == nil,
                     "another account must never receive this account's job ledger")
        let firstClaim = await beforeRebuild.claimFallbackCreate(nzbURL: nzb, knownHash: "fixture-hash")
        let claimAfterRebuild = await rebuilt.claimFallbackCreate(nzbURL: nzb, knownHash: "fixture-hash")
        let otherAccountClaim = await TorBoxUsenetResolver(apiKey: "fixture-key-b", session: session)
            .claimFallbackCreate(nzbURL: nzb, knownHash: "fixture-hash")
        precondition(firstClaim && !claimAfterRebuild && otherAccountClaim,
                     "one fallback download per NZB per account must survive a resolver rebuild")
        print("PASS a rebuilt same-account resolver keeps job IDs and the one fallback download per NZB")

        let secretError = NSError(domain: NSURLErrorDomain, code: -1001,
                                  userInfo: [NSLocalizedDescriptionKey: "secret-fixture https://fixture.invalid/?key=secret-fixture"])
        DebridProbe.log("usenet-cloud", DebridProbe.usenetFailure(secretError))
        DebridProbe.log("usenet-local", UsenetNodeClient.failureReason(UsenetNodeClient.ClientError.unsupportedArchive))
        let lines = ProbeLines.shared.snapshot()
        precondition(lines.contains { $0.contains("network_-1001") })
        precondition(lines.contains { $0.contains("unsupported_archive") })
        precondition(!lines.joined().contains("secret-fixture") && !lines.joined().contains("fixture-key"))
        print("PASS exported diagnostics contain fixed reasons and no credentials or source URL")
        #endif
    }
}

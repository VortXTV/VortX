// The engine's usenet release outcome contract, read from the shared fixture both apps decode
// (scripts/fixtures/usenet-release-outcomes-v1.json): the capability, the create answers and their fixed codes,
// the POST /nzb/outcomes request and answer, and what the device memory and ranker make of a dead verdict
// versus a dead hint. The Android unit test UsenetOutcomeContractTest decodes the same file, so the two apps
// and the engine cannot drift apart again. No app, provider account or saved app data: the wire checks run
// against an injected local session, and the memory runs on its own defaults suite, removed by the runner.
// Run from repository root: bash scripts/test-usenet-release-memory.sh

import Foundation

private let fixturePath = "scripts/fixtures/usenet-release-outcomes-v1.json"
/// The post hash in the fixture's literal samples.
private let fixtureHash = "28a4d726c0ffee" + String(repeating: "0", count: 50)

private func json(_ value: Any) -> Data {
    (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])) ?? Data()
}

/// Serves the fixture's capability and lookup answer, and keeps every request body it was sent.
private final class OutcomeEngine: URLProtocol, @unchecked Sendable {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var capabilities = Data()
        var lookupStatus = 200
        var lookupBody = Data()
        /// Answer each listed link instead of a fixed body: dead for a link naming "dead", nothing otherwise.
        var byLink = false
        var forgetStatus = 204
        /// Runs when a forget arrives, before the engine answers it.
        var whileForgetting: (@Sendable () -> Void)?
        var beforeLookupReply: (@Sendable (Int) -> Void)?
        var bodies: [String: [Data]] = [:]
        var sawOrigin = false
    }
    private static let state = State()
    static func serve(capabilities: Data, lookupStatus: Int, lookupBody: Data, byLink: Bool = false,
                      forgetStatus: Int = 204, whileForgetting: (@Sendable () -> Void)? = nil,
                      beforeLookupReply: (@Sendable (Int) -> Void)? = nil) {
        state.lock.withLock {
            state.capabilities = capabilities
            state.lookupStatus = lookupStatus
            state.lookupBody = lookupBody
            state.byLink = byLink
            state.forgetStatus = forgetStatus
            state.whileForgetting = whileForgetting
            state.beforeLookupReply = beforeLookupReply
            state.bodies = [:]
            state.sawOrigin = false
        }
    }
    static func sent(_ path: String) -> [Data] { state.lock.withLock { state.bodies[path] ?? [] } }
    static var sawOrigin: Bool { state.lock.withLock { state.sawOrigin } }
    /// The links of every lookup sent so far, one list per request.
    static func askedLinks() -> [[String]] {
        sent("/nzb/outcomes").map {
            ((try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["nzbUrls"] as? [String]) ?? []
        }
    }

    private static func answer(byLink body: Data) -> Data {
        let request = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        let links: [Any] = (request["nzbUrls"] as? [String] ?? []).map { link -> Any in
            guard link.contains("dead") else { return NSNull() }
            return ["postHash": fixtureHash, "outcome": "dead", "at": 1_796_990_000, "expires": 1_799_582_000] as [String: Any]
        }
        let posts: [Any] = (request["postHashes"] as? [String] ?? []).map { _ in NSNull() }
        return json(["links": links, "posts": posts])
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        let origin = request.value(forHTTPHeaderField: "Origin") != nil
        if path == "/nzb/outcomes/forget", let whileForgetting = Self.state.lock.withLock({ Self.state.whileForgetting }) {
            whileForgetting()
        }
        let (status, answer): (Int, Data) = Self.state.lock.withLock {
            Self.state.bodies[path, default: []].append(body)
            if origin { Self.state.sawOrigin = true }
            switch path {
            case "/nzb/capabilities": return (200, Self.state.capabilities)
            case "/nzb/outcomes" where Self.state.byLink: return (200, Self.answer(byLink: body))
            case "/nzb/outcomes": return (Self.state.lookupStatus, Self.state.lookupBody)
            case "/nzb/outcomes/forget": return (Self.state.forgetStatus, Data())
            default: return (404, Data())
            }
        }
        if path == "/nzb/outcomes", let beforeReply = Self.state.lock.withLock({ Self.state.beforeLookupReply }) {
            beforeReply(Self.sent(path).count)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// The steps a boundary took, in order.
private final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ step: String) { lock.withLock { values.append(step) } }
    var all: [String] { lock.withLock { values } }
}

/// Holds every waiter until it is released, then lets each through at once.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = lock.withLock { () -> Bool in
                if open { return true }
                waiting.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }
    func release() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            open = true
            defer { waiting.removeAll() }
            return waiting
        }
        for waiter in waiters { waiter.resume() }
    }
}

/// Counts the signals sent and not yet taken by a wait. A wait that times out takes none and ends nothing, so a
/// later wait still takes a signal sent after that timeout, and each FAIL line names the wait that actually missed.
private final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var unclaimed = 0
    func send() { lock.withLock { unclaimed += 1 } }
    /// Takes one signal sent and not yet taken; false while there is none.
    func take() -> Bool {
        lock.withLock {
            guard unclaimed > 0 else { return false }
            unclaimed -= 1
            return true
        }
    }
}

@main @MainActor
private enum UsenetOutcomeContractTests {
    static var failures = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { print("PASS: \(name)") } else { failures += 1; print("FAIL: \(name)") }
        // Written out at once: a hang or a crash after this check still shows every line before it.
        fflush(nil)
    }

    /// Waits for the next signal on `sent` for at most `seconds`. Without one it records a named FAIL and moves on,
    /// so a regression fails with a line instead of hanging the runner. A timed-out wait leaves `sent` as it was: a
    /// signal sent after it is taken by the next wait, which passes or fails on its own.
    @discardableResult
    static func signal(_ sent: Signal, within seconds: UInt64 = 5, _ name: String) async -> Bool {
        let arrived = await eventually(within: TimeInterval(seconds)) { sent.take() }
        if !arrived { check(false, "\(name) (no signal within \(seconds) s)") }
        return arrived
    }

    /// True once `condition` holds, polled for at most `seconds`.
    static func eventually(within seconds: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    static func main() async throws {
        guard let data = FileManager.default.contents(atPath: fixturePath),
              let fixture = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            print("FAIL: the shared fixture \(fixturePath) is readable")
            exit(1)
        }
        capability(fixture)
        createAnswers(fixture)
        lookupRequest(fixture)
        lookupAnswer(fixture)
        deadVersusHint(fixture)
        rowVerdicts(fixture)
        await wire(fixture)
        await listLookups(fixture)
        await accountBoundary(fixture)
        await settingsForget(fixture)
        // Installs the process hooks, so it runs last.
        await installedBoundary()
        if failures > 0 {
            print("\(failures) usenet outcome contract check(s) failed")
            exit(1)
        }
        print("Usenet outcome contract checks passed")
    }

    static func capability(_ fixture: [String: Any]) {
        let capabilities = fixture["capabilities"] as? [String: Any] ?? [:]
        let outcomes = capabilities["outcomes"] as? [String: Any] ?? [:]
        check(UsenetNodeClient.advertisesReleaseOutcomes(json(capabilities)),
              "the engine's outcomes capability (version 2) is read")
        var extended = capabilities
        extended["outcomes"] = outcomes.merging(["positiveEvidence": "opened"]) { _, new in new }
        check(UsenetNodeClient.advertisesReleaseOutcomes(json(extended)), "v2 with explicit opened evidence is compatible")
        for (index, other) in (fixture["notAdvertised"] as? [Any] ?? []).enumerated() {
            check(!UsenetNodeClient.advertisesReleaseOutcomes(json(other)),
                  "a capability the engine never sends is not read as outcomes (\(index))")
        }
        check(outcomes["missingCode"] as? String == UsenetNodeClient.missingOnEveryProviderCode,
              "the app's missing code is the engine's")
        check(outcomes["lookup"] as? String == UsenetNodeClient.releaseOutcomesPath
              && outcomes["forget"] as? String == UsenetNodeClient.forgetReleaseOutcomesPath,
              "the app asks and forgets on the engine's paths")
        check(outcomes["hint"] as? String == "deadHint", "the engine names its hint deadHint")
        check((outcomes["deadSeconds"] as? Int).map(TimeInterval.init) == UsenetReleaseMemory.deadLifetime
              && (outcomes["playedSeconds"] as? Int).map(TimeInterval.init) == UsenetReleaseMemory.playedLifetime,
              "the device memory keeps verdicts as long as the engine does")

        let missing = UsenetNodeClient.missingOnEveryProviderCode
        check(UsenetNodeClient.isNativeReason(missing), "the engine's missing code is in the fixed vocabulary")
        check(!UsenetNodeClient.isNativeReason("missing_on_all_providers"), "the guessed missing code is gone")
        check(UsenetLocalFailure(reason: "http_502_\(missing)") == .missingOnEveryProvider,
              "the engine's missing code has its own failure kind")
        check(UsenetLocalFailure.cloudCanRecover("http_502_\(missing)"),
              "TorBox may still fetch a release missing on the viewer's own providers")
        check(UsenetFailureMessage.forLocalReason("http_502_\(missing)")?.contains("any of your usenet providers") == true,
              "the viewer reads a plain message for a release missing everywhere")
    }

    static func createAnswers(_ fixture: [String: Any]) {
        for status in [200, 502] {
            let ambiguous = UsenetNodeClient.releaseReport(statusCode: status, body: json([
                "key": "test", "error": "missing_on_every_provider", "postHash": fixtureHash
            ]))
            check(ambiguous.postHash == nil && !ambiguous.opened && !ambiguous.missingOnEveryProvider,
                  "contradictory key and error cannot prove a post outcome")
        }
        for (index, sample) in (fixture["create"] as? [[String: Any]] ?? []).enumerated() {
            let status = sample["status"] as? Int ?? 0
            let expect = sample["expect"] as? [String: Any] ?? [:]
            let report = UsenetNodeClient.releaseReport(statusCode: status, body: json(sample["body"] ?? [:]))
            let wanted = UsenetNodeClient.ReleaseReport(
                postHash: expect["postHash"] as? String,
                missingOnEveryProvider: expect["missingOnEveryProvider"] as? Bool ?? false,
                opened: expect["opened"] as? Bool ?? false)
            check(report == wanted, "create answer \(index) (\(status)) reads as the contract says")
        }
    }

    static func lookupRequest(_ fixture: [String: Any]) {
        let lookup = fixture["lookup"] as? [String: Any] ?? [:]
        let request = lookup["request"] as? [String: Any] ?? [:]
        let links = request["nzbUrls"] as? [String] ?? []
        let posts = request["postHashes"] as? [String] ?? []
        let endpoints = request["servers"] as? [String] ?? []
        let saved = "nntps://viewer:PROVIDER-SECRET@News.Example:563/8"
        let built = UsenetNodeClient.outcomeLookup(nzbURLs: links, postHashes: posts, servers: [saved])
        let oversized = "nntps://u:" + String(repeating: "x", count: 1025) + "@news.example:563/1"
        for denied in [oversized, "not a provider", "nntps://127.0.0.1:563/1", "nntp://u:p@news.example:119/1",
                       "nntps://user@news.example:563/1", "nntps://u:p@10.3.4.5:563/1"] {
            let partial = UsenetNodeClient.outcomeLookup(nzbURLs: links, postHashes: posts, servers: [saved, denied])
            check(partial.servers.isEmpty && UsenetNodeClient.outcomeLookupBody(partial) == nil,
                  "one refused member vetoes the entire missing-post lookup")
        }
        let peers = UsenetNodeClient.outcomeLookup(nzbURLs: links, postHashes: posts, servers: [saved, saved])
        check(peers.servers == endpoints, "known duplicates retain the verified endpoint")
        let over = UsenetNodeClient.outcomeLookup(nzbURLs: links, postHashes: posts, servers: Array(repeating: saved, count: 17))
        check(over.servers.isEmpty, "the original provider count is checked before deduplication")
        let body = UsenetNodeClient.outcomeLookupBody(built).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        } ?? [:]
        check(body["nzbUrls"] as? [String] == links && body["postHashes"] as? [String] == posts,
              "the lookup sends the links and post hashes in the engine's field names and order")
        let servers = body["servers"] as? [String] ?? []
        let text = String(decoding: UsenetNodeClient.outcomeLookupBody(built) ?? Data(), as: UTF8.self)
        check(servers.count == 1 && !text.contains("PROVIDER-SECRET") && !text.contains("viewer") && !text.contains("@"),
              "the lookup never sends a provider account or password")
        check(servers == endpoints,
              "each server the lookup sends is the engine's provider endpoint, written as a create takes it")
        check(Set(body.keys).isSubset(of: Set(request.keys)), "the lookup sends only fields the engine reads")

        let limit = lookup["maxEntries"] as? Int ?? 0
        let bytes = lookup["maxUrlBytes"] as? Int ?? 0
        let many = (0...limit).map { "https://indexer.example/nzb/\($0)" }
        let long = "https://indexer.example/nzb/" + String(repeating: "a", count: bytes)
        let bounded = UsenetNodeClient.outcomeLookup(nzbURLs: many + [long], postHashes: posts + ["nothex"], servers: [])
        check(bounded.nzbURLs.count == limit && !bounded.nzbURLs.contains(long),
              "the lookup stays inside the engine's entry and link-size limits")
        check(bounded.postHashes == posts, "only well-formed post hashes are sent")
        let withoutServers = UsenetNodeClient.outcomeLookupBody(bounded).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        } ?? [:]
        check(withoutServers["servers"] == nil, "with no saved provider the engine judges by the providers it last used")
    }

    static func kind(_ outcome: UsenetNodeClient.ReleaseOutcome?) -> String {
        switch outcome {
        case nil: return "nothing"
        case .known?: return "known"
        case .dead?: return "dead"
        case .played?: return "played"
        case .deadHint?: return "deadHint"
        }
    }

    static func lookupAnswer(_ fixture: [String: Any]) {
        let lookup = fixture["lookup"] as? [String: Any] ?? [:]
        let request = lookup["request"] as? [String: Any] ?? [:]
        let built = UsenetNodeClient.outcomeLookup(nzbURLs: request["nzbUrls"] as? [String] ?? [],
                                                   postHashes: request["postHashes"] as? [String] ?? [], servers: [])
        let expect = lookup["expect"] as? [String: [String]] ?? [:]
        let answer = UsenetNodeClient.releaseOutcomes(statusCode: 200, body: json(lookup["response"] ?? [:]), for: built)
        check(answer?.links.map(kind) == expect["links"] && answer?.posts.map(kind) == expect["posts"],
              "the engine's literal answer reads as a dead link and a hinted post")
        if case .dead(let hash, let at, let expires)? = answer?.links.first {
            check(hash == built.postHashes.first && at == 1_796_990_000 && expires == 1_799_582_000,
                  "a dead verdict keeps its post hash and lifetime")
        } else {
            check(false, "a dead verdict keeps its post hash and lifetime")
        }
        for (index, sample) in (lookup["entries"] as? [[String: Any]] ?? []).enumerated() {
            let fromPosts = sample["from"] as? String == "posts"
            let entry = sample["entry"] is NSNull ? nil : sample["entry"]
            check(kind(UsenetNodeClient.releaseOutcome(entry, fromPosts: fromPosts)) == sample["expect"] as? String,
                  "lookup entry \(index) from \(fromPosts ? "posts" : "links") reads as \(sample["expect"] ?? "?")")
        }
        let shortAnswer = json(["links": [], "posts": []])
        check(UsenetNodeClient.releaseOutcomes(statusCode: 200, body: shortAnswer, for: built) == nil,
              "an answer that does not match the request order is dropped whole")
        let invalid = lookup["invalid"] as? [String: Any] ?? [:]
        check(UsenetNodeClient.releaseOutcomes(statusCode: invalid["status"] as? Int ?? 0,
                                               body: json(invalid["body"] ?? [:]), for: built) == nil,
              "a refused lookup marks nothing")
    }

    /// A dead verdict sinks its row and reads Unavailable; a dead hint never does.
    static func deadVersusHint(_ fixture: [String: Any]) {
        let suite = "usenet-release-memory-tests"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let lookup = fixture["lookup"] as? [String: Any] ?? [:]
        let entries = (lookup["entries"] as? [[String: Any]] ?? []).filter { $0["from"] as? String == "links" }
        func entry(_ expect: String) -> Any? { entries.first { $0["expect"] as? String == expect }?["entry"] }
        let now = Date(timeIntervalSince1970: 1_796_990_060)
        let deadLink = "https://indexer.example/getnzb/abc.nzb?apikey=K"
        let otherLink = "https://other-indexer.example/getnzb/same-post.nzb?apikey=K2"
        let playedLink = "https://indexer.example/getnzb/played.nzb?apikey=K"
        let unseenLink = "https://indexer.example/getnzb/unseen.nzb?apikey=K"

        let memory = UsenetReleaseMemory(defaults: defaults)
        memory.recordPlayed(nzbURLs: [unseenLink], postHash: nil, now: now)
        let answers = UsenetReleaseOutcomes.engineAnswers(
            nzbURLs: [deadLink, otherLink, playedLink, unseenLink], knownPostHashes: [nil, nil, nil, nil],
            outcomes: UsenetNodeClient.ReleaseOutcomes(
                links: [UsenetNodeClient.releaseOutcome(entry("dead"), fromPosts: false),
                        UsenetNodeClient.releaseOutcome(entry("deadHint"), fromPosts: false),
                        UsenetNodeClient.releaseOutcome(entry("played"), fromPosts: false),
                        nil],
                posts: []),
            postHashes: [])
        memory.applyEngineAnswers(answers)
        check(memory.verdict(forNZBURLs: [deadLink], now: now) == .dead, "a dead link verdict is dead")
        check(memory.verdict(forNZBURLs: [otherLink], now: now) == nil,
              "another link of the post with only a dead hint is never dead")
        check(memory.verdict(forNZBURLs: [playedLink], now: now) == .played, "a played verdict reads played")
        check(memory.verdict(forNZBURLs: [unseenLink], now: now) == .played,
              "a link the engine knows nothing about falls back to the device memory")
        check(memory.verdict(forNZBURLs: [deadLink], now: Date(timeIntervalSince1970: 1_799_582_001)) == nil,
              "an engine verdict ends when the engine says it expires")

        for enabled in [false, true] {
            let siblings = UsenetReleaseOutcomes.engineAnswers(
                nzbURLs: [otherLink, unseenLink], knownPostHashes: [nil, nil],
                outcomes: .init(links: [.known(postHash: fixtureHash), .deadHint(postHash: fixtureHash, at: 1, expires: 10)],
                                posts: [.played(postHash: fixtureHash, at: 1, expires: 10)]),
                postHashes: [fixtureHash], releaseOutcomes: enabled)
            check(siblings.count == 2 && siblings.allSatisfy { $0.verdict == nil },
                  "an opened post cannot speak for a known or hinted sibling")
        }
        let hintPost = UsenetReleaseOutcomes.engineAnswers(
            nzbURLs: [otherLink], knownPostHashes: [fixtureHash],
            outcomes: UsenetNodeClient.ReleaseOutcomes(
                links: [nil], posts: [UsenetNodeClient.releaseOutcome(entry("dead"), fromPosts: true)]),
            postHashes: [fixtureHash])
        memory.applyEngineAnswers(hintPost)
        check(memory.verdict(forNZBURLs: [otherLink], now: now) == nil,
              "a post looked up by its hash is never dead, even if an answer says so")

        let snapshot = memory.snapshot()
        check(snapshot.verdict(forNZBURLs: [deadLink], now: now) == .dead
              && snapshot.verdict(forNZBURLs: [otherLink], now: now) == nil,
              "a captured snapshot keeps the dead and hint distinction")
        let before = memory.revision
        memory.engineAnswersStale(nzbURLs: [deadLink])
        check(memory.revision != before && memory.staleEngineLinks().contains(UsenetReleaseMemory.linkKey(deadLink))
              && memory.verdict(forNZBURLs: [deadLink], now: now) == nil,
              "a link the engine may have changed is asked again and not trusted meanwhile")
        memory.forgetAll()
        check(memory.verdict(forNZBURLs: [playedLink], now: now) == nil, "forgetting clears the engine's answers too")
    }

    /// One row lists every mirror of a release: it is dead only when every mirror the engine answered for is,
    /// and one played mirror makes it played.
    static func rowVerdicts(_ fixture: [String: Any]) {
        let suite = "usenet-release-memory-tests"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_796_990_060)
        let rows = (fixture["rows"] as? [String: Any])?["cases"] as? [[String: Any]] ?? []
        check(rows.count >= 6, "the fixture lists the row cases")
        for (index, row) in rows.enumerated() {
            defaults.removePersistentDomain(forName: suite)
            let memory = UsenetReleaseMemory(defaults: defaults)
            let entries = row["links"] as? [Any] ?? []
            let links = entries.indices.map { "https://mirror-\($0).example/getnzb/row-\(index).nzb?apikey=K" }
            memory.applyEngineAnswers(UsenetReleaseOutcomes.engineAnswers(
                nzbURLs: links, knownPostHashes: links.map { _ in nil },
                outcomes: UsenetNodeClient.ReleaseOutcomes(
                    links: entries.map { UsenetNodeClient.releaseOutcome($0 is NSNull ? nil : $0, fromPosts: false) },
                    posts: []),
                postHashes: []))
            let wanted = row["expect"] as? String
            check(memory.verdict(forNZBURLs: links, now: now)?.rawValue == wanted,
                  "row case \(index) reads \(wanted ?? "no verdict")")
        }

        defaults.removePersistentDomain(forName: suite)
        let memory = UsenetReleaseMemory(defaults: defaults)
        let link = "https://indexer.example/getnzb/before-boundary.nzb?apikey=K"
        let asked = memory.engineGeneration
        memory.forgetAll()
        memory.applyEngineAnswers([.init(nzbURL: link, postHash: fixtureHash, verdict: .played, at: 1_796_990_000,
                                         expires: 1_798_199_600)], generation: asked)
        check(memory.verdict(forNZBURLs: [link], now: now) == nil,
              "an answer to a lookup asked before the memory was forgotten is dropped")
        memory.applyEngineAnswers([.init(nzbURL: link, postHash: fixtureHash, verdict: .played, at: 1_796_990_000,
                                         expires: 1_798_199_600)], generation: memory.engineGeneration)
        check(memory.verdict(forNZBURLs: [link], now: now) == .played, "a current answer is taken")
    }

    static func wire(_ fixture: [String: Any]) async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OutcomeEngine.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let lookup = fixture["lookup"] as? [String: Any] ?? [:]
        let request = lookup["request"] as? [String: Any] ?? [:]
        let capabilities = json(fixture["capabilities"] ?? [:])
        let built = UsenetNodeClient.outcomeLookup(nzbURLs: request["nzbUrls"] as? [String] ?? [],
            postHashes: request["postHashes"] as? [String] ?? [],
            servers: ["nntps://viewer:PROVIDER-SECRET@news.example:563/8"])
        let base = "http://127.0.0.1:45680"

        OutcomeEngine.serve(capabilities: capabilities, lookupStatus: 200, lookupBody: json(lookup["response"] ?? [:]))
        let answer = await UsenetNodeClient.lookUpReleaseOutcomes(base: base, lookup: built, session: session)
        check(answer?.links.map(kind) == ["dead"] && answer?.posts.map(kind) == ["deadHint"],
              "an engine that advertises outcomes is asked and answers in request order")
        let sent = OutcomeEngine.sent("/nzb/outcomes").first.flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        } ?? [:]
        check(sent["nzbUrls"] as? [String] == built.nzbURLs && sent["postHashes"] as? [String] == built.postHashes
              && sent["servers"] as? [String] == request["servers"] as? [String],
              "the request the engine receives matches the contract")

        OutcomeEngine.serve(capabilities: json(["releaseOutcomes": ["version": 1]]), lookupStatus: 200,
                            lookupBody: json(lookup["response"] ?? [:]))
        let older = await UsenetNodeClient.lookUpReleaseOutcomes(base: base, lookup: built, session: session)
        check(older == nil && OutcomeEngine.sent("/nzb/outcomes").isEmpty,
              "an engine that does not advertise outcomes is never asked")

        check(await UsenetNodeClient.lookUpReleaseOutcomes(base: "http://indexer.example:80", lookup: built,
                                                           session: session) == nil,
              "a lookup goes only to the local engine")

        let forget = fixture["forget"] as? [String: Any] ?? [:]
        OutcomeEngine.serve(capabilities: capabilities, lookupStatus: 200, lookupBody: Data())
        let forgot = await UsenetNodeClient.forgetReleaseOutcomes(base: base, session: session)
        check(forgot && OutcomeEngine.sent(forget["path"] as? String ?? "").count == 1,
              "forgetting remembered releases asks the engine to forget its own")
        check(!OutcomeEngine.sawOrigin, "no request carries an Origin header (the engine refuses those)")
    }

    /// One source list asks the engine about its usenet rows once, marks them before playback, and asks again
    /// only for a row a play attempt may have changed, or for a new list.
    static func listLookups(_ fixture: [String: Any]) async {
        let suite = "usenet-release-memory-tests"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OutcomeEngine.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let memory = UsenetReleaseMemory(defaults: defaults)
        final class Box: @unchecked Sendable { var base: String? }
        let engine = Box()
        let engineBase: @MainActor () -> String? = { engine.base }
        let reads = Steps()
        let savedServers: @Sendable () -> [String] = {
            reads.add("read")
            return ["nntps://viewer:PROVIDER-SECRET@news.example:563/8"]
        }
        let lookups = UsenetReleaseLookups(memory: memory, endpoint: engineBase, servers: savedServers, session: session)
        let dead = "https://indexer.example/getnzb/dead.nzb?apikey=K"
        let fine = "https://indexer.example/getnzb/fine.nzb?apikey=K"
        let later = "https://indexer.example/getnzb/later-dead.nzb?apikey=K"
        let now = Date(timeIntervalSince1970: 1_796_990_060)
        OutcomeEngine.serve(capabilities: json(fixture["capabilities"] ?? [:]), lookupStatus: 200, lookupBody: Data(),
                            byLink: true)

        lookups.ask(nzbURLs: [dead, fine], list: "film")
        await lookups.settled()
        check(OutcomeEngine.askedLinks().isEmpty, "with no local engine running nothing is asked")
        engine.base = "http://127.0.0.1:45680"
        lookups.ask(nzbURLs: [dead, fine], list: "film")
        await lookups.settled()
        check(OutcomeEngine.askedLinks() == [[dead, fine]], "the list's usenet links are asked in one lookup")
        check(memory.verdict(forNZBURLs: [dead], now: now) == .dead && memory.verdict(forNZBURLs: [fine], now: now) == nil,
              "the engine's answer marks the dead row before anything is played")
        let sentServers = OutcomeEngine.sent("/nzb/outcomes").first.flatMap {
            (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["servers"] as? [String]
        } ?? []
        check(sentServers == ["nntps://news.example:563/1"], "the list's lookup names the saved providers")

        lookups.ask(nzbURLs: [dead, fine], list: "film")
        await lookups.settled()
        check(OutcomeEngine.askedLinks().count == 1, "the same list never asks twice for the same rows")
        lookups.ask(nzbURLs: [dead, fine, later], list: "film")
        await lookups.settled()
        check(OutcomeEngine.askedLinks().last == [later], "a row that arrives later is asked on its own")
        memory.engineAnswersStale(nzbURLs: [fine])
        lookups.ask(nzbURLs: [dead, fine, later], list: "film")
        await lookups.settled()
        check(OutcomeEngine.askedLinks().last == [fine], "a row a play attempt may have changed is asked again")
        lookups.ask(nzbURLs: [dead, fine], list: "next episode")
        await lookups.settled()
        check(OutcomeEngine.askedLinks().last == [dead, fine], "a new source list asks again")

        let capabilities = json(fixture["capabilities"] ?? [:])
        let replacement = String(repeating: "c", count: 64)
        OutcomeEngine.serve(capabilities: capabilities, lookupStatus: 200, lookupBody: Data(), byLink: true,
                            beforeLookupReply: { _ in
            memory.engineAnswersStale(nzbURLs: [dead])
            memory.recordOpened(nzbURLs: [dead], postHash: replacement)
        })
        lookups.ask(nzbURLs: [dead, later], list: "late answer")
        await lookups.settled()
        check(memory.verdict(forNZBURLs: [dead], now: now) == nil
              && memory.knownPostHashes(forNZBURLs: [dead]) == [replacement]
              && memory.staleEngineLinks().contains(UsenetReleaseMemory.linkKey(dead))
              && memory.verdict(forNZBURLs: [later], now: now) == .dead,
              "a pre-open reply cannot replace the current post identity or lose an unrelated answer")

        for reset in [false, true] {
            let started = Signal()
            let respond = DispatchSemaphore(value: 0)
            OutcomeEngine.serve(capabilities: capabilities, lookupStatus: 200, lookupBody: Data(), byLink: true,
                                beforeLookupReply: { count in
                if count == 1 {
                    started.send()
                    _ = respond.wait(timeout: .now() + 5)
                }
            })
            let list = reset ? "provider edit" : "second open"
            lookups.ask(nzbURLs: [dead], list: list)
            await signal(started, "the first lookup is held")
            let readsBefore = reads.all.count
            if reset {
                lookups.ask(nzbURLs: [fine], list: list)
                memory.clearDead()
            } else {
                memory.engineAnswersStale(nzbURLs: [dead])
                memory.recordOpened(nzbURLs: [dead], postHash: replacement)
            }
            lookups.ask(nzbURLs: [dead], list: list)
            lookups.ask(nzbURLs: [dead], list: list)
            respond.signal()
            await lookups.settled()
            check(OutcomeEngine.askedLinks() == [[dead], [dead]]
                  && memory.verdict(forNZBURLs: [dead], now: now) == .dead,
                  "exactly one fresh lookup for a held link after " + list)
            check(reads.all.count == readsBefore + 1, "a retired queued lookup cannot read replacement settings: " + list)
        }

        let key = UsenetReleaseMemory.linkKey(dead)
        let generation = memory.engineGeneration
        let first = memory.beginLookup(keys: [key], generation: generation)!
        let newer = memory.beginLookup(keys: [key], generation: generation)!
        memory.finishLookup(keys: [key], id: first)
        memory.applyEngineAnswers([.init(nzbURL: dead, postHash: replacement, verdict: .played,
                                         at: 1_796_990_000, expires: 1_799_582_000)], generation: generation, lookup: newer)
        memory.applyEngineAnswers([.init(nzbURL: dead, postHash: fixtureHash, verdict: .dead,
                                         at: 1_796_990_000, expires: 1_799_582_000)], generation: generation, lookup: first)
        check(memory.verdict(forNZBURLs: [dead], now: now) == .played &&
              memory.knownPostHashes(forNZBURLs: [dead]) == [replacement],
              "older overlapping lookup completion cannot retire or overwrite a newer answer")
        let addonRow = "https://addon.example/getnzb/own-servers.nzb?apikey=K"
        check(UsenetReleaseOutcomes.judgedLinks([(nzbURLs: [dead, fine], addonServers: []),
                                                 (nzbURLs: [addonRow], addonServers: ["nntps://u:p@addon.example:563/4"])])
              == [dead, fine],
              "a row with its own add-on servers is never asked: a create tries those servers first")
        check(memory.engineMarksMissing, "an engine that answered marks releases missing on every provider")

        let noProviders = UsenetReleaseLookups(memory: memory, endpoint: engineBase, servers: { [] }, session: session)
        let before = OutcomeEngine.askedLinks().count
        noProviders.ask(nzbURLs: [dead, fine], list: "no saved providers")
        await noProviders.settled()
        noProviders.ask(nzbURLs: [dead, fine], list: "no saved providers")
        await noProviders.settled()
        check(OutcomeEngine.askedLinks().count == before,
              "with no saved provider the engine is never asked (its book may hold another account's providers)")

        OutcomeEngine.serve(capabilities: json(["releaseOutcomes": ["version": 1]]), lookupStatus: 200,
                            lookupBody: Data(), byLink: true)
        lookups.ask(nzbURLs: [dead, fine], list: "older engine")
        await lookups.settled()
        lookups.ask(nzbURLs: [dead, fine], list: "older engine")
        await lookups.settled()
        check(OutcomeEngine.askedLinks().isEmpty && OutcomeEngine.sent("/nzb/capabilities").count == 1,
              "an engine without outcomes is checked once per list and never asked")
        check(!memory.engineMarksMissing, "an engine without outcomes never marks a release missing")
    }

    /// The account boundary forgets this device's memory and asks the running engine to forget its device-wide
    /// book, so the next account never reads what the previous one played or lost. The forget is owed, and saved,
    /// before the engine is asked. Until an engine confirms it, every lookup asks the engine to forget first and
    /// nothing the engine answers is taken, across a quit and across a second account change.
    static func accountBoundary(_ fixture: [String: Any]) async {
        let suite = "usenet-release-memory-tests"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        final class Count: @unchecked Sendable {
            let lock = NSLock()
            var value = 0
            func add() { lock.withLock { value += 1 } }
            var current: Int { lock.withLock { value } }
        }
        let forgot = Count()
        let owedWhenAsked = Count()
        let memory = UsenetReleaseMemory(defaults: defaults)
        let link = "https://indexer.example/getnzb/previous-account.nzb?apikey=K"
        let now = Date(timeIntervalSince1970: 1_796_990_060)
        memory.recordPlayed(nzbURLs: [link], postHash: nil, now: now)
        memory.applyEngineAnswers([.init(nzbURL: link, postHash: fixtureHash, verdict: .dead, at: 1_796_990_000,
                                         expires: 1_799_582_000)])
        let generation = memory.engineGeneration
        let confirming: UsenetReleaseMemory.EngineForget = {
            // A quit right now must still owe the forget: it is saved before the engine is asked.
            if UsenetReleaseMemory(defaults: UserDefaults(suiteName: suite)!).engineForgetOwed { owedWhenAsked.add() }
            forgot.add()
            return true
        }
        await memory.forgetAtAccountBoundary(engineForget: confirming)
        check(forgot.current == 1, "the account boundary asks the engine to forget its book")
        check(owedWhenAsked.current == 1, "the forget is saved as owed before the engine is asked")
        check(memory.verdict(forNZBURLs: [link], now: now) == nil && memory.recordCount == 0,
              "the account boundary forgets this device's marks and the engine's answers")
        check(memory.engineGeneration != generation, "every open list asks the engine again")
        check(!memory.engineForgetOwed && !UsenetReleaseMemory(defaults: defaults).engineForgetOwed,
              "a forget the engine confirmed is owed no more, after a restart too")

        // A quit or crash after the boundary, before any engine took the forget. This runner installs no engine
        // forget, so the boundary asks none.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OutcomeEngine.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let base = "http://127.0.0.1:45680"
        let servers = ["nntps://news.example:563/1"]
        let capabilities = json(fixture["capabilities"] ?? [:])
        let dead = "https://indexer.example/getnzb/dead-after-boundary.nzb?apikey=K"
        let own = "https://indexer.example/getnzb/played-by-this-owner.nzb?apikey=K"
        memory.forgetAtAccountBoundary()
        await memory.savesWritten()
        let relaunched = UsenetReleaseMemory(defaults: defaults)
        check(relaunched.engineForgetOwed, "a quit after the account boundary still owes the forget at the next launch")
        relaunched.applyEngineAnswers([.init(nzbURL: dead, postHash: fixtureHash, verdict: .dead, at: 1_796_990_000,
                                             expires: 1_799_582_000)], generation: relaunched.engineGeneration)
        check(relaunched.verdict(forNZBURLs: [dead], now: now) == nil,
              "while the forget is owed nothing the engine answers is taken")
        relaunched.recordPlayed(nzbURLs: [own], postHash: nil, now: now)
        check(relaunched.verdict(forNZBURLs: [own], now: now) == .played, "the current owner's own marks still read")

        // No engine runs, then one that refuses the forget, then one that takes it.
        final class Box: @unchecked Sendable { var base: String? }
        let engine = Box()
        let engineBase: @MainActor () -> String? = { engine.base }
        let savedServers: @Sendable () -> [String] = { servers }
        let lookups = UsenetReleaseLookups(memory: relaunched, endpoint: engineBase, servers: savedServers,
                                           session: session)
        OutcomeEngine.serve(capabilities: capabilities, lookupStatus: 200, lookupBody: Data(), byLink: true)
        lookups.ask(nzbURLs: [dead], list: "after the boundary")
        await lookups.settled()
        check(OutcomeEngine.sent("/nzb/outcomes/forget").isEmpty && OutcomeEngine.askedLinks().isEmpty
                && relaunched.engineForgetOwed,
              "with no engine running nothing is asked and the forget stays owed")
        engine.base = base
        OutcomeEngine.serve(capabilities: capabilities, lookupStatus: 200, lookupBody: Data(), byLink: true,
                            forgetStatus: 500)
        lookups.ask(nzbURLs: [dead], list: "after the boundary")
        await lookups.settled()
        check(OutcomeEngine.sent("/nzb/outcomes/forget").count == 1 && OutcomeEngine.askedLinks().isEmpty,
              "a lookup asks the engine to forget first, and asks nothing when it does not")
        check(relaunched.engineForgetOwed && UsenetReleaseMemory(defaults: defaults).engineForgetOwed
                && relaunched.verdict(forNZBURLs: [dead], now: now) == nil,
              "a failed forget keeps the debt, saved too, and nothing is taken")
        OutcomeEngine.serve(capabilities: capabilities, lookupStatus: 200, lookupBody: Data(), byLink: true)
        lookups.ask(nzbURLs: [dead], list: "after the boundary")
        await lookups.settled()
        check(OutcomeEngine.sent("/nzb/outcomes/forget").count == 1 && OutcomeEngine.askedLinks() == [[dead]],
              "once an engine runs, the lookup asks it to forget the previous account's book first, then asks")
        check(!relaunched.engineForgetOwed && !UsenetReleaseMemory(defaults: defaults).engineForgetOwed,
              "the confirmed forget clears the debt, saved too")
        check(relaunched.verdict(forNZBURLs: [dead], now: now) == .dead, "and then the engine's answer is taken")

        // An engine without release outcomes keeps no book this app reads: it is never asked to forget, and the
        // debt waits for an engine that has them.
        relaunched.forgetAtAccountBoundary()
        OutcomeEngine.serve(capabilities: json(["releaseOutcomes": ["version": 1]]), lookupStatus: 200,
                            lookupBody: Data(), byLink: true)
        let older = await UsenetReleaseOutcomes.ask(nzbURLs: [dead], base: base, servers: servers, memory: relaunched,
                                                    session: session, generation: relaunched.engineGeneration)
        check(older == .notAdvertised && OutcomeEngine.sent("/nzb/outcomes/forget").isEmpty
                && OutcomeEngine.askedLinks().isEmpty && relaunched.engineForgetOwed,
              "an engine without release outcomes is not asked to forget, and the forget stays owed")

        // A lookup that starts while the boundary's forget is still running. Each engine forget here waits on a
        // latched gate, so a boundary that asks the engine twice gets through the second ask too and fails named
        // checks instead of hanging the runner.
        let firstAsked = Signal()
        let firstRelease = Gate()
        let slowFirst: UsenetReleaseMemory.EngineForget = {
            firstAsked.send()
            await firstRelease.wait()
            return true
        }
        let first = Task { await relaunched.forgetAtAccountBoundary(engineForget: slowFirst) }
        await signal(firstAsked, "the first account change asks the engine to forget")
        OutcomeEngine.serve(capabilities: capabilities, lookupStatus: 200, lookupBody: Data(), byLink: true,
                            forgetStatus: 500)
        let during = await UsenetReleaseOutcomes.ask(nzbURLs: [dead], base: base, servers: servers, memory: relaunched,
                                                     session: session, generation: relaunched.engineGeneration)
        check(during == .failed && OutcomeEngine.askedLinks().isEmpty
                && relaunched.verdict(forNZBURLs: [dead], now: now) == nil,
              "a lookup that starts while the forget runs asks and takes nothing until a forget is confirmed")

        // A second account change while the first one's forget still runs, and no engine takes its own.
        await relaunched.forgetAtAccountBoundary(engineForget: { false })
        firstRelease.release()
        await first.value
        check(relaunched.engineForgetOwed && UsenetReleaseMemory(defaults: defaults).engineForgetOwed,
              "the first of two quick account changes confirming its forget does not pay the second one's")

        // A lookup pays the debt while the boundary's own forget runs. The boundary's confirmation after that
        // changes nothing: the debt is cleared once.
        let thirdAsked = Signal()
        let thirdRelease = Gate()
        let slowThird: UsenetReleaseMemory.EngineForget = {
            thirdAsked.send()
            await thirdRelease.wait()
            return true
        }
        let third = Task { await relaunched.forgetAtAccountBoundary(engineForget: slowThird) }
        await signal(thirdAsked, "the third account change asks the engine to forget")
        OutcomeEngine.serve(capabilities: capabilities, lookupStatus: 200, lookupBody: Data(), byLink: true)
        _ = await UsenetReleaseOutcomes.ask(nzbURLs: [dead], base: base, servers: servers, memory: relaunched,
                                            session: session, generation: relaunched.engineGeneration)
        check(OutcomeEngine.sent("/nzb/outcomes/forget").count == 1 && !relaunched.engineForgetOwed
                && relaunched.verdict(forNZBURLs: [dead], now: now) == .dead,
              "a lookup during the boundary's forget pays the debt itself, then asks and takes the answer")
        let settled = relaunched.revision
        thirdRelease.release()
        await third.value
        check(relaunched.revision == settled && !relaunched.engineForgetOwed
                && relaunched.verdict(forNZBURLs: [dead], now: now) == .dead,
              "the boundary's own confirmation after that changes nothing: the debt is cleared once")
        check(!UsenetReleaseMemory(defaults: defaults).engineForgetOwed, "and it stays cleared after a restart")

        // The previous owner's creates and streams are closed before the forget is owed, and the engine is asked to
        // forget only once it took each of their cancels: nothing that owner started lands in the book after it.
        let steps = Steps()
        let cancelsTaken = Gate()
        let settling = Signal()
        let retire: @Sendable () -> Void = {
            steps.add(relaunched.engineForgetOwed ? "retire after owing" : "retire")
        }
        let settle: @Sendable () async -> Void = {
            steps.add("settle")
            settling.send()
            await cancelsTaken.wait()
            steps.add("settled")
        }
        let recording: UsenetReleaseMemory.EngineForget = {
            steps.add("forget")
            return true
        }
        let ordered = Task {
            await relaunched.forgetAtAccountBoundary(engineForget: recording, retire: retire, settle: settle)
        }
        await signal(settling, "the account boundary waits for the cancels of the operations it closed")
        check(steps.all == ["retire", "settle"] && relaunched.engineForgetOwed,
              "the account boundary closes every operation before it owes the forget, then waits for their cancels")
        OutcomeEngine.serve(capabilities: capabilities, lookupStatus: 200, lookupBody: Data(), byLink: true)
        let waiting = Task {
            await UsenetReleaseOutcomes.ask(nzbURLs: [dead], base: base, servers: servers, memory: relaunched,
                                            session: session, generation: relaunched.engineGeneration, settle: settle)
        }
        await signal(settling, "a lookup that finds the forget owed waits for the same cancels")
        check(OutcomeEngine.sent("/nzb/outcomes/forget").isEmpty && !steps.all.contains("forget")
                && relaunched.engineForgetOwed,
              "nothing asks the engine to forget while a cancel of the previous owner is still on its way")
        cancelsTaken.release()
        await ordered.value
        _ = await waiting.value
        let done = steps.all
        let forgotAfter = done.firstIndex(of: "forget").map { forgot in
            done.firstIndex(of: "settled").map { $0 < forgot } ?? false
        } ?? false
        check(forgotAfter && !relaunched.engineForgetOwed,
              "once the engine took every cancel it is asked to forget, and the debt is paid")
        await relaunched.savesWritten()
        await memory.savesWritten()
    }

    /// The viewer's "Forget remembered releases" with a forget owed since an account boundary: once the engine
    /// confirms, the debt read before it was asked is paid (once, as a lookup pays it), so the lists take its answers
    /// again; a refused forget and a newer boundary's debt stay owed.
    static func settingsForget(_ fixture: [String: Any]) async {
        let suite = "usenet-release-memory-tests.settings-forget"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OutcomeEngine.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let base = "http://127.0.0.1:45680"
        let capabilities = json(fixture["capabilities"] ?? [:])
        let link = "https://indexer.example/getnzb/dead-after-settings-forget.nzb?apikey=K"
        let now = Date(timeIntervalSince1970: 1_796_990_060)
        let dead = UsenetReleaseMemory.EngineAnswer(nzbURL: link, postHash: fixtureHash, verdict: .dead,
                                                    at: 1_796_990_000, expires: 1_799_582_000)
        let memory = UsenetReleaseMemory(defaults: defaults)
        await memory.forgetAtAccountBoundary(engineForget: { false })
        check(memory.engineForgetOwed, "an account boundary no engine confirmed owes the forget")

        OutcomeEngine.serve(capabilities: capabilities, lookupStatus: 200, lookupBody: Data(), forgetStatus: 500)
        let refused = await UsenetReleaseOutcomes.forgetOnEngine(base: base, memory: memory, session: session)
        check(!refused && memory.engineForgetOwed, "a forget from settings the engine refuses pays nothing")

        OutcomeEngine.serve(capabilities: capabilities, lookupStatus: 200, lookupBody: Data())
        let generation = memory.engineGeneration
        let forgot = await UsenetReleaseOutcomes.forgetOnEngine(base: base, memory: memory, session: session)
        check(forgot && OutcomeEngine.sent("/nzb/outcomes/forget").count == 1 && memory.engineGeneration != generation,
              "a forget from settings asks the engine once, and the open lists ask it again")
        check(!memory.engineForgetOwed && !UsenetReleaseMemory(defaults: defaults).engineForgetOwed,
              "a forget from settings the engine confirmed pays the debt owed when it was asked, saved too")
        memory.applyEngineAnswers([dead], generation: memory.engineGeneration)
        check(memory.verdict(forNZBURLs: [link], now: now) == .dead,
              "after a confirmed forget from settings the engine's answers are taken again")

        // A newer account boundary while the engine forgets owes a forget of its own.
        OutcomeEngine.serve(capabilities: capabilities, lookupStatus: 200, lookupBody: Data(),
                            whileForgetting: {
            memory.forgetAtAccountBoundary()
            memory.recordPlayed(nzbURLs: [link], postHash: nil)
        })
        let raced = await UsenetReleaseOutcomes.forgetOnEngine(base: base, memory: memory, session: session)
        check(raced && memory.engineForgetOwed && UsenetReleaseMemory(defaults: defaults).engineForgetOwed,
              "a forget from settings asked before a newer account boundary never pays that boundary's debt")
        check(memory.verdict(forNZBURLs: [link]) == .played,
              "an older Settings reply cannot erase a new account's play")
        let staleStart = await UsenetReleaseOutcomes.forgetOnEngine(base: base, memory: memory, generation: generation,
                                                                    session: session)
        check(!staleStart && OutcomeEngine.sent("/nzb/outcomes/forget").count == 1 && memory.engineForgetOwed,
              "a queued Settings action cannot forget a new account's book")
        await memory.savesWritten()
    }

    /// The production account boundary as `DevicePlaybackMemory` calls it (`forgetAtAccountBoundary()`), with the
    /// operation retirement and engine forget the app installs at launch: every operation of the previous owner is
    /// closed before the forget is owed, and the installed engine forget is asked only once the installed settle
    /// returned, that is once the engine took every cancel. The hooks stay installed for the rest of the process.
    static func installedBoundary() async {
        let suite = "usenet-release-memory-tests.installed-boundary"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = UsenetReleaseMemory(defaults: defaults)
        let steps = Steps()
        let cancelsTaken = Gate()
        let settling = Signal()
        let forgetting = Signal()
        let retire: @Sendable () -> Void = {
            steps.add(memory.engineForgetOwed ? "retire after owing" : "retire")
        }
        let settle: @Sendable () async -> Void = {
            steps.add("settle")
            settling.send()
            await cancelsTaken.wait()
            steps.add("settled")
        }
        let forget: UsenetReleaseMemory.EngineForget = {
            steps.add("forget")
            forgetting.send()
            return true
        }
        UsenetReleaseMemory.installOperationRetirement(retire: retire, settle: settle)
        UsenetReleaseMemory.installEngineForget(forget)

        memory.forgetAtAccountBoundary()
        check(steps.all.first == "retire" && memory.engineForgetOwed,
              "the installed boundary closes every operation of the previous owner before it owes the forget")
        let waited = await signal(settling, "the installed boundary waits for the cancels of the operations it closed")
        check(waited && !steps.all.contains("forget") && memory.engineForgetOwed,
              "the installed boundary asks nothing while a cancel of the previous owner is still on its way")
        cancelsTaken.release()
        let asked = await signal(forgetting, "the installed boundary asks the engine to forget")
        let paid = await eventually { !memory.engineForgetOwed }
        check(asked && paid && steps.all == ["retire", "settle", "settled", "forget"],
              "once the engine took every cancel the installed boundary asks it to forget, and the debt is paid")
        await memory.savesWritten()
    }
}

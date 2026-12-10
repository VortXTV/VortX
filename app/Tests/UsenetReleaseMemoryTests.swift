// Usenet release memory: the fixed failure vocabulary, the release report an engine that advertises it returns
// with every create, the per-device memory with its dead and played lifetimes, and clearing dead verdicts when
// a provider is added or changed. No app, network, provider account or saved app data: the memory runs on its
// own defaults suite, removed again by the runner.
// Run from repository root: bash scripts/test-usenet-release-memory.sh

import Foundation

private let hashA = String(repeating: "a1", count: 32)
private let hashB = String(repeating: "b2", count: 32)
private let capabilitiesV1 = #"{"version":1,"raw":true,"multipartYenc":true,"checksumsRequired":true,"archives":["rar4-store","rar5-store","7z-copy"],"operationCancellation":true,"operationIdFormat":"uuid","selection":{"fileIdx":true,"fileMustInclude":true,"episode":true,"fileIdxOrder":"nzb-media-or-archive-entry-order","regexSyntax":"bare-or-js-ims"}"#

/// Serves one capabilities answer and one create answer per test, from the injected local session only.
private final class FakeEngine: URLProtocol, @unchecked Sendable {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var capabilities = ""
        var createStatus = 200
        var createBody = ""
    }
    private static let state = State()
    static func serve(capabilities: String, createStatus: Int, createBody: String) {
        state.lock.withLock {
            state.capabilities = capabilities
            state.createStatus = createStatus
            state.createBody = createBody
        }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let (status, body): (Int, String) = Self.state.lock.withLock {
            switch path {
            case "/nzb/capabilities": return (200, Self.state.capabilities)
            case "/nzb/create": return (Self.state.createStatus, Self.state.createBody)
            default: return (204, "")
            }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UsenetNodeClient.ReleaseReport] = []
    func append(_ report: UsenetNodeClient.ReleaseReport) { lock.withLock { values.append(report) } }
    var all: [UsenetNodeClient.ReleaseReport] { lock.withLock { values } }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func raise() { lock.withLock { raised = true } }
    var isRaised: Bool { lock.withLock { raised } }
}

@main @MainActor
private enum UsenetReleaseMemoryTests {
    static var failures = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { print("PASS: \(name)") } else { failures += 1; print("FAIL: \(name)") }
    }

    static func main() async throws {
        vocabulary()
        reportParsing()
        await wire()
        await memory()
        resolverOutcomes()
        providerChanges()
        await backgroundChangeWhileMainReads()
        if failures > 0 {
            print("\(failures) usenet release memory check(s) failed")
            exit(1)
        }
        print("Usenet release memory checks passed")
    }

    static func vocabulary() {
        check(UsenetNodeClient.isNativeReason("missing_on_all_providers"),
              "the missing-on-every-provider code is in the fixed vocabulary")
        check(UsenetLocalFailure(reason: "http_502_missing_on_all_providers") == .missingOnAllProviders,
              "the missing-on-every-provider code has its own failure kind")
        check(UsenetLocalFailure(reason: "http_502_provider_unavailable") == .providersCouldNotFetch,
              "provider_unavailable keeps its own meaning")
        check(UsenetLocalFailure(reason: "http_502_article_missing") == .incomplete,
              "a single missing article stays an incomplete release")
        let message = UsenetFailureMessage.forLocalReason("http_502_missing_on_all_providers") ?? ""
        check(message.contains("any of your usenet providers") && !message.lowercased().contains("engine"),
              "the viewer copy is plain and never names an engine")
        check(UsenetLocalFailure.cloudCanRecover("http_502_missing_on_all_providers"),
              "TorBox may still fetch a release missing on the viewer's own providers")
        check(!UsenetLocalFailure.cloudCanRecover("http_502_nzb_indexer_error"),
              "an indexer refusal is still never sent to TorBox")
    }

    static func reportParsing() {
        let advertised = capabilitiesV1 + #","releaseOutcomes":{"version":1}}"#
        check(UsenetNodeClient.advertisesReleaseOutcomes(Data(advertised.utf8)),
              "version 1 release outcomes are read")
        check(!UsenetNodeClient.advertisesReleaseOutcomes(Data((capabilitiesV1 + "}").utf8)),
              "an engine without the field is not asked for release reports")
        check(!UsenetNodeClient.advertisesReleaseOutcomes(Data((capabilitiesV1 + #","releaseOutcomes":{"version":2}}"#).utf8)),
              "an unknown release outcome version is ignored")
        check(!UsenetNodeClient.advertisesReleaseOutcomes(Data((capabilitiesV1 + #","releaseOutcomes":true}"#).utf8)),
              "a release outcome field of the wrong shape is ignored")

        let opened = UsenetNodeClient.releaseReport(statusCode: 200,
            body: Data(#"{"key":"abc","postHash":"\#(hashA)","releaseVerdict":"played"}"#.utf8))
        check(opened == .init(postHash: hashA, remembered: .played, missingOnAllProviders: false, opened: true),
              "a successful create returns the post hash and the remembered verdict")
        let missing = UsenetNodeClient.releaseReport(statusCode: 502,
            body: Data(#"{"error":"missing_on_all_providers","postHash":"\#(hashB)"}"#.utf8))
        check(missing == .init(postHash: hashB, remembered: nil, missingOnAllProviders: true, opened: false),
              "a release missing on every provider reports its hash")
        let remembered = UsenetNodeClient.releaseReport(statusCode: 502,
            body: Data(#"{"error":"missing_on_all_providers","postHash":"\#(hashB)","releaseVerdict":"dead"}"#.utf8))
        check(remembered.remembered == .dead, "a remembered dead verdict is read")
        for bad in [String(hashA.dropLast()), hashA.uppercased(), hashA + "0", "../" + hashA.dropFirst(3)] {
            let report = UsenetNodeClient.releaseReport(statusCode: 200,
                body: Data(#"{"key":"abc","postHash":"\#(bad)","releaseVerdict":"maybe"}"#.utf8))
            check(report.postHash == nil && report.remembered == nil, "a malformed hash or verdict is dropped (\(bad.count))")
        }
        let timeout = UsenetNodeClient.releaseReport(statusCode: 504,
            body: Data(#"{"error":"provider_timeout","postHash":"\#(hashA)"}"#.utf8))
        let refused = UsenetNodeClient.releaseReport(statusCode: 502, body: Data(#"{"error":"nzb_indexer_error"}"#.utf8))
        check(!timeout.missingOnAllProviders && !refused.missingOnAllProviders,
              "a provider timeout or an indexer refusal is never a missing release")
        typealias Report = UsenetNodeClient.ReleaseReport
        check(Report.deadAcrossAttempts([missing, remembered]), "every route missing the release makes it dead")
        check(!Report.deadAcrossAttempts([missing, timeout]), "one route that timed out keeps the release alive")
        check(!Report.deadAcrossAttempts([missing, nil]), "a route without a report keeps the release alive")
        check(!Report.deadAcrossAttempts([]), "no attempt is never a dead release")
        check(!Report.deadAcrossAttempts([refused]), "an indexer refusal never records dead")
    }

    static func wire() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeEngine.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let advertised = capabilitiesV1 + #","releaseOutcomes":{"version":1}}"#
        func create(_ reports: Reports) async throws -> UsenetNodeClient.CreatedStream {
            try await UsenetNodeClient.createStream(
                base: "http://127.0.0.1:45679", nzbURLs: ["https://nzb.example/one.nzb"],
                servers: ["nntps://user:pass@news.example:563/4"], session: session, timeout: 2,
                onRelease: { reports.append($0) }, ownerIsCurrent: { true })
        }

        FakeEngine.serve(capabilities: advertised, createStatus: 200,
                         createBody: #"{"key":"0123456789abcdef0123456789abcdef","postHash":"\#(hashA)"}"#)
        let openedReports = Reports()
        if let created = try? await create(openedReports) { created.lease?.close() }
        check(openedReports.all == [.init(postHash: hashA, remembered: nil, missingOnAllProviders: false, opened: true)],
              "a create on an engine that advertises release outcomes reports the post hash")

        FakeEngine.serve(capabilities: advertised, createStatus: 502,
                         createBody: #"{"error":"missing_on_all_providers","postHash":"\#(hashB)"}"#)
        let missingReports = Reports()
        var thrown: Error?
        do { _ = try await create(missingReports) } catch { thrown = error }
        check((thrown as? UsenetNodeClient.ClientError) == .nativeFailed(502, "missing_on_all_providers"),
              "a release missing on every provider fails with its fixed code")
        check(missingReports.all.first?.missingOnAllProviders == true && missingReports.all.first?.postHash == hashB,
              "the failed create still reports the post hash")

        FakeEngine.serve(capabilities: capabilitiesV1 + "}", createStatus: 200,
                         createBody: #"{"key":"0123456789abcdef0123456789abcdef","postHash":"\#(hashA)"}"#)
        let olderReports = Reports()
        if let created = try? await create(olderReports) { created.lease?.close() }
        check(olderReports.all.isEmpty, "an engine that does not advertise release outcomes is never read for them")
    }

    static func memory() async {
        let suite = "usenet-release-memory-tests"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let day: TimeInterval = 86_400
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let first = "https://indexer-one.example/api?t=get&id=1&apikey=SECRET-ONE"
        let second = "https://indexer-two.example/getnzb/xyz.nzb?r=SECRET-TWO"
        let third = "https://indexer-three.example/nzb/3"

        let memory = UsenetReleaseMemory(defaults: defaults)
        check(memory.verdict(forNZBURLs: [first], now: start) == nil, "nothing is remembered at first")
        memory.recordDead(nzbURLs: [first], postHash: hashA, now: start)
        check(memory.verdict(forNZBURLs: [first], now: start) == .dead, "a release missing everywhere is remembered dead")
        memory.link(nzbURLs: [second], postHash: hashA, now: start)
        check(memory.verdict(forNZBURLs: [second], now: start) == .dead,
              "a second indexer's link to the same post shares the dead verdict")
        check(memory.verdict(forNZBURLs: [third], now: start) == nil, "another release is unaffected")

        await memory.savesWritten()
        let restarted = UsenetReleaseMemory(defaults: defaults)
        check(restarted.verdict(forNZBURLs: [second], now: start.addingTimeInterval(day)) == .dead,
              "the verdict survives an app restart")
        check(restarted.verdict(forNZBURLs: [first], now: start.addingTimeInterval(29 * day)) == .dead,
              "a dead verdict lasts 29 days")
        check(restarted.verdict(forNZBURLs: [first], now: start.addingTimeInterval(31 * day)) == nil,
              "a dead verdict is gone after 30 days")

        restarted.recordPlayed(nzbURLs: [third], postHash: nil, now: start)
        check(restarted.verdict(forNZBURLs: [third], now: start.addingTimeInterval(13 * day)) == .played,
              "a played release is marked for 13 days")
        check(restarted.verdict(forNZBURLs: [third], now: start.addingTimeInterval(15 * day)) == nil,
              "a played mark is gone after 14 days")

        restarted.recordOpened(nzbURLs: [second], postHash: hashA, now: start.addingTimeInterval(60))
        check(restarted.verdict(forNZBURLs: [first], now: start.addingTimeInterval(120)) == nil,
              "a release that opened again is no longer dead")
        restarted.recordDead(nzbURLs: [first], postHash: hashA, now: start.addingTimeInterval(180))
        restarted.recordPlayed(nzbURLs: [second], postHash: nil, now: start.addingTimeInterval(240))
        check(restarted.verdict(forNZBURLs: [first], now: start.addingTimeInterval(300)) == .played,
              "the newest outcome for a post wins, through either link")

        restarted.recordDead(nzbURLs: [first], postHash: hashA, now: start.addingTimeInterval(360))
        restarted.recordPlayed(nzbURLs: [third], postHash: nil, now: start.addingTimeInterval(360))
        let before = restarted.revision
        restarted.clearDead()
        check(restarted.verdict(forNZBURLs: [first], now: start.addingTimeInterval(400)) == nil
              && restarted.verdict(forNZBURLs: [third], now: start.addingTimeInterval(400)) == .played
              && restarted.revision != before,
              "clearing dead verdicts keeps played marks")
        await restarted.savesWritten()
        check(UsenetReleaseMemory(defaults: defaults).verdict(forNZBURLs: [first], now: start.addingTimeInterval(400)) == nil,
              "cleared verdicts stay cleared after a restart")

        let saved = defaults.dictionaryRepresentation().values.map { "\($0)" }.joined()
            + String(decoding: defaults.data(forKey: UsenetReleaseMemory.storeKey) ?? Data(), as: UTF8.self)
        check(!saved.contains("SECRET") && !saved.contains("indexer-one") && !saved.contains("indexer-two"),
              "no NZB link or indexer key is ever saved")

        restarted.forgetAll()
        await restarted.savesWritten()
        check(restarted.verdict(forNZBURLs: [third], now: start.addingTimeInterval(400)) == nil
              && defaults.data(forKey: UsenetReleaseMemory.storeKey) == nil,
              "forgetting remembered releases removes everything")

        for index in 0..<(UsenetReleaseMemory.capacity + 50) {
            restarted.recordDead(nzbURLs: ["https://indexer.example/nzb/\(index)"], postHash: nil,
                                 now: start.addingTimeInterval(TimeInterval(index)))
        }
        await restarted.savesWritten()
        let capped = UsenetReleaseMemory(defaults: defaults)
        let last = UsenetReleaseMemory.capacity + 49
        check(capped.verdict(forNZBURLs: ["https://indexer.example/nzb/\(last)"], now: start.addingTimeInterval(day)) == .dead
              && capped.verdict(forNZBURLs: ["https://indexer.example/nzb/0"], now: start.addingTimeInterval(day)) == nil
              && capped.recordCount <= UsenetReleaseMemory.capacity,
              "the memory keeps the newest releases within its capacity")

        let empty = UsenetReleaseMemory.Snapshot.empty
        check(empty.verdict(forNZBURLs: [first], now: start) == nil && empty.isEmpty, "an empty snapshot remembers nothing")
        let later = start.addingTimeInterval(2 * day)
        capped.recordDead(nzbURLs: [first], postHash: hashB, now: later)
        let snapshot = capped.snapshot()
        check(snapshot.verdict(forNZBURLs: [first], now: later) == .dead && !snapshot.isEmpty,
              "a captured snapshot answers the same as the memory")
    }

    /// The routed resolver's actual rule for what one resolve teaches the memory.
    static func resolverOutcomes() {
        let suite = "usenet-release-memory-tests"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = UsenetReleaseMemory(defaults: defaults)
        let link = ["https://indexer.example/api?t=get&id=7&apikey=KEY"]
        typealias Report = UsenetNodeClient.ReleaseReport
        let missing = Report(postHash: hashA, remembered: nil, missingOnAllProviders: true, opened: false)
        let timedOut = Report(postHash: hashA, remembered: nil, missingOnAllProviders: false, opened: false)
        let opened = Report(postHash: hashA, remembered: nil, missingOnAllProviders: false, opened: true)
        let playedBefore = Report(postHash: hashA, remembered: .played, missingOnAllProviders: false, opened: true)

        UsenetLocalResolver.rememberRelease(nzbURLs: link, attempts: [nil, nil], opened: false, excluding: [], memory: memory)
        check(memory.recordCount == 0, "an engine without release reports teaches the memory nothing")
        UsenetLocalResolver.rememberRelease(nzbURLs: link, attempts: [missing, timedOut], opened: false, excluding: [], memory: memory)
        check(memory.verdict(forNZBURLs: link) == nil, "a route that timed out keeps the release off the dead list")
        UsenetLocalResolver.rememberRelease(nzbURLs: link, attempts: [missing], opened: false, excluding: [.addonNNTP], memory: memory)
        check(memory.verdict(forNZBURLs: link) == nil, "a resolve that skipped a route never records dead")
        UsenetLocalResolver.rememberRelease(nzbURLs: link, attempts: [missing, missing], opened: false, excluding: [], memory: memory)
        check(memory.verdict(forNZBURLs: link) == .dead, "every route missing the release records it dead")
        UsenetLocalResolver.rememberRelease(nzbURLs: link, attempts: [missing, opened], opened: true, excluding: [], memory: memory)
        check(memory.verdict(forNZBURLs: link) == nil, "a release that opened on a later route is no longer dead")
        UsenetLocalResolver.rememberRelease(nzbURLs: link, attempts: [playedBefore], opened: true, excluding: [], memory: memory)
        check(memory.verdict(forNZBURLs: link) == .played, "the engine's stored played verdict is kept")
    }

    /// The Beta 10 Apple TV launch freeze, in this memory's shape. The routed resolver records outcomes off the
    /// main thread while the main thread reads the memory for every source row, and the settings sync observes
    /// UserDefaults changes on the main queue, so a save posts a notification the writing thread waits on until
    /// main runs it. A save made while holding the memory's lock would therefore wait for a main thread that is
    /// itself waiting for that lock. A deadlock never returns, so a watchdog thread reports it and ends the run.
    static func backgroundChangeWhileMainReads() async {
        let suite = "usenet-release-memory-tests"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let memory = UsenetReleaseMemory(defaults: defaults)
        let link = ["https://indexer.example/api?t=get&id=background&apikey=KEY"]
        let settingsSync = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in }
        let finished = Flag()
        let watchdog = Thread {
            Thread.sleep(forTimeInterval: 15)
            guard !finished.isRaised else { return }
            print("FAIL: a change made off the main thread finishes while the main thread reads the memory (deadlock)")
            exit(1)
        }
        watchdog.start()
        DispatchQueue.global(qos: .userInitiated).async {
            memory.recordDead(nzbURLs: link, postHash: nil)
            finished.raise()
        }
        // The main thread keeps reading, as a redrawing source list does, without ever running its queue.
        let deadline = Date().addingTimeInterval(10)
        while !finished.isRaised, Date() < deadline { _ = memory.verdict(forNZBURLs: link) }
        check(finished.isRaised, "a change made off the main thread finishes while the main thread reads the memory")
        check(memory.verdict(forNZBURLs: link) == .dead, "the change made off the main thread is remembered")
        // Suspending lets the main queue run what the save posted, so the save finishes before the suite goes.
        await memory.savesWritten()
        check(UsenetReleaseMemory(defaults: defaults).verdict(forNZBURLs: link) == .dead,
              "the change made off the main thread is saved")
        NotificationCenter.default.removeObserver(settingsSync)
        defaults.removePersistentDomain(forName: suite)
    }

    static func providerChanges() {
        typealias Memory = UsenetReleaseMemory
        let main = Memory.providerIdentity(host: "news.example.com", port: 563, username: "me", useSSL: true)
        let backup = Memory.providerIdentity(host: "Bulk.Example.NET", port: 119, username: "me", useSSL: false)
        check(Memory.providerIdentity(host: "NEWS.example.com ", port: 563, username: "me", useSSL: true) == main,
              "a provider identity ignores host case and spaces")
        check(Memory.providersAddedOrChanged(previous: [main], current: [main, backup]), "adding a provider is a change")
        check(Memory.providersAddedOrChanged(previous: [main],
              current: [Memory.providerIdentity(host: "news.example.com", port: 443, username: "me", useSSL: true)]),
              "editing a provider is a change")
        check(!Memory.providersAddedOrChanged(previous: [main, backup], current: [backup, main]),
              "reordering providers is not a change")
        check(!Memory.providersAddedOrChanged(previous: [main, backup], current: [main]),
              "removing a provider is not an addition")
        check(Memory.providersAddedOrChanged(previous: [], current: [main]), "the first provider is an addition")
    }
}

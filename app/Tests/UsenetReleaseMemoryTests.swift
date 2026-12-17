// Usenet release memory: the fixed failure vocabulary, the release report an engine that advertises it returns
// with every create, the per-device memory with its dead and played lifetimes, and clearing dead verdicts when
// a provider is added or changed. No app, network, provider account or saved app data: each check runs the
// memory on a defaults suite of its own, so a save another check left queued never lands in it, and removes it
// again (the runner removes any a late save brought back).
// Run from repository root: bash scripts/test-usenet-release-memory.sh

import Foundation
import os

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
        await firstFrameOutcomes()
        await firstResetSnapshot()
        await resolverOutcomes()
        await engineAndDevice()
        await partialLoad()
        notes()
        providerChanges()
        await backgroundChangeWhileMainReads()
        if failures > 0 {
            print("\(failures) usenet release memory check(s) failed")
            exit(1)
        }
        print("Usenet release memory checks passed")
    }

    static func vocabulary() {
        let missing = UsenetNodeClient.missingOnEveryProviderCode
        check(missing == "missing_on_every_provider", "the missing code is the engine's")
        check(UsenetNodeClient.isNativeReason(missing), "the missing-on-every-provider code is in the fixed vocabulary")
        check(UsenetLocalFailure(reason: "http_502_\(missing)") == .missingOnEveryProvider,
              "the missing-on-every-provider code has its own failure kind")
        check(UsenetLocalFailure(reason: "http_502_provider_unavailable") == .providersCouldNotFetch,
              "provider_unavailable keeps its own meaning")
        check(UsenetLocalFailure(reason: "http_502_article_missing") == .incomplete,
              "a single missing article stays an incomplete release")
        let message = UsenetFailureMessage.forLocalReason("http_502_\(missing)") ?? ""
        check(message.contains("any of your usenet providers") && !message.lowercased().contains("engine"),
              "the viewer copy is plain and never names an engine")
        check(UsenetLocalFailure.cloudCanRecover("http_502_\(missing)"),
              "TorBox may still fetch a release missing on the viewer's own providers")
        check(!UsenetLocalFailure.cloudCanRecover("http_502_nzb_indexer_error"),
              "an indexer refusal is still never sent to TorBox")
    }

    static func reportParsing() {
        let advertised = capabilitiesV1 + #","outcomes":{"version":2}}"#
        check(UsenetNodeClient.advertisesReleaseOutcomes(Data(advertised.utf8)),
              "version 2 release outcomes are read")
        check(!UsenetNodeClient.advertisesReleaseOutcomes(Data((capabilitiesV1 + "}").utf8)),
              "an engine without the field is not asked for release reports")
        check(!UsenetNodeClient.advertisesReleaseOutcomes(Data((capabilitiesV1 + #","outcomes":{"version":1}}"#).utf8)),
              "an unknown release outcome version is ignored")
        check(!UsenetNodeClient.advertisesReleaseOutcomes(Data((capabilitiesV1 + #","outcomes":true}"#).utf8)),
              "a release outcome field of the wrong shape is ignored")
        check(!UsenetNodeClient.advertisesReleaseOutcomes(Data((capabilitiesV1 + #","releaseOutcomes":{"version":1}}"#).utf8)),
              "the old guessed field is not read")

        let opened = UsenetNodeClient.releaseReport(statusCode: 200,
            body: Data(#"{"key":"abc","postHash":"\#(hashA)"}"#.utf8))
        check(opened == .init(postHash: hashA, missingOnEveryProvider: false, opened: true),
              "a successful create returns the post hash")
        let missing = UsenetNodeClient.releaseReport(statusCode: 502,
            body: Data(#"{"error":"missing_on_every_provider","postHash":"\#(hashB)"}"#.utf8))
        check(missing == .init(postHash: hashB, missingOnEveryProvider: true, opened: false),
              "a release missing on every provider reports its hash")
        for bad in [String(hashA.dropLast()), hashA.uppercased(), hashA + "0", "../" + hashA.dropFirst(3)] {
            let report = UsenetNodeClient.releaseReport(statusCode: 200,
                body: Data(#"{"key":"abc","postHash":"\#(bad)"}"#.utf8))
            check(report.postHash == nil, "a malformed hash is dropped (\(bad.count))")
        }
        let timeout = UsenetNodeClient.releaseReport(statusCode: 504,
            body: Data(#"{"error":"provider_timeout","postHash":"\#(hashA)"}"#.utf8))
        let refused = UsenetNodeClient.releaseReport(statusCode: 502, body: Data(#"{"error":"nzb_indexer_error"}"#.utf8))
        let guessed = UsenetNodeClient.releaseReport(statusCode: 502, body: Data(#"{"error":"missing_on_all_providers"}"#.utf8))
        check(!timeout.missingOnEveryProvider && !refused.missingOnEveryProvider && !guessed.missingOnEveryProvider,
              "a provider timeout, an indexer refusal or another code is never a missing release")
    }

    static func wire() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeEngine.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let advertised = capabilitiesV1 + #","outcomes":{"version":2}}"#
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
        check(openedReports.all == [.init(postHash: hashA, missingOnEveryProvider: false, opened: true)],
              "a create on an engine that advertises release outcomes reports the post hash")

        FakeEngine.serve(capabilities: advertised, createStatus: 502,
                         createBody: #"{"error":"missing_on_every_provider","postHash":"\#(hashB)"}"#)
        let missingReports = Reports()
        var thrown: Error?
        do { _ = try await create(missingReports) } catch { thrown = error }
        check((thrown as? UsenetNodeClient.ClientError) == .nativeFailed(502, "missing_on_every_provider"),
              "a release missing on every provider fails with its fixed code")
        check(missingReports.all.first?.missingOnEveryProvider == true && missingReports.all.first?.postHash == hashB,
              "the failed create still reports the post hash")

        FakeEngine.serve(capabilities: capabilitiesV1 + "}", createStatus: 200,
                         createBody: #"{"key":"0123456789abcdef0123456789abcdef","postHash":"\#(hashA)"}"#)
        let olderReports = Reports()
        if let created = try? await create(olderReports) { created.lease?.close() }
        check(olderReports.all.isEmpty, "an engine that does not advertise release outcomes is never read for them")
    }

    static func firstFrameOutcomes() async {
        let suite = "usenet-release-memory-tests.first-frame"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        for features: UInt32 in [0, 1, 2, 3, 4, 5, 7, 9] {
            let local = UsenetReleaseMemory(defaults: defaults, nativeFeatures: features)
            let supported = [1, 3, 5, 7].contains(features)
            check(local.releaseOutcomes == supported, "a compatible embedded package enables file-scoped memory at startup")
            local.setReleaseOutcomes(false)
            check(!local.releaseOutcomes, "an off switch always wins")
            local.setReleaseOutcomes(true)
            check(local.releaseOutcomes == supported, "an on switch cannot upgrade an old or unknown package")
        }
        let memory = UsenetReleaseMemory(defaults: defaults)
        let a = "https://one.example/one.nzb", b = "https://two.example/two.nzb"
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let seconds = t.timeIntervalSince1970
        func answer(_ url: String, _ verdict: UsenetReleaseMemory.Verdict?, _ offset: Double) -> UsenetReleaseMemory.EngineAnswer {
            .init(nzbURL: url, postHash: hashA, verdict: verdict, at: seconds + offset, expires: seconds + 120)
        }
        func verdict(_ urls: [String], _ file: Int? = 2) -> UsenetReleaseMemory.Verdict? {
            memory.snapshot().verdict(forNZBURLs: urls, now: t.addingTimeInterval(70), fileIdx: file)
        }
        memory.recordPlayed(nzbURLs: [a], postHash: hashA, now: t)
        memory.link(nzbURLs: [b], postHash: hashA, now: t)
        check(verdict([b]) == .played, "legacy device still uses old records by default")
        memory.setReleaseOutcomes(true)
        let generation = memory.engineGeneration
        memory.applyEngineAnswers([answer(a, .played, 4), answer(b, nil, 0)])
        check(verdict([a]) == .opened && verdict([b]) == nil, "wire and legacy post cannot prove a frame on a sibling")
        memory.recordPlayed(nzbURLs: [b], postHash: nil, now: t)
        check(verdict([b]) == nil, "a progress callback is not a frame")
        memory.admitFirstFrame(playbackURL: "mount", nzbURLs: [a, b], fileIdx: 2, generation: generation)
        memory.recordFirstFrame(playbackURL: "mount", nzbURLs: [a, b], fileIdx: 2, now: t.addingTimeInterval(10))
        check(verdict([b, a]) == .played && verdict([a]) == .opened && verdict([b]) == nil, "a row of mirrors is not a verdict per link")
        check(verdict([a, b], 3) != .played && verdict([a, b], nil) != .played, "proof belongs to the selected file only")
        memory.admitFirstFrame(playbackURL: "mount", nzbURLs: [b], fileIdx: nil, generation: generation)
        memory.recordFirstFrame(playbackURL: "mount", nzbURLs: [b], fileIdx: nil, now: t)
        check(verdict([b], nil) == nil, "an automatic unknown selection is not a file identity")
        memory.applyEngineAnswers([answer(a, .dead, 30)])
        check(verdict([a, b]) == nil && verdict([a]) == .dead, "later gap revokes positive without condemning an unanswered mirror")
        memory.engineAnswersStale(nzbURLs: [a])
        memory.applyEngineAnswers([answer(a, .played, 4)])
        check(verdict([a]) == .dead, "an older opening cannot erase a later gap")
        memory.applyEngineAnswers([answer(b, .dead, 32)])
        check(verdict([a, b]) == .dead, "all links missing after a first frame")
        let stale = memory.snapshot()
        memory.forgetAll()
        memory.admitFirstFrame(playbackURL: "mount", nzbURLs: [a], fileIdx: 2, generation: generation)
        memory.recordFirstFrame(playbackURL: "mount", nzbURLs: [a], fileIdx: 2, now: t)
        check(stale.isEmpty && verdict([a]) == nil, "forget retires outstanding first frames and snapshots")
        memory.recordOpened(nzbURLs: [a, b], postHash: hashB, now: t)
        check(memory.knownPostHashes(forNZBURLs: [a, b]).allSatisfy { $0 == nil }, "one create cannot identify every mirror")
        memory.admitFirstFrame(playbackURL: "mount", nzbURLs: [a, b], fileIdx: 3, generation: memory.engineGeneration)
        memory.recordFirstFrame(playbackURL: "other mount", nzbURLs: [a, b], fileIdx: 3, now: t)
        check(verdict([a, b], 3) == nil, "a different mount cannot use a first-frame admission")
        memory.recordFirstFrame(playbackURL: "mount", nzbURLs: [a, b], fileIdx: 3, now: t)
        check(verdict([a, b], 3) == .played, "the admitted mount rendered a frame")
        memory.applyEngineAnswers([answer(a, nil, 0)])
        check(verdict([a, b], 3) == nil, "a redirect cannot reuse an unidentified mirror's earlier frame")
        memory.admitFirstFrame(playbackURL: "mount", nzbURLs: [a, b], fileIdx: 3, generation: memory.engineGeneration)
        memory.clearDead()
        memory.recordFirstFrame(playbackURL: "mount", nzbURLs: [a, b], fileIdx: 3, now: t)
        check(verdict([a, b], 3) == nil, "a provider change retires a pending render")
        let mount = "private playback mount"
        memory.admitFirstFrame(playbackURL: mount, nzbURLs: [a], fileIdx: 2, generation: memory.engineGeneration)
        memory.recordFirstFrame(playbackURL: mount, nzbURLs: [a], fileIdx: 2, now: t.addingTimeInterval(0.12))
        await memory.savesWritten()
        let encoded = String(decoding: defaults.data(forKey: UsenetReleaseMemory.storeKey) ?? Data(), as: UTF8.self)
        check(!encoded.contains("private") && !encoded.contains("one.example"), "stored proof contains no source or mount URL")
        func reload() -> UsenetReleaseMemory.Verdict? {
            let fresh = UsenetReleaseMemory(defaults: defaults)
            fresh.setReleaseOutcomes(true)
            return fresh.snapshot().verdict(forNZBURLs: [a], now: t.addingTimeInterval(0.3), fileIdx: 2)
        }
        check(reload() == .played, "the exact file's local frame survives relaunch")
        memory.applyEngineAnswers([.init(nzbURL: a, postHash: nil, verdict: .dead, at: seconds, expires: seconds + 120)])
        await memory.savesWritten()
        check(verdict([a]) == .dead && reload() == nil, "same-second gap wins even after relaunch")
        memory.admitFirstFrame(playbackURL: mount, nzbURLs: [a], fileIdx: 2, generation: memory.engineGeneration)
        memory.recordFirstFrame(playbackURL: mount, nzbURLs: [a], fileIdx: 2, now: t.addingTimeInterval(0.12))
        await memory.savesWritten()
        check(reload() == nil, "a same-second gap already held must also block persistence")
        memory.applyEngineAnswers([answer(a, .dead, 0)])
        memory.engineAnswersStale(nzbURLs: [a])
        memory.recordOpened(nzbURLs: [a], postHash: hashB, now: t)
        memory.applyEngineAnswers([.init(nzbURL: a, postHash: hashB, verdict: .played, at: seconds, expires: seconds + 120)])
        check(verdict([a]) == .opened, "a redirected listing must not inherit its old gap")
        await memory.savesWritten()
    }

    static func memory() async {
        let suite = "usenet-release-memory-tests.memory"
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
        let priorProviders = restarted.snapshot()
        restarted.clearDead()
        check(priorProviders.verdict(forNZBURLs: [first], now: start.addingTimeInterval(400)) == nil,
              "a captured ranking cannot reuse an absence after a provider change")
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

        let priorForget = restarted.snapshot()
        restarted.forgetAll()
        check(priorForget.verdict(forNZBURLs: [third], now: start.addingTimeInterval(400)) == nil,
              "a captured ranking cannot show a played mark after Forget")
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

    /// Subscribers can start ranking synchronously during the very first notification.
    static func firstResetSnapshot() async {
        let suite = "usenet-release-memory-tests.first-reset"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = UsenetReleaseMemory(defaults: defaults)
        let dead = ["https://indexer.example/dead"]
        let played = ["https://indexer.example/played"]
        for (name, reset, keepsPlayed) in [("provider edit", memory.clearDead, true),
                                           ("Forget", memory.forgetAll, false),
                                           ("account boundary", memory.forgetPendingDiskConfirmation, false)] {
            memory.recordDead(nzbURLs: dead, postHash: hashA)
            memory.recordPlayed(nzbURLs: played, postHash: hashB)
            let first = OSAllocatedUnfairLock<UsenetReleaseMemory.Snapshot?>(initialState: nil)
            let observer = NotificationCenter.default.addObserver(
                forName: UsenetReleaseMemory.didChange, object: nil, queue: nil) { _ in
                    first.withLock { if $0 == nil { $0 = memory.snapshot() } }
                }
            reset()
            NotificationCenter.default.removeObserver(observer)
            let captured = first.withLock { $0 }
            check(captured?.revision == memory.revision && captured?.verdict(forNZBURLs: dead) == nil
                  && captured?.verdict(forNZBURLs: played) == (keepsPlayed ? .played : nil),
                  "first synchronous snapshot contains only current marks after " + name)
        }
        await memory.savesWritten()
    }

    /// The routed resolver's actual rule for what one resolve teaches the memory. The engine keeps the dead and
    /// played book; the memory only ties links to posts and asks the engine again.
    static func resolverOutcomes() async {
        let suite = "usenet-release-memory-tests.resolver-outcomes"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = UsenetReleaseMemory(defaults: defaults)
        let link = ["https://indexer.example/api?t=get&id=7&apikey=KEY"]
        let sibling = ["https://other.example/api?t=get&id=9&apikey=KEY2"]
        typealias Report = UsenetNodeClient.ReleaseReport
        let missing = Report(postHash: hashA, missingOnEveryProvider: true, opened: false)
        let opened = Report(postHash: hashA, missingOnEveryProvider: false, opened: true)

        let revision = memory.revision
        UsenetLocalResolver.rememberRelease(nzbURLs: link, attempts: [nil, nil], opened: false, memory: memory)
        check(memory.recordCount == 0 && memory.revision == revision && memory.staleEngineLinks().isEmpty,
              "an engine without release reports teaches the memory nothing")
        let keyOnly = Report(postHash: nil, missingOnEveryProvider: false, opened: true)
        UsenetLocalResolver.rememberRelease(nzbURLs: link, attempts: [keyOnly], opened: true, memory: memory)
        check(memory.revision == revision, "a stream key alone does not identify a post")
        let unavailable = Report(postHash: hashA, missingOnEveryProvider: false, opened: false)
        let different = Report(postHash: String(repeating: "c", count: 64), missingOnEveryProvider: true, opened: false)
        for reports in [[nil, missing], [missing, nil], [unavailable, missing], [missing, different]] as [[Report?]] {
            UsenetLocalResolver.rememberRelease(nzbURLs: link, attempts: reports, opened: false, memory: memory)
            check(memory.knownPostHashes(forNZBURLs: link) == [nil] && memory.staleEngineLinks().isEmpty,
                  "a missing answer cannot lend its post to an unknown, refused or different route")
        }
        UsenetLocalResolver.rememberRelease(nzbURLs: link, attempts: [missing, missing], opened: false, memory: memory)
        check(memory.verdict(forNZBURLs: link) == nil && memory.recordCount == 0,
              "a missing release is never recorded dead from a report: the engine's own book says so")
        check(memory.staleEngineLinks().contains(UsenetReleaseMemory.linkKey(link[0])) && memory.revision != revision,
              "the engine is asked about the release again, so open lists mark it")
        check(memory.knownPostHashes(forNZBURLs: link) == [hashA], "the post the engine read is known for lookups by post")
        memory.recordPlayed(nzbURLs: sibling, postHash: hashA)
        check(memory.verdict(forNZBURLs: link) == .played, "a played mark for the post reaches every link tied to it")
        memory.applyEngineAnswers([.init(nzbURL: link[0], postHash: hashA, verdict: nil, at: 0, expires: 0)])
        check(memory.staleEngineLinks().isEmpty, "the engine's answer settles the link")
        UsenetLocalResolver.rememberRelease(nzbURLs: link, attempts: [missing, opened], opened: true, memory: memory)
        check(memory.staleEngineLinks().contains(UsenetReleaseMemory.linkKey(link[0]))
              && memory.verdict(forNZBURLs: link) == .played,
              "a release that opened on a later route stays tied to its post and is asked about again")
        let once = Flag()
        let observer = NotificationCenter.default.addObserver(
            forName: UsenetReleaseMemory.didChange, object: nil, queue: nil) { _ in
                guard !once.isRaised, memory.staleEngineLinks().contains(UsenetReleaseMemory.linkKey(sibling[0])) else { return }
                once.raise()
                memory.forgetAll()
            }
        UsenetLocalResolver.rememberRelease(nzbURLs: sibling, attempts: [missing], opened: false, memory: memory)
        NotificationCenter.default.removeObserver(observer)
        check(once.isRaised && memory.knownPostHashes(forNZBURLs: link + sibling) == [nil, nil]
              && memory.staleEngineLinks().isEmpty, "forget while the resolver publishes cannot restore a post")
        memory.recordPlayed(nzbURLs: link, postHash: hashA)
        let priorAccount = memory.snapshot()
        memory.forgetPendingDiskConfirmation()
        check(priorAccount.verdict(forNZBURLs: link) == nil, "a captured ranking cannot cross an account boundary")
        await memory.savesWritten()
    }

    /// The Beta 10 Apple TV launch freeze, in this memory's shape. The routed resolver records outcomes off the
    /// main thread while the main thread reads the memory for every source row, and the settings sync observes
    /// UserDefaults changes on the main queue, so a save posts a notification the writing thread waits on until
    /// main runs it. A save made while holding the memory's lock would therefore wait for a main thread that is
    /// itself waiting for that lock. A deadlock never returns, so a watchdog thread reports it and ends the run.
    static func backgroundChangeWhileMainReads() async {
        let suite = "usenet-release-memory-tests.background-change"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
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
    }

    /// The engine's answer and this device's own marks together: a release the viewer played after the engine
    /// found it missing on every provider (it played through TorBox) reads played, and a link the engine names
    /// another post for no longer reads that post's marks.
    static func engineAndDevice() async {
        let suite = "usenet-release-memory-tests.engine-and-device"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = UsenetReleaseMemory(defaults: defaults)
        memory.forgetAll()
        let link = "https://indexer.example/getnzb/torbox-played.nzb?apikey=K"
        let found = Date(timeIntervalSince1970: 1_800_000_000)
        let dead = UsenetReleaseMemory.EngineAnswer(nzbURL: link, postHash: hashB, verdict: .dead,
                                                    at: found.timeIntervalSince1970,
                                                    expires: found.timeIntervalSince1970 + 30 * 86_400)
        memory.applyEngineAnswers([dead])
        check(memory.verdict(forNZBURLs: [link], now: found.addingTimeInterval(30)) == .dead,
              "a release the engine found missing everywhere reads dead")
        memory.engineAnswersStale(nzbURLs: [link])
        memory.recordPlayed(nzbURLs: [link], postHash: nil, now: found.addingTimeInterval(60))
        memory.applyEngineAnswers([dead])
        check(memory.verdict(forNZBURLs: [link], now: found.addingTimeInterval(120)) == .played,
              "a release played through TorBox after the engine found it missing reads played, not Unavailable")
        memory.recordPlayed(nzbURLs: [link], postHash: nil, now: found.addingTimeInterval(-60))
        check(memory.verdict(forNZBURLs: [link], now: found.addingTimeInterval(120)) == .dead,
              "a release that played before the engine found it missing reads dead")

        let first = "https://indexer.example/getnzb/mirror-one.nzb?apikey=K"
        let second = "https://other.example/getnzb/mirror-two.nzb?apikey=K"
        let now = Date(timeIntervalSince1970: 1_800_100_000)
        memory.recordOpened(nzbURLs: [first, second], postHash: hashA, now: now)
        memory.recordPlayed(nzbURLs: [first, second], postHash: nil, now: now)
        check(memory.verdict(forNZBURLs: [first], now: now) == .played, "a link tied to the played post reads played")
        memory.applyEngineAnswers([.init(nzbURL: first, postHash: hashB, verdict: nil, at: 0, expires: 0)])
        check(memory.verdict(forNZBURLs: [first], now: now) == nil,
              "a link the engine names another post for is no longer tied to the post that played")
        check(memory.verdict(forNZBURLs: [second], now: now) == .played, "the mirror that played keeps its mark")
        await memory.savesWritten()
    }

    /// One saved entry this build cannot read never drops the others.
    static func partialLoad() async {
        let suite = "usenet-release-memory-tests.partial-load"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let at = Date().timeIntervalSince1970
        let link = "https://indexer.example/getnzb/kept.nzb?apikey=K"
        let key = UsenetReleaseMemory.linkKey(link)
        let saved = #"{"links":{},"releases":{"l\#(key)":{"verdict":"played","at":\#(at)},"lother":{"verdict":"gone","at":\#(at)}}}"#
        defaults.set(Data(saved.utf8), forKey: UsenetReleaseMemory.storeKey)
        let memory = UsenetReleaseMemory(defaults: defaults)
        check(memory.verdict(forNZBURLs: [link]) == .played && memory.recordCount == 1,
              "a saved entry with an unknown verdict is dropped and the other marks are kept")
    }

    /// Missing releases are promised only where the local engine marks them.
    static func notes() {
        let full = UsenetReleaseMemory.rememberedReleasesNote(marksMissing: true)
        let played = UsenetReleaseMemory.rememberedReleasesNote(marksMissing: false)
        check(played.contains("openings for 14 days") && !played.contains("Unavailable") && !played.contains("missing"),
              "without an engine that marks missing releases the note promises played marks only")
        check(full.contains("openings for 14 days") && full.contains("Unavailable for 30 days")
              && !full.contains("clears the missing"),
              "with such an engine the note says missing releases stay marked while the providers stay the same")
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

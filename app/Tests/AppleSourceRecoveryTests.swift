import Combine
import Foundation

/// Synthetic replies only. The shared NZB fixture stands in for account and storage.
@main @MainActor private enum AppleSourceRecoveryTests {
    static var failures = 0
    static func check(_ ok: Bool, _ label: String) {
        if !ok { failures += 1 }
        print(ok ? "PASS" : "FAIL", label)
    }

    static func main() async throws {
        let sample = Data("""
        <rss xmlns:newznab="http://example.invalid"><channel>
        <item><title>First</title><enclosure url="https://sample.invalid/1" length="4"/>
          <newznab:attr name="size" value="9000000001"/></item>
        <item><title>Second</title><link>https://sample.invalid/2</link>
          <newznab:attr name="size" value="12345"/></item>
        <item><title>Unknown</title><link>https://sample.invalid/3</link>
          <newznab:attr name="size" value="-9"/></item>
        </channel></rss>
        """.utf8)
        let results = try NZBIndexerClient.parse(data: sample)
        check(results.map(\.size) == [9000000001, 12345, nil], "the reported release bytes take precedence over enclosure length")
        try checkQuota()
        checkOrder()
        checkPreview()
        await checkRetries()
        if failures != 0 { exit(1) }
    }

    static func checkQuota() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func sample(_ fields: [String: String], _ status: Int = 200, at date: Date? = nil) -> NZBQuota? {
            let response = HTTPURLResponse(url: URL(string: "https://sample.invalid/path?key=secret")!,
                statusCode: status, httpVersion: nil, headerFields: fields)!
            return NZBQuota(response: response, at: date ?? now)
        }
        let quota = sample(["X-RateLimit-Limit": "500", "X-RateLimit-Remaining": "31",
                            "X-RateLimit-Reset": "1800001234", "X-Other": "credential"])
        check(quota?.limit == 500 && quota?.remaining == 31 && quota?.reset == now.addingTimeInterval(1234),
              "absolute reset and numeric allowance")
        check(!String(reflecting: quota).contains("secret") && !String(reflecting: quota).contains("credential"),
              "neither request nor unrecognised headers survive")
        check(sample(["RateLimit-Remaining": "0", "RateLimit-Reset": "120"])?.reset == now.addingTimeInterval(120),
              "relative reset is measured at response time")
        check(sample(["Retry-After": "60"], 429)?.retryAfter == now.addingTimeInterval(60) &&
              sample(["Retry-After": "60"], 503) == nil, "rate-limit advice never guesses a reset from overload")
        check(sample(["Retry-After": "Fri, 15 Jan 2027 08:01:00 GMT"], 429)?.retryAfter == now.addingTimeInterval(60),
              "HTTP date uses the server's absolute retry time")
        check(sample(["X-RateLimit-Remaining": "999,2", "X-RateLimit-Reset": "3", "X-RateLimit-Limit": "-10"]) == nil &&
              sample(["RateLimit-Remaining": "42949672961234567890"]) == nil,
              "malformed, excessive and ambiguous values omitted")
        check(sample(["X-RateLimit-Remaining": "5", "X-RateLimit-Limit": "3"]) == nil,
              "inconsistent allowance omitted")
        check(sample([:], 429)?.limited == true && sample([:]) == nil, "plain 429 supported without invented numbers")
        let profile = ProfileStore.shared
        profile.activeID = UserProfile.ownerID
        let scope = NZBIndexerStore.captureScope()
        let config = NZBIndexerConfig(name: "Example", endpoint: "https://indexer.invalid/api")
        let saved = NZBIndexerStore.save(config, apiKey: "synthetic", scope: scope)!
        let activity = NZBIndexerActivity()
        func counts() -> NZBIndexerActivity.Counts? { activity.snapshot(scope: scope, revision: saved.revision)[config.id] }
        func submit(_ value: NZBQuota?, current: Bool = true) {
            activity.observe(value, scope: scope, revision: saved.revision, id: config.id, isCurrent: { current })
        }
        submit(quota)
        submit(sample(["X-RateLimit-Remaining": "999"], at: now.addingTimeInterval(-3)))
        submit(sample(["X-RateLimit-Remaining": "32"], at: now.addingTimeInterval(3)), current: false)
        submit(nil)
        check(counts()?.quota == quota && counts()?.completed == 0 && counts()?.failures == 0,
              "latest available quota is independent of search counters, stale replies and unsupported headers")
        profile.needsPicker = true
        check(counts() == nil, "a locked profile cannot view the previous report")
        profile.needsPicker = false
        CredentialScopeRegistry.shared.generation += 1
        check(counts() == nil, "a changed account cannot view another generation's report")
    }

    static func checkOrder() {
        typealias Fact = NZBDisplayOrder.Fact
        let facts: [Fact] = [
            .init(bytes: nil, cached: false, status: .unknown), .init(bytes: 90, cached: false, status: .failed),
            .init(bytes: 90, cached: true, status: .opened), .init(bytes: 30, cached: false, status: .played),
            .init(bytes: 0, cached: true, status: .failed)
        ]
        let input = Array(facts.indices)
        func sort(_ mode: NZBDisplayOrder) -> [Int] { mode.sorted(input) { facts[$0] } }
        check(sort(.original) == input, "original provider order preserved")
        check(sort(.largest) == [1,2,3,0,4] && sort(.smallest) == [3,1,2,0,4], "stable size sorting and unknown last")
        check(sort(.availability) == [2,0,3,1,4], "confirmed cache, unknown and failed remain separate")
        check(sort(.status) == [3,2,0,1,4], "played, opened, unknown and failed remain distinct")
        let extreme: [Int64?] = [nil, .max, 1]
        check(NZBDisplayOrder.smallest.sorted(extreme) {
            .init(bytes: $0, cached: false, status: .unknown)
        } == [1, .max, nil], "every positive size sorts before unknown")
        var reads = 0
        _ = NZBDisplayOrder.original.sorted(input) { reads += 1; return facts[$0] }
        check(reads == 0, "the default order does no work")
        _ = NZBDisplayOrder.status.sorted(input) { reads += 1; return facts[$0] }
        check(reads == input.count, "status is read once per row")
    }

    static func checkPreview() {
        var preview = NZBFormatPreview()
        check(preview.lines.count == 3 && !preview.lines.joined().contains("://"), "preview contains only sample fields")
        let original = preview.lines
        preview.provider = false
        check(preview.lines == Array(original.dropFirst()), "provider preview is independent")
        preview.description = false
        check(preview.lines == [original[1]], "title-only preview")
        preview.title = false
        check(preview.lines.isEmpty, "no fields produces no invented result")
    }

    static func checkRetries() async {
        let batch = NZBRecoveryBatch(query: .init(title: "Example", imdbID: "tt1", season: nil, episode: nil, isSeries: false),
                                     providers: [("a", "Same"), ("b", "Same"), ("c", "Same")], failed: [1])
        let usable = ["nzbindexer:a", "nzbindexer:c"]
        check(batch.inserting("nzbindexer:b", into: usable, slot: 1, id: { $0 }) == ["nzbindexer:a", "nzbindexer:b", "nzbindexer:c"],
              "same-name indexers return to their configured slot without replacing usable siblings")
        check(batch.inserting("nzbindexer:b", into: ["nzbindexer:b"], slot: 1, id: { $0 }) == nil &&
              batch.inserting("nzbindexer:c", into: usable, slot: 1, id: { $0 }) == nil,
              "late duplicate or wrong indexer result rejected")
        let queue = SourceRetryQueue()
        let visit = UUID(), request = UUID()
        let a = SourceRetryQueue.Key(request: request, accountIntent: 1, profileVisit: 1, provider: .addon(1))
        let b = SourceRetryQueue.Key(request: request, accountIntent: 1, profileVisit: 1, provider: .indexer(0, generation: 4))
        var calls = 0
        var current = true
        let start: @MainActor (SourceRetryQueue.Key) -> Void = { key in
            queue.begin(key, visit: visit, current: { current }) {
                calls += 1
                return false
            }
        }
        var changes = 0
        let notices = queue.objectWillChange.sink { changes += 1 }
        defer { notices.cancel() }
        start(a); start(a)
        check(queue.isRunning(a), "one immediate reservation for rapid repeated taps")
        await queue.wait(for: a)
        check(calls == 1 && queue.failed(a), "failure stops after one manual attempt")
        check(changes == 2, "the mounted retry control sees reservation and completion")
        current = false
        start(a)
        check(!queue.isRunning(a), "offline or stale tap does no work")
        current = true
        start(b); queue.cancel(visit: visit)
        await Task.yield()
        check(calls == 1 && !queue.isRunning(b), "closing the view prevents queued work")
        queue.begin(a, visit: visit, current: { true }) {
            queue.cancel(visit: visit)
            return true
        }
        await queue.wait(for: a)
        check(!queue.isRunning(a) && !queue.failed(a), "late success cannot resurrect a retired request")
        queue.begin(a, visit: visit, current: { true }) { true }
        await queue.wait(for: a)
        check(!queue.failed(a), "a fresh explicit retry can recover")
        let burst = (0..<9).map { SourceRetryQueue.Key(request: request, accountIntent: 1, profileVisit: 1, provider: .addon($0)) }
        for key in burst { start(key) }
        check(burst.filter(queue.isRunning).count == 8, "a burst stays inside the stream worker window")
        queue.cancel(request: request)
        start(b)
        queue.cancel(indexerGeneration: 3)
        check(queue.isRunning(b), "an older configuration cannot retire a newer retry")
        queue.cancel(indexerGeneration: 4)
        check(!queue.isRunning(b), "editing indexers cancels the original pending retry")
    }
}

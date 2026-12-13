import Foundation
import os

#if !canImport(VortxEngine)
struct VortxCABI: VortxRuntimeABI {
    func create(ownerID: String, ownerName: String) -> UInt { 0 }
    func hydrate(_ snapshot: String) -> UInt { preconditionFailure() }
    func dispatch(_ handle: UInt, action: String, now: UInt64) -> String? { preconditionFailure() }
    func resolve(_ handle: UInt, request: String) -> String? { preconditionFailure() }
    func state(_ handle: UInt) -> String? { preconditionFailure() }
    func delta(_ handle: UInt) -> String? { preconditionFailure() }
    func free(_ handle: UInt) { preconditionFailure() }
}
#endif

// No settings or credentials are read. The separate configuration tests exercise the actual decoder.
@MainActor enum RemoteConfig {
    struct Snapshot {
        var on = false
        func isFeatureOn(_ key: String, default fallback: Bool) -> Bool {
            precondition(key == "sourceOrderComparison" && !fallback)
            return on
        }
    }
    static var snapshot = Snapshot()
}
@MainActor enum VXProbe { static var enabled = false }
@MainActor final class CredentialScopeRegistry {
    typealias Capture = Int
    static let shared = CredentialScopeRegistry()
    var generation = 0
    func isCurrent(_ captured: Capture) -> Bool { generation == captured }
}
@MainActor struct DebridCacheAwareness {
    let confirmedCacheSnapshot: (capture: Int, hashes: Set<String>)
}

@main enum SourceOrderComparisonTests {
    typealias Trial = SourceOrderComparison

    static func row(_ text: String, file: Int = 0, hash: String = "same") throws -> CoreStream {
        let fields: [String: Any] = ["url": "https://fixture.invalid/opaque", "infoHash": hash,
                                   "fileIdx": file, "name": "private \(text)"]
        return try JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    static func fixture(_ groups: [CoreStreamSourceGroup], cached: Set<String> = [],
                        episode: Bool = false) -> Trial.Input? {
        let worker = StreamRanking.WorkerPreferences(source: prefs(avoid: ["hidden"], behavior: "rank"), audioLanguages: [], isKids: true)
        var sample: Trial.Input?
        let before = StreamRanking.capturedPresentation(groups, preferences: worker,
            continuity: nil, pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: cached)
        let after = StreamRanking.capturedPresentation(groups, preferences: worker,
            continuity: nil, pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: cached,
            observeOrder: { admitted, eligible in
                sample = Trial.Input(groups: admitted, ranked: eligible, cachedHashes: cached, episode: episode)
            })
        precondition(before.0 == after.0 && before.1 == after.1 && before.2 == after.2)
        precondition(before.3.elementsEqual(after.3, by: { $0.label == $1.label && $0.stream == $1.stream }))
        return sample
    }

    @MainActor static func main() async throws {
        func group(_ streams: [CoreStream], id: String = "A") -> CoreStreamSourceGroup {
            CoreStreamSourceGroup(id: id, addon: "private", streams: streams)
        }
        let cached = DebridCacheAwareness(confirmedCacheSnapshot: (0, ["instant"]))
        let fresh = DebridCacheAwareness(confirmedCacheSnapshot: (1, []))
        func accepted() -> Int? { Trial.admission(for: cached, rankedHashes: ["instant"]) }
        require(accepted() == nil, "no default opt-in")
        RemoteConfig.snapshot.on = true
        require(accepted() == nil, "probe disabled")
        VXProbe.enabled = true
        require(accepted() == 0, "current cache with both switches on")
        CredentialScopeRegistry.shared.generation = 1
        require(accepted() == nil && Trial.admission(for: fresh, rankedHashes: ["instant"]) == nil &&
                Trial.admission(for: fresh, rankedHashes: []) == 1, "retired owner or inherited cache excluded")
        let many = Set((0...64).map(String.init))
        require(Trial.admission(for: .init(confirmedCacheSnapshot: (1, many)), rankedHashes: many) == nil,
                "oversized cache is skipped")
        RemoteConfig.snapshot.on = false
        require(Trial.admission(for: fresh, rankedHashes: []) == nil, "feature revoked while diagnostics still on")
        let first = try row("1080p WEB-DL", file: 1)
        let second = try row("2160p WEB-DL", file: 2)
        let third = try row("1080p WEB-DL", file: 3, hash: "instant")
        let hidden = try row("hidden 2160p")
        let cam = try row("1080p CAM")
        let trailer = try stream(#"{"ytId":"private","name":"2160p"}"#)
        let unplayable = try stream(#"{"name":"private"}"#)
        let groups = [group([first, hidden, second, cam, third, first, trailer, unplayable])]
        guard let sample = fixture(groups, cached: ["instant"]) else { preconditionFailure("eligible fixture") }
        let expected = #"{"kind":"streams","ranked":[{"raw_index":1},{"raw_index":2},{"raw_index":0},{"raw_index":3}]}"#
        let projection: @Sendable (String) throws -> String = { request in
            let fields = try JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any]
            precondition(Set(fields?.keys.map { $0 } ?? []) == ["kind", "contentKind", "prefs", "streams", "cached"])
            precondition(fields?["kind"] as? String == "streams" && fields?["contentKind"] as? String == "movie")
            precondition((fields?["prefs"] as? [String: Any])?.isEmpty == true)
            let titles = ["1080p WEB-DL", "2160p WEB-DL", "1080p WEB-DL", "1080p WEB-DL"]
            precondition(fields?["streams"] as? [[String: String]] == titles.map { ["title": $0] })
            precondition(fields?["cached"] as? [Bool] == [false, false, true, false])
            return expected
        }
        let report = Trial.compare(sample, resolve: projection)
        require(sample.ranked.map { $0.stream.fileIdx } == [3, 2, 1, 1] &&
                report.agreement == 2 && report.count == 4, "host keeps cached row first, native fixture puts 2160p first, ties stable")
        let changed = Trial.compare(sample, resolve: { _ in
            #"{"kind":"streams","ranked":[{"raw_index":2},{"raw_index":1},{"raw_index":0},{"raw_index":3}]}"#
        })
        require(changed.agreement == 4, "equal positions agree without a host override")
        let equal = try row("unknown")
        let pair = fixture([group([equal]), group([equal], id: "B")], episode: true)!
        let two = #"{"kind":"streams","ranked":[{"raw_index":0},{"raw_index":1}]}"#
        require(Trial.compare(pair, resolve: { query in
            precondition(query.contains("series") && !query.contains("private"))
            return two
        }).agreement == 2, "same title and equal handles at two separate provider positions")
        for bad in ["", "{}", "[]", two.replacingOccurrences(of: "streams", with: "other"),
                    two.replacingOccurrences(of: "{\"kind\"", with: "{\"error\":\"failed\",\"kind\""),
                    #"{"kind":"streams","ranked":[{"raw_index":0}]}"#,
                    #"{"kind":"streams","ranked":[{"raw_index":0},{"raw_index":1},{"raw_index":2}]}"#,
                    #"{"kind":"streams","ranked":[{"raw_index":0},{"raw_index":1}],"unexpected":true}"#,
                    String(repeating: " ", count: 132_000) + two] +
                   ["0", "2", "-1", "true", "1.0", "1.25", "\"1\"", "null", "1e70"].map({
                       two.replacingOccurrences(of: ":1}", with: ":\($0)}")
                   }) {
            precondition(Trial.compare(pair, resolve: { _ in bad }).agreement == nil)
        }
        enum Failure: Error { case unavailable }
        require(Trial.compare(pair, resolve: { _ in throw Failure.unavailable }).agreement == nil,
                "malformed, incomplete, error and failed replies rejected")
        let long = try row(String(repeating: "x", count: 1024))
        require(fixture([group([first])]) == nil &&
                fixture([group(Array(repeating: first, count: 64))]) != nil &&
                fixture([group(Array(repeating: first, count: 65))]) == nil &&
                fixture([group([first, long])]) == nil, "sample and input label bounds")
        for (low, high) in [("1080p", "1440p"), ("540p", "576p")] {
            let mixed = fixture([try group([row(low), row(high)])])!
            require(Trial.compare(mixed, resolve: { _ in two }).agreement == 0, "host preserves \(high) ahead of \(low)")
            #if canImport(VortxEngine)
            require(Trial.compare(mixed).agreement == 0, "native grade difference remains observable")
            #endif
        }
        #if canImport(VortxEngine)
        for _ in 0..<1000 { precondition(Trial.compare(sample).agreement == 2) }
        print("PASS: 1000 local native comparisons through the production adapter")
        #else
        require(Trial.compare(sample).agreement == nil, "unavailable runtime")
        #endif
        let always = { @MainActor @Sendable () -> Bool in true }
        let messages = OSAllocatedUnfairLock(initialState: [String]())
        let record: @MainActor @Sendable (Trial.Report) -> Void = { report in
            messages.withLock { $0.append(report.diagnostic) }
        }
        require(Trial.start(sample, current: { false }, resolve: { _ in preconditionFailure() }, consume: record) == nil,
                "disabled or stale at admission")
        for cancel in [false, true] {
            let owner = OSAllocatedUnfairLock(initialState: true)
            let entered = AsyncStream<Void>.makeStream()
            let gate = DispatchSemaphore(value: 0)
            let job = Trial.start(sample, current: { owner.withLock { $0 } }, resolve: { request in
                entered.continuation.yield(())
                precondition(gate.wait(timeout: .now() + 5) == .success)
                return try projection(request)
            }, consume: record)!
            for await _ in entered.stream { break }
            precondition(Trial.start(sample, current: always, resolve: projection, consume: record) == nil)
            if cancel { job.cancel() } else { owner.withLock { $0 = false } }
            gate.signal()
            await job.value
            precondition(messages.withLock { $0.isEmpty })
        }
        await Trial.start(sample, current: always, resolve: projection, consume: record)?.value
        await Trial.start(sample, current: always, resolve: { _ in "private" }, consume: record)?.value
        let result = messages.withLock { $0 }
        require(result.count == 2 && result[0].contains("agreement=2/4") && result[1].contains("rejected") &&
                !result.joined().contains("private"), "bounded worker discards cancelled and stale replies, emits only counts and time")
    }
}

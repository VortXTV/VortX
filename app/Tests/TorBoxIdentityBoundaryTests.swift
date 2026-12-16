// Production-linked executable for the non-forgeable auxiliary identity boundary.
//
//   xcrun swiftc -D SOURCE_INDEX_IDENTITY_TESTING -swift-version 6 \
//     -strict-concurrency=complete -warnings-as-errors -o /tmp/torbox-identity-boundary \
//     app/SourcesShared/SourceIndexContract.swift \
//     app/SourcesShared/SourceIndexIdentity.swift \
//     app/SourcesShared/ProviderCircuitBreaker.swift \
//     app/SourcesShared/TorBoxSearchSource.swift \
//     app/Tests/TorBoxIdentityBoundaryTests.swift && /tmp/torbox-identity-boundary
//
// This compiles the shipping identity resolver and TorBox owner. The surrounding app types are deliberately
// minimal stubs, so the test exercises transport suppression, publication ownership, and merge fencing without
// an account, a network request, or an Xcode test target.

import Combine
import Foundation

typealias Published<Value> = Combine.Published<Value>
typealias ObservableObject = Combine.ObservableObject

struct CoreStream: Codable, Equatable {
    var waitingObservedAt: Date?
    var waitingSeeders: Int?
    var waitingAgeSeconds: Int?
    var name: String?
    var description: String?
    var infoHash: String?
    var url: String?
    var nzbUrl: String?
    var sources: [String]?

    init(name: String? = nil, description: String? = nil, infoHash: String? = nil,
         url: String? = nil, nzbUrl: String? = nil, sources: [String]? = nil) {
        self.name = name
        self.description = description
        self.infoHash = infoHash
        self.url = url
        self.nzbUrl = nzbUrl
        self.sources = sources
    }
}

struct CoreStreamSourceGroup {
    let id: String
    let addon: String
    let streams: [CoreStream]
}

enum DebridService { case torBox }

@MainActor
enum LegacyWatchOwnership {
    static var epoch = UUID()
    static func captureApplicationEpoch() -> UUID? { epoch }
}

@MainActor
final class ProfileStore {
    static let shared = ProfileStore()
    struct Profile {
        var id = UUID()
        var isKids = false
        var pin: String?
    }
    @Published var profiles = [Profile()]
    @Published var pickedThisLaunch = true
    var activeID: UUID?
    var needsPicker: Bool { !pickedThisLaunch }
    init() { activeID = profiles[0].id }
}

@MainActor
final class CredentialScopeRegistry {
    struct Capture: Equatable, Sendable { let scope: Int; let generation: Int }
    static let shared = CredentialScopeRegistry()
    var generation = 0
    func capture() -> Capture { Capture(scope: 1, generation: generation) }
}

@MainActor
final class DebridKeys {
    static let shared = DebridKeys()
    var owner = 1
    var revision: UInt64 = 0
    func isConfigured(_ service: DebridService) -> Bool { true }
    func key(for service: DebridService) -> String { "test-key" }
}

enum AuxiliarySourcePipeline {
    struct Call: Sendable {
        let resolution: SourceIndexIdentity.TargetResolution
    }

    static func callForTesting(_ resolution: SourceIndexIdentity.TargetResolution) -> Call {
        Call(resolution: resolution)
    }
}

enum VXProbe {
    static func log(_ channel: String, _ message: String) {}
}

enum VXProbeRedaction {
    static func identityToken(_ value: String?) -> String { "redacted" }
}

enum SourceContributorSettlement: String, Equatable, Sendable {
    case inactive
    case pending
    case terminal
    case notDispatched
}

enum SourceContributorCompletionOwnership {
    static func accepts(completedKey: String, shownKey: String?, inFlightKey: String?, canceled: Bool) -> Bool {
        !canceled && shownKey == completedKey && inFlightKey == completedKey
    }
}

struct RemoteConfigSnapshot {
    func isFeatureOn(_ key: String, default value: Bool) -> Bool { value }
}

enum RemoteConfig {
    static let snapshot = RemoteConfigSnapshot()
}

enum RemoteConfigDefaults {
    static let featureTorBoxSearch = true
}

actor ControlledSearch {
    private var requested: [String] = []
    private var pending: [String: CheckedContinuation<TorBoxSearchSource.SearchResult, Never>] = [:]

    func run(target: SourceIndexIdentity.PublicationTarget,
             apiKey: String) async -> TorBoxSearchSource.SearchResult {
        requested.append(target.contentID)
        return await withCheckedContinuation { continuation in
            pending[target.contentID] = continuation
        }
    }

    func release(_ contentID: String, streams: [CoreStream]) {
        pending.removeValue(forKey: contentID)?.resume(
            returning: (streams: streams, failure: nil)
        )
    }

    func calls() -> [String] { requested }
}

actor CacheHitRevisitSearch {
    struct Request: Sendable {
        let id: Int
        let key: String
    }

    private var nextID = 0
    private var requested: [Request] = []
    private var pending: [Int: CheckedContinuation<TorBoxSearchSource.SearchResult, Never>] = [:]
    private var cancelled: Set<Int> = []

    func run(target: SourceIndexIdentity.PublicationTarget,
             apiKey _: String) async -> TorBoxSearchSource.SearchResult {
        let request = Request(id: nextID, key: target.contentID)
        nextID += 1
        requested.append(request)
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                pending[request.id] = continuation
            }
        }, onCancel: {
            Task { await self.recordCancellation(request.id) }
        })
    }

    func requestIDs(for key: String) -> [Int] {
        requested.filter { $0.key == key }.map(\.id)
    }

    func cancellationCount() -> Int { cancelled.count }

    func release(_ id: Int, streams: [CoreStream]) {
        pending.removeValue(forKey: id)?.resume(
            returning: (streams: streams, failure: nil)
        )
    }

    private func recordCancellation(_ id: Int) {
        cancelled.insert(id)
    }
}

actor CancellationProbe {
    private var started = 0
    private var cancelled = 0

    func run() async -> TorBoxSearchSource.SearchResult {
        started += 1
        do {
            try await Task.sleep(for: .seconds(60))
        } catch {
            cancelled += 1
        }
        return (streams: [], failure: nil)
    }

    func startedCount() -> Int { started }
    func cancelledCount() -> Int { cancelled }
}

actor OutcomeProbe {
    private var requests = 0
    private let result: TorBoxSearchSource.SearchResult

    init(result: TorBoxSearchSource.SearchResult) {
        self.result = result
    }

    func run() -> TorBoxSearchSource.SearchResult {
        requests += 1
        return result
    }

    func count() -> Int { requests }
}

actor OutcomeSequenceProbe {
    private var results: [TorBoxSearchSource.SearchResult]
    private var requests = 0

    init(results: [TorBoxSearchSource.SearchResult]) {
        self.results = results
    }

    func run() -> TorBoxSearchSource.SearchResult {
        let index = min(requests, results.count - 1)
        requests += 1
        return results[index]
    }

    func count() -> Int { requests }
}

actor FirstSuccessGate {
    private var calls = 0
    private var firstContinuation: CheckedContinuation<Void, Never>?

    func record() async {
        calls += 1
        guard calls == 1 else { return }
        await withCheckedContinuation { continuation in
            firstContinuation = continuation
        }
    }

    func hasFirstCall() -> Bool { calls >= 1 }

    func releaseFirst() {
        firstContinuation?.resume()
        firstContinuation = nil
    }
}

actor ResultGate {
    private var started = false
    private var continuation: CheckedContinuation<TorBoxSearchSource.SearchResult, Never>?

    func run() async -> TorBoxSearchSource.SearchResult {
        started = true
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func hasStarted() -> Bool { started }

    func release(_ result: TorBoxSearchSource.SearchResult) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}

@main
struct TorBoxIdentityBoundaryTests {
    @MainActor static var failures = 0

    @MainActor
    static func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
        if condition() {
            print("PASS  \(name)")
        } else {
            failures += 1
            print("FAIL  \(name)")
        }
    }

    static func roles(catalog: String?, defaultVideo: String?, currentVideo: String?)
        -> SourceIndexIdentity.Roles {
        SourceIndexIdentity.Roles(
            catalogID: catalog,
            defaultVideoID: defaultVideo,
            currentVideoID: currentVideo,
            kind: .series
        )
    }

    @MainActor
    static func waitUntil(_ condition: @escaping () async -> Bool) async {
        for _ in 0..<2_000 {
            if await condition() { return }
            await Task.yield()
        }
    }

    @MainActor
    static func waitingMeasurements() {
        let hash = String(repeating: "a1", count: 20)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func decode(_ extras: String, checked: Bool = true, flags: String = "") -> CoreStream? {
            let data = Data("""
            {\(flags)"data":{"torrents":[{"hash":"\(hash)","raw_title":"Film",\(extras)}]}}
            """.utf8)
            return TorBoxSearch.decodeStreams(data, imdbId: "tt1", checkedTorrents: checked, now: now)?.first
        }
        for field in ["behaviorHints", "requestHeaders"] {
            let item = decode(#""cached":false,"last_known_seeders":7,"\#(field)":{"other":"selector"}"#)
            expect(item != nil && item?.waitingObservedAt == nil, "a mixed transport drops the count but keeps the row")
        }
        let row = decode(#""cached":false,"last_known_seeders":0,"age":"P7DT1M""#)
        expect(row?.waitingSeeders == 0 && row?.waitingAgeSeconds == 604_860 && row?.waitingObservedAt == now,
               "a checked miss records only the explicit seed count and age")
        expect(decode(#""cached":false,"age":"2023-11-14T22:12:20Z""#)?.waitingAgeSeconds == 60,
               "an explicit UTC timestamp proves age")
        for flags in [#""success":false,"#, #""error":"denied","#, #""ok":"true","#, #""status":"failed","#] {
            expect(decode(#""cached":false,"last_known_seeders":0"#, flags: flags)?.waitingObservedAt == nil,
                   "an error envelope cannot attest to waiting status")
        }
        for extras in [#""cached":true,"last_known_seeders":0"#, #""cached":"false","last_known_seeders":2"#,
                       #""cached":false,"last_known_seeders":0.5,"age":"6 days""#,
                       #""cached":false,"last_known_seeders":-1,"age":"PT""#,
                       #""cached":false,"last_known_seeders":1,"magnet":"magnet:?xt=urn:btih:bad""#,
                       #""cached":false,"last_known_seeders":0,"servers":["conflicting"]"#,
                       #""cached":false,"last_known_seeders":0,"fileMustInclude":"other""#,
                       #""cached":false,"last_known_seeders":0,"vortxProvider":"other""#,
                       #""cached":false,"age":"2040-01-01T00:00:00Z""#] {
            expect(decode(extras)?.waitingObservedAt == nil, "uncertain data stays visible without measurements")
        }
        let missing = Data("""
        {"data":{"torrents":[{"hash":"\(hash)","raw_title":" ","title":"Fallback title","size":1e40}]}}
        """.utf8)
        let fallback = TorBoxSearch.decodeStreams(missing, imdbId: "tt1", checkedTorrents: true, now: now)?.first
        expect(fallback?.name == "Fallback title", "invalid sizes do not lose usable routes or fallback titles")
        expect(decode(#""cached":false,"last_known_seeders":0"#, checked: false)?.waitingObservedAt == nil,
               "an unchecked result cannot supply evidence")
    }

    @MainActor
    static func main() async {
        waitingMeasurements()
        let probe = ControlledSearch()
        let source = TorBoxSearchSource(
            fetchStreams: { target, key in await probe.run(target: target, apiKey: key) },
            hasKey: { true },
            keyProvider: { "test-key" }
        )
        let mismatch = SourceIndexIdentity.publicationTarget(
            roles(catalog: "tt0903747", defaultVideo: "tt1375666",
                  currentVideo: "tt2861424:1:1"),
            season: 1,
            episode: 1
        )

        source.refresh(target: mismatch)
        await Task.yield()
        let mismatchCalls = await probe.calls()
        expect(mismatchCalls.isEmpty,
               "mismatched roles launch zero TorBox transport")
        expect(source.streams.isEmpty && source.publishedTarget?.contentID == nil,
               "mismatched roles publish no TorBox rows")

        let forged = SourceIndexIdentity.uncheckedTargetForTesting(
            titleID: "tt0903747",
            contentID: "tt1375666:1:1",
            season: 1,
            episode: 1
        )
        source.refresh(target: forged)
        await Task.yield()
        let forgedCalls = await probe.calls()
        expect(forgedCalls.isEmpty,
               "relationally forged targets launch zero TorBox transport")
        expect(source.streams.isEmpty && source.publishedTarget?.contentID == nil,
               "relationally forged targets publish no TorBox rows")

        let cancellation = CancellationProbe()
        let cancellingSource = TorBoxSearchSource(
            fetchStreams: { _, _ in await cancellation.run() },
            hasKey: { true },
            keyProvider: { "test-key" }
        )
        let cancellableTarget = SourceIndexIdentity.publicationTarget(
            roles(catalog: "tt0903747", defaultVideo: nil, currentVideo: nil),
            season: 1,
            episode: 1
        )
        cancellingSource.refresh(target: cancellableTarget)
        await waitUntil { await cancellation.startedCount() == 1 }
        cancellingSource.refresh(target: mismatch)
        await waitUntil { await cancellation.cancelledCount() == 1 }
        let cancellationCount = await cancellation.cancelledCount()
        expect(cancellationCount == 1,
               "a mismatched refresh cancels the retired TorBox request")

        let targetA = SourceIndexIdentity.publicationTarget(
            roles(catalog: "tt0903747", defaultVideo: "tt0903747:1:1",
                  currentVideo: "tt0903747:1:1"),
            season: 1,
            episode: 1
        )
        let targetB = SourceIndexIdentity.publicationTarget(
            roles(catalog: "tt2861424", defaultVideo: "tt2861424:2:0",
                  currentVideo: "tt2861424:2:0"),
            season: 2,
            episode: 0
        )
        let rowA = CoreStream(name: "A", infoHash: String(repeating: "a", count: 40))
        let rowB = CoreStream(name: "B", infoHash: String(repeating: "b", count: 40))
        let ordinary = [CoreStreamSourceGroup(
            id: "engine", addon: "Engine", streams: [CoreStream(name: "ordinary", url: "https://example.test")]
        )]

        source.refresh(target: targetA)
        await waitUntil { await probe.calls().count == 1 }
        source.refresh(target: targetB)
        await waitUntil { await probe.calls().count == 2 }
        if let targetAValue = targetA.target {
            await probe.release(targetAValue.contentID, streams: [rowA])
        }
        await Task.yield()
        expect(source.streams.isEmpty,
               "delayed title A cannot publish after title B becomes current")

        if let targetBValue = targetB.target {
            await probe.release(targetBValue.contentID, streams: [rowB])
        }
        await waitUntil { source.streams == [rowB] }
        expect(source.publishedTarget?.contentID == targetB.target?.contentID,
               "TorBox publication records the exact fetched target")
        expect(source.merged(into: ordinary, for: targetA).count == ordinary.count,
               "title B rows cannot merge into title A")
        expect(source.merged(into: ordinary, for: targetB).last?.streams == [rowB],
               "rows merge only for their exact publication target")

        let ownerProbe = CacheHitRevisitSearch()
        let scoped = TorBoxSearchSource(
            fetchStreams: { target, key in await ownerProbe.run(target: target, apiKey: key) },
            hasKey: { true }, keyProvider: { "test-key" }
        )
        var privateRow = rowA
        privateRow.waitingSeeders = 2
        let checked = Date()
        privateRow.waitingObservedAt = checked
        let content = targetA.target!.contentID
        scoped.refresh(target: targetA)
        await waitUntil { await ownerProbe.requestIDs(for: content).count == 1 }
        if let first = await ownerProbe.requestIDs(for: content).first {
            await ownerProbe.release(first, streams: [privateRow])
        }
        await waitUntil { scoped.streams == [privateRow] }
        expect(scoped.merged(into: [], for: targetA).first?.streams == [privateRow], "current owner gets measured rows")
        expect(scoped.currentSwarmCounts(now: checked.addingTimeInterval(119)) == [String(repeating: "a", count: 40): 2],
               "current viewer can use a live count")
        expect(scoped.currentSwarmCounts(now: checked.addingTimeInterval(-1)).isEmpty &&
               scoped.currentSwarmCounts(now: checked.addingTimeInterval(120)).isEmpty, "no future or expired counts")
        // An account hit supersedes an earlier miss. Another episode can replace the account's
        // snapshot, but a title-cache revisit must never restore the old count or issue a search.
        let sample = privateRow
        let measuredHash = String(repeating: "a", count: 40)
        for change in ["hit", "child", "pin", "picker"] {
            var calls = 0
            let measured = TorBoxSearchSource(
                fetchStreams: { _, _ in calls += 1; return (streams: [sample], failure: nil) },
                hasKey: { true }, keyProvider: { "test-key" }
            )
            measured.refresh(target: targetA)
            await waitUntil { measured.streams == [sample] }
            expect(measured.currentSwarmCounts()[measuredHash] == 2, "live before \(change)")
            switch change {
            case "hit":
                measured.retireSwarmCounts([String(repeating: "b", count: 40)])
                expect(measured.currentSwarmCounts()[measuredHash] == 2, "a different hit preserves a valid count")
                measured.retireSwarmCounts([measuredHash])
                expect(measured.currentSwarmCounts().isEmpty, "a verified cache hit retires the measured miss")
                measured.retireSwarmCounts([])
            case "child":
                ProfileStore.shared.profiles[0].isKids = true
                expect(measured.currentSwarmCounts().isEmpty, "same ID with a new audience has no old count")
                ProfileStore.shared.profiles[0].isKids = false
            case "pin":
                ProfileStore.shared.profiles[0].pin = "fixture"
                ProfileStore.shared.profiles[0].pin = nil
            default:
                ProfileStore.shared.pickedThisLaunch = false
                ProfileStore.shared.pickedThisLaunch = true
            }
            expect(measured.currentSwarmCounts().isEmpty, "no restored count after \(change)")
            measured.clearResults()
            measured.refresh(target: targetA)
            expect(measured.streams == [sample] && measured.currentSwarmCounts().isEmpty && calls == 1,
                   "a title revisit after \(change) keeps the source without a count or new search")
        }

        DebridKeys.shared.revision += 1
        expect(scoped.currentSwarmCounts().isEmpty, "rotated key retires the count immediately")
        expect(scoped.merged(into: [], for: targetA).isEmpty, "rotated provider keys immediately retire previous rows")
        scoped.clearResults()
        scoped.refresh(target: targetA)
        await waitUntil { await ownerProbe.requestIDs(for: content).count == 2 }
        let callsAfterRotation = await ownerProbe.requestIDs(for: content)
        expect(scoped.streams.isEmpty && callsAfterRotation.count == 2, "a previous account's cached miss cannot reappear")
        CredentialScopeRegistry.shared.generation += 1
        if callsAfterRotation.count == 2 {
            await ownerProbe.release(callsAfterRotation[1], streams: [privateRow])
        }
        await waitUntil { !scoped.ownerStateForTesting.hasTask }
        expect(scoped.streams.isEmpty && scoped.publishedTarget == nil, "a late response cannot cross an account generation")
        scoped.refresh(target: targetA)
        await waitUntil { await ownerProbe.requestIDs(for: content).count == 3 }
        if let last = await ownerProbe.requestIDs(for: content).last {
            await ownerProbe.release(last, streams: [privateRow])
        }
        await waitUntil { scoped.streams == [privateRow] }
        let profile = ProfileStore.shared.activeID
        ProfileStore.shared.pickedThisLaunch = false
        expect(scoped.currentSwarmCounts().isEmpty, "the profile picker has no viewer")
        ProfileStore.shared.pickedThisLaunch = true
        ProfileStore.shared.activeID = UUID()
        LegacyWatchOwnership.epoch = UUID()
        expect(scoped.currentSwarmCounts().isEmpty, "a different viewer cannot see the previous count")
        expect(scoped.merged(into: [], for: targetA).isEmpty, "a new viewer cannot inherit a waiting observation")

        ProfileStore.shared.activeID = profile
        expect(scoped.currentSwarmCounts().isEmpty, "switching back cannot restore the old sample")
        scoped.clearResults()
        scoped.refresh(target: targetA)
        expect(scoped.currentSwarmCounts().isEmpty, "a title cache hit cannot rebind the old viewer")
        let revisitProbe = CacheHitRevisitSearch()
        let revisitSource = TorBoxSearchSource(
            fetchStreams: { target, key in await revisitProbe.run(target: target, apiKey: key) },
            hasKey: { true },
            keyProvider: { "test-key" }
        )
        let targetAContent = targetA.target!.contentID
        let targetBContent = targetB.target!.contentID
        revisitSource.refresh(target: targetB)
        await waitUntil { await revisitProbe.requestIDs(for: targetBContent).count == 1 }
        let cachedBRequest = await revisitProbe.requestIDs(for: targetBContent)[0]
        await revisitProbe.release(cachedBRequest, streams: [rowB])
        await waitUntil { revisitSource.streams == [rowB] }
        revisitSource.refresh(target: targetB)
        await Task.yield()
        let repeatedBCount = await revisitProbe.requestIDs(for: targetBContent).count
        expect(repeatedBCount == 1,
               "repeated TorBox cache hits do not duplicate transport")

        revisitSource.refresh(target: targetA)
        await waitUntil { await revisitProbe.requestIDs(for: targetAContent).count == 1 }
        let oldARequest = await revisitProbe.requestIDs(for: targetAContent)[0]
        revisitSource.refresh(target: targetB)
        await waitUntil { await revisitProbe.cancellationCount() == 1 }
        let ownerAfterCachedReplacement = revisitSource.ownerStateForTesting
        expect(ownerAfterCachedReplacement.inFlightKey == nil
               && !ownerAfterCachedReplacement.hasTask
               && revisitSource.streams == [rowB],
               "cached TorBox replacement cancels A and clears its owner state before publishing B")

        revisitSource.refresh(target: targetA)
        await waitUntil { await revisitProbe.requestIDs(for: targetAContent).count == 2 }
        let freshARequest = await revisitProbe.requestIDs(for: targetAContent)[1]
        let ownerOnFreshA = revisitSource.ownerStateForTesting
        expect(freshARequest != oldARequest
               && ownerOnFreshA.inFlightKey == targetAContent
               && ownerOnFreshA.hasTask,
               "revisiting A after a cached B starts exactly one fresh TorBox request")
        await revisitProbe.release(oldARequest, streams: [CoreStream(name: "late A")])
        for _ in 0..<100 { await Task.yield() }
        expect(revisitSource.streams.isEmpty,
               "late canceled TorBox A cannot publish after A is revisited")
        await revisitProbe.release(freshARequest, streams: [rowA])
        await waitUntil { revisitSource.streams == [rowA] }

        // The breaker call itself awaits. If title A switches to B in that suspension window, A must not
        // clear B's task ownership or publish A after it resumes.
        let firstSuccessGate = FirstSuccessGate()
        let secondFetchGate = ResultGate()
        let breakerRaceSource = TorBoxSearchSource(
            fetchStreams: { target, _ in
                if target.contentID == targetAContent { return (streams: [rowA], failure: nil) }
                return await secondFetchGate.run()
            },
            hasKey: { true },
            keyProvider: { "test-key" },
            recordSuccess: { await firstSuccessGate.record() }
        )
        breakerRaceSource.refresh(target: targetA)
        await waitUntil { await firstSuccessGate.hasFirstCall() }
        breakerRaceSource.refresh(target: targetB)
        await waitUntil { await secondFetchGate.hasStarted() }
        await firstSuccessGate.releaseFirst()
        for _ in 0..<100 { await Task.yield() }
        let ownerDuringB = breakerRaceSource.ownerStateForTesting
        expect(ownerDuringB.inFlightKey == targetBContent
               && ownerDuringB.hasTask
               && breakerRaceSource.streams.isEmpty,
               "a stale A completion after breaker await cannot clear or publish over B's live request")
        await secondFetchGate.release((streams: [rowB], failure: nil))
        await waitUntil { breakerRaceSource.streams == [rowB] }

        let firstFailureGate = FirstSuccessGate()
        let failureSecondFetchGate = ResultGate()
        let failureRaceSource = TorBoxSearchSource(
            fetchStreams: { target, _ in
                if target.contentID == targetAContent { return (streams: [], failure: .decode) }
                return await failureSecondFetchGate.run()
            },
            hasKey: { true },
            keyProvider: { "test-key" },
            recordFailure: { _ in await firstFailureGate.record() }
        )
        failureRaceSource.refresh(target: targetA)
        await waitUntil { await firstFailureGate.hasFirstCall() }
        failureRaceSource.refresh(target: targetB)
        await waitUntil { await failureSecondFetchGate.hasStarted() }
        await firstFailureGate.releaseFirst()
        for _ in 0..<100 { await Task.yield() }
        let failureOwnerDuringB = failureRaceSource.ownerStateForTesting
        expect(failureOwnerDuringB.inFlightKey == targetBContent
               && failureOwnerDuringB.hasTask
               && failureRaceSource.streams.isEmpty,
               "a stale A failure after breaker await cannot clear or settle B's live request")
        await failureSecondFetchGate.release((streams: [rowB], failure: nil))
        await waitUntil { failureRaceSource.streams == [rowB] }

        source.refresh(target: mismatch)
        expect(source.streams.isEmpty && source.publishedTarget?.contentID == nil,
               "a later mismatch synchronously clears the previous publication")
        expect(source.merged(into: ordinary, for: mismatch).count == ordinary.count,
               "mismatch preserves the ordinary engine-only groups")

        let episodeZero = SourceIndexIdentity.publicationTarget(
            roles(catalog: "tmdb:94997", defaultVideo: nil,
                  currentVideo: "tt0460649:3:0"),
            season: 3,
            episode: 0
        )
        expect(episodeZero.target?.contentID == "tt0460649:3:0",
               "episode-only IMDb identity and E0 remain queryable")
        expect(SourceIndexIdentity.publicationTarget(
                   roles(catalog: nil, defaultVideo: nil, currentVideo: nil),
                   season: 0, episode: 0) == .absent,
               "nil identity remains absent even with complete zero coordinates")

        // The production two-leg search keeps rows from a completed leg even if its sibling receives a 503.
        // A failure is therefore surfaced only for all-empty attempts, which must not poison the cache.
        let partialProbe = OutcomeProbe(result: (streams: [rowA], failure: .httpStatus(503)))
        let partialSource = TorBoxSearchSource(
            fetchStreams: { _, _ in await partialProbe.run() },
            hasKey: { true }, keyProvider: { "test-key" }
        )
        partialSource.refresh(target: targetA)
        await waitUntil { await partialProbe.count() == 1 && partialSource.streams == [rowA] }
        partialSource.refresh(target: targetA)
        await Task.yield()
        let partialCalls = await partialProbe.count()
        expect(partialCalls == 1 && partialSource.streams == [rowA],
               "a usable primary-leg result survives sibling HTTP failure and is cached")
        let partialStatus = await ProviderCircuitBreaker.shared.status(
            provider: "torBox", sourceID: TorBoxSearchSource.breakerSourceIDForTesting
        )
        expect(partialStatus.consecutiveFailures == 0,
               "a usable primary-leg result survives a sibling 503 and closes the shared breaker")

        let allTransportProbe = OutcomeProbe(result: (streams: [], failure: .transport))
        let allTransportSource = TorBoxSearchSource(
            fetchStreams: { _, _ in await allTransportProbe.run() },
            hasKey: { true }, keyProvider: { "test-key" }
        )
        let transportTarget = SourceIndexIdentity.publicationTarget(
            roles(catalog: "tt1375666", defaultVideo: "tt1375666:1:2", currentVideo: "tt1375666:1:2"),
            season: 1, episode: 2
        )
        allTransportSource.refresh(target: transportTarget)
        await waitUntil { await allTransportProbe.count() == 1 && !allTransportSource.ownerStateForTesting.hasTask }
        allTransportSource.refresh(target: transportTarget)
        await waitUntil { await allTransportProbe.count() == 2 && !allTransportSource.ownerStateForTesting.hasTask }
        let allTransportCalls = await allTransportProbe.count()
        expect(allTransportCalls == 2 && allTransportSource.streams.isEmpty,
               "all-primary transport failure is not cached and advances a fresh retry")

        // The converse remains intentional: a completed 2xx-equivalent empty answer has no failure and is
        // terminal for this title, so revisiting it must use the empty session-cache entry without transport.
        let emptySuccessProbe = OutcomeSequenceProbe(results: [
            (streams: [], failure: nil),
            (streams: [rowA], failure: nil),
        ])
        let emptySuccessSource = TorBoxSearchSource(
            fetchStreams: { _, _ in await emptySuccessProbe.run() },
            hasKey: { true }, keyProvider: { "test-key" }
        )
        emptySuccessSource.refresh(target: targetA)
        await waitUntil { await emptySuccessProbe.count() == 1 && !emptySuccessSource.ownerStateForTesting.hasTask }
        emptySuccessSource.refresh(target: targetA)
        await Task.yield()
        let emptySuccessCalls = await emptySuccessProbe.count()
        expect(emptySuccessCalls == 1 && emptySuccessSource.streams.isEmpty,
               "a legitimate empty 2xx-equivalent TorBox answer is cached without a second transport")

        // Non-2xx and decode failures used to masquerade as cacheable empty successes. Verify that both
        // now retain the exact breaker reason and that the same title makes a real second request.
        let breakerScope = TorBoxSearchSource.breakerSourceIDForTesting
        await ProviderCircuitBreaker.shared.recordSuccess(provider: "torBox", sourceID: breakerScope)
        let httpRetryProbe = OutcomeSequenceProbe(results: [
            (streams: [], failure: .httpStatus(503)),
            (streams: [rowA], failure: nil),
        ])
        let httpRetrySource = TorBoxSearchSource(
            fetchStreams: { _, _ in await httpRetryProbe.run() },
            hasKey: { true }, keyProvider: { "test-key" }
        )
        httpRetrySource.refresh(target: targetA)
        await waitUntil { await httpRetryProbe.count() == 1 && !httpRetrySource.ownerStateForTesting.hasTask }
        let httpFailure = await ProviderCircuitBreaker.shared.status(provider: "torBox", sourceID: breakerScope)
        expect(httpFailure.lastFailure?.reason == .httpStatus(503),
               "an all-empty HTTP 503 records failure instead of a false TorBox success")
        httpRetrySource.refresh(target: targetA)
        await waitUntil { await httpRetryProbe.count() == 2 && httpRetrySource.streams == [rowA] }
        httpRetrySource.refresh(target: targetA)
        await Task.yield()
        let httpRetryCalls = await httpRetryProbe.count()
        expect(httpRetryCalls == 2,
               "an HTTP 503 leaves no empty cache entry; only the later 2xx result is cached")

        let decodeTarget = SourceIndexIdentity.publicationTarget(
            roles(catalog: "tt7654321", defaultVideo: "tt7654321:1:1", currentVideo: "tt7654321:1:1"),
            season: 1, episode: 1
        )
        let decodeRetryProbe = OutcomeSequenceProbe(results: [
            (streams: [], failure: .decode),
            (streams: [rowB], failure: nil),
        ])
        let decodeRetrySource = TorBoxSearchSource(
            fetchStreams: { _, _ in await decodeRetryProbe.run() },
            hasKey: { true }, keyProvider: { "test-key" }
        )
        decodeRetrySource.refresh(target: decodeTarget)
        await waitUntil { await decodeRetryProbe.count() == 1 && !decodeRetrySource.ownerStateForTesting.hasTask }
        let decodeFailure = await ProviderCircuitBreaker.shared.status(provider: "torBox", sourceID: breakerScope)
        expect(decodeFailure.lastFailure?.reason == .other("decode"),
               "an all-empty JSON decode failure records failure instead of a false TorBox success")
        decodeRetrySource.refresh(target: decodeTarget)
        await waitUntil { await decodeRetryProbe.count() == 2 && decodeRetrySource.streams == [rowB] }
        decodeRetrySource.refresh(target: decodeTarget)
        await Task.yield()
        let decodeRetryCalls = await decodeRetryProbe.count()
        expect(decodeRetryCalls == 2,
               "a decode failure leaves no empty cache entry; only the later decoded result is cached")

        // The search rate limit belongs to the TorBox account, not the title. A 429 on A must prevent B
        // from spending another account-level search attempt while the common breaker is open.
        await ProviderCircuitBreaker.shared.recordSuccess(provider: "torBox", sourceID: breakerScope)
        let rateLimitProbe = OutcomeProbe(result: (streams: [], failure: .httpStatus(429)))
        let rateLimitedSource = TorBoxSearchSource(
            fetchStreams: { _, _ in await rateLimitProbe.run() },
            hasKey: { true }, keyProvider: { "test-key" }
        )
        rateLimitedSource.refresh(target: targetA)
        await waitUntil { await rateLimitProbe.count() == 1 && !rateLimitedSource.ownerStateForTesting.hasTask }
        let blockedProbe = OutcomeProbe(result: (streams: [rowB], failure: nil))
        let blockedSource = TorBoxSearchSource(
            fetchStreams: { _, _ in await blockedProbe.run() },
            hasKey: { true }, keyProvider: { "test-key" }
        )
        blockedSource.refresh(target: targetB)
        expect(blockedSource.settlementState(for: targetB) == .terminal,
               "an open TorBox circuit settles a new title terminal at once, never pending first")
        await waitUntil { !blockedSource.ownerStateForTesting.hasTask }
        let blockedCalls = await blockedProbe.count()
        expect(blockedCalls == 0,
               "a TorBox 429 on title A blocks a title B search through the account-wide breaker")
        await ProviderCircuitBreaker.shared.recordSuccess(provider: "torBox", sourceID: breakerScope)

        // A cleared contributor has no work in flight: it reports inactive, not an open pending generation.
        let clearedSource = TorBoxSearchSource(
            fetchStreams: { _, _ in (streams: [], failure: nil) },
            hasKey: { true }, keyProvider: { "test-key" }
        )
        clearedSource.refresh(target: targetA)
        clearedSource.clearResults()
        expect(clearedSource.settlementState(for: targetA) == .inactive,
               "a cleared TorBox contributor reports inactive, not pending")

        // A search host that no longer resolves is retired: every later instance and title skips it, and the
        // contributor is inactive instead of holding the source list open.
        let deadHostProbe = OutcomeProbe(result: (streams: [], failure: .network(.cannotFindHost)))
        let deadHostSource = TorBoxSearchSource(
            fetchStreams: { _, _ in await deadHostProbe.run() },
            hasKey: { true }, keyProvider: { "test-key" }
        )
        deadHostSource.refresh(target: targetA)
        await waitUntil { await deadHostProbe.count() == 1 && !deadHostSource.ownerStateForTesting.hasTask }
        expect(deadHostSource.settlementState(for: targetA) == .inactive,
               "a cannotFindHost answer retires the TorBox search host")
        let afterDeadHostProbe = OutcomeProbe(result: (streams: [rowB], failure: nil))
        let afterDeadHostSource = TorBoxSearchSource(
            fetchStreams: { _, _ in await afterDeadHostProbe.run() },
            hasKey: { true }, keyProvider: { "test-key" }
        )
        afterDeadHostSource.refresh(target: targetB)
        expect(afterDeadHostSource.settlementState(for: targetB) == .inactive,
               "a later title never waits on a search host that failed DNS resolution")
        await waitUntil { !afterDeadHostSource.ownerStateForTesting.hasTask }
        let afterDeadHostCalls = await afterDeadHostProbe.count()
        expect(afterDeadHostCalls == 0 && afterDeadHostSource.streams.isEmpty,
               "a retired search host is not queried while its retirement runs")
        // The retirement is bounded. One failed lookup (a captive network, a VPN change, a resolver outage)
        // must not cost the provider for as long as the app keeps running, which on a TV is days.
        expect(TorBoxSearchSource.searchHostRetirement > 0 && TorBoxSearchSource.searchHostRetirement <= 30 * 60,
               "a failed lookup retires the search host for minutes, never for the life of the process")
        TorBoxSearchSource.expireSearchHostRetirementForTesting()
        await ProviderCircuitBreaker.shared.recordSuccess(provider: "torBox", sourceID: breakerScope)
        let recoveredHostProbe = OutcomeProbe(result: (streams: [rowB], failure: nil))
        let recoveredHostSource = TorBoxSearchSource(
            fetchStreams: { _, _ in await recoveredHostProbe.run() },
            hasKey: { true }, keyProvider: { "test-key" }
        )
        recoveredHostSource.refresh(target: targetB)
        expect(recoveredHostSource.settlementState(for: targetB) != .inactive,
               "a search host whose retirement ran out contributes again")
        await waitUntil { await recoveredHostProbe.count() == 1 && recoveredHostSource.streams == [rowB] }
        let recoveredHostCalls = await recoveredHostProbe.count()
        expect(recoveredHostCalls == 1 && recoveredHostSource.streams == [rowB],
               "a search host is asked again once its retirement has run out")
        TorBoxSearchSource.resetSessionStateForTesting()
        await ProviderCircuitBreaker.shared.recordSuccess(provider: "torBox", sourceID: breakerScope)

        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SourcesShared/TorBoxSearchSource.swift")
        let sourceText = (try? String(contentsOf: sourceURL, encoding: .utf8)) ?? ""
        expect(!sourceText.contains("/v1/api/torrents/search"),
               "the undocumented account-host fallback route is absent")
        expect(sourceText.contains("guard (200...299).contains(code) else { return ([], .httpStatus(code)) }")
               && sourceText.contains("return ([], .decode)"),
               "non-2xx and malformed JSON search responses are explicit failures, never empty successes")
        expect(sourceText.contains("forHTTPHeaderField: \"Authorization\"")
               && !sourceText.contains("URLQueryItem(name: \"apikey\"")
               && !sourceText.contains("URLQueryItem(name: \"token\""),
               "TorBox API keys stay in the Authorization header, never the URL")
        expect(sourceText.contains("private static let session: URLSession")
               && !sourceText.contains("let session = URLSession(configuration: cfg)"),
               "every TorBox search reuses one URLSession instead of building one per request")

        print("")
        print(failures == 0 ? "ALL PASS" : "FAILURES: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}

// Include VortxNativeBootstrapArchive.swift for the shared JSON admission check.
// Standalone with JSProviderSource.swift, JSProviderManifest.swift, JSProviderURLPolicy.swift and
// SourceSettlementPolicy.swift. Only the source's injected callbacks run. No app account or JS runtime.
import Foundation
import Combine

@main
@MainActor
private enum JSProviderSourceAdmissionTests {
    private static var failures = 0
    private static func expect(_ condition: Bool, _ message: String) {
        if !condition { failures += 1; print("FAIL \(message)") }
    }
    private static let call = AuxiliarySourcePipeline.Call(resolution: .init())
    private static func settled(_ source: JSProviderSource) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while source.publishedTarget != nil && source.settlementState(for: call.resolution) == .pending
                && ContinuousClock.now < deadline {
            await Task.yield()
        }
    }

    static func main() async {
        let store = JSProviderStore.shared
        let source = JSProviderSource(
            resolveTMDB: { _, _ in store.resolve() },
            runProvider: { provider, _, _, _, _, _ in store.run(provider) }
        )
        var sawPrefix = false
        store.onSecond = {
            sawPrefix = source.groups.map(\.id) == ["first"]
            expect(source.settlementState(for: call.resolution) == .pending, "early groups are not terminal")
            expect(source.groups.first?.streams.first?.communityPlaybackGrant == store.admissionOwner?.lifetime,
                   "the early group carries the current grant")
            source.refresh(call: call)
        }
        source.refresh(call: call)
        await settled(source)
        store.onSecond = nil
        expect(sawPrefix, "the first provider is visible while the second is still running")
        expect(store.invocations == ["first", "second"] && source.groups.count == 2, "initial publication")
        expect(source.groups.first?.streams.first?.communityPlaybackGrant == store.admissionOwner?.lifetime,
               "only issued playback grants are attached to published source rows")
        let unsupported = JSProviderSource(providersFor: { _ in [] })
        unsupported.refresh(call: call)
        expect(unsupported.groups.isEmpty && source.groups.count == 2 && CommunityStreamGateway.shared.invalidations == 0,
               "an unrelated page with no providers cannot tear down a playing route")
        store.admissionOwner = .init()
        expect(source.publishedTarget == nil, "a prior viewer cannot authorize a later source assembly")
        store.invocations.removeAll()
        source.refresh(call: call)
        await settled(source)
        expect(store.invocations.count == 2, "same title must not replay another viewer's cache")
        store.epoch += 1
        expect(source.groups.isEmpty && CommunityStreamGateway.shared.invalidations == 1,
               "store retirement still clears the active page and its gateway routes")

        source.invalidateCachedResult(for: call.resolution)
        store.changeAtLookup = true
        store.invocations.removeAll()
        source.refresh(call: call)
        await settled(source)
        expect(store.invocations.isEmpty && source.groups.isEmpty, "a changed owner cannot start a provider after lookup")
        store.changeAtLookup = false
        source.invalidateCachedResult(for: call.resolution)
        store.changeDuringRun = true
        store.invocations.removeAll()
        source.refresh(call: call)
        await settled(source)
        expect(store.invocations == ["first"] && source.groups.isEmpty, "a stale provider cannot publish or invoke a peer")
        store.changeDuringRun = false

        source.invalidateCachedResult(for: call.resolution)
        store.onSecond = {
            expect(source.groups.map(\.id) == ["first"], "cancellation fixture has early rows")
            source.clearResults()
        }
        source.refresh(call: call)
        await settled(source)
        store.onSecond = nil
        expect(source.groups.isEmpty, "a cancelled run clears its prefix")
        store.invocations.removeAll()
        store.emptySecond = true
        source.refresh(call: call)
        await settled(source)
        expect(store.invocations == ["first", "second"], "a partial run is never replayed from cache")
        expect(source.groups.map(\.id) == ["first"] && source.settlementState(for: call.resolution) == .terminal,
               "an empty last provider settles without erasing the first")
        source.clearResults()
        source.refresh(call: call)
        expect(store.invocations.count == 2 && source.groups.map(\.id) == ["first"],
               "a completed run still supports immediate replay")
        source.invalidateCachedResult(for: call.resolution)
        store.onSecond = { store.epoch += 1 }
        source.refresh(call: call)
        await settled(source)
        store.onSecond = nil
        expect(source.publishedTarget == nil && source.groups.isEmpty, "revocation withdraws already visible rows")

        let a = CoreStream(url: "https://media.example/a", requestHeaders: ["Referer": "one"])
        let b = CoreStream(url: a.url, requestHeaders: ["Referer": "two"])
        let c = CoreStream(url: a.url, requestHeaders: ["referer": "two"])
        let result = JSProviderSource.merge(authorizedBy: .init(), [.init(id: "second", addon: "Second", streams: [b, c])],
                                            into: [.init(id: "first", addon: "First", streams: [a])])
        expect(result.flatMap(\.streams) == [a, b], "merge by request header semantics")
        if failures != 0 { exit(1) }
        print("Community provider source admission passed")
    }
}

@MainActor
final class JSProviderStore {
    static let shared = JSProviderStore()
    struct Owner: Equatable { let lifetime = UUID() }
    var admissionOwner: Owner? = .init()
    func playbackGrant(for owner: Owner) -> UUID? { admissionOwner == owner ? owner.lifetime : nil }
    @Published var epoch = 0
    @Published var userEnabled = true
    var isFeatureEnabled: Bool { userEnabled }
    var onSecond: (() -> Void)?
    var emptySecond = false
    var changeAtLookup = false
    var changeDuringRun = false
    var invocations: [String] = []

    func providers(forMediaType type: String) -> [JSInstalledProvider] {
        ["first", "second"].map { JSInstalledProvider(id: $0, name: $0, version: nil, supportedTypes: ["movie"],
                                                       hasSettings: false, code: "", codeDigest: "") }
    }
    func settingsJSON(for id: String) -> String { "{}" }
    func resolve() -> String {
        if changeAtLookup { admissionOwner = .init() }
        return "42"
    }
    func run(_ provider: JSInstalledProvider) -> [[String: Any]] {
        invocations.append(provider.id)
        if provider.id == "second" {
            onSecond?()
            if emptySecond { return [] }
        }
        if changeDuringRun { admissionOwner = .init() }
        return [["url": "https://media.example/a"]]
    }
}
enum SourceIndexIdentity {
    struct PublicationTarget: Sendable {
        let contentID = "tt1234567", titleID = "tt1234567"
        let season: Int? = nil, episode: Int? = nil
    }
    typealias TargetResolution = PublicationTarget
    struct MergeAuthorization {}
    static func validatedTarget(_ target: TargetResolution) -> PublicationTarget? { target }
    static func mergeAuthorization(published: PublicationTarget?, page: TargetResolution) -> MergeAuthorization? { .init() }
}
enum AuxiliarySourcePipeline { struct Call { let resolution: SourceIndexIdentity.TargetResolution } }
struct CoreStream: Equatable, Sendable {
    let url: String?
    let requestHeaders: [String: String]?
    var communityPlaybackGrant: UUID?
}
struct CoreStreamSourceGroup: Sendable { let id: String; let addon: String; let streams: [CoreStream] }
enum JSProviderStreamMapping {
    static func group(from raw: [[String: Any]], provider: JSInstalledProvider) -> CoreStreamSourceGroup? {
        guard !raw.isEmpty else { return nil }
        return .init(id: provider.id, addon: provider.name, streams: [.init(url: raw.first?["url"] as? String, requestHeaders: nil)])
    }
}
enum VXProbe { static func log(_ key: String, _ detail: String) {} }
enum VXProbeRedaction { static func identityToken(_ value: String) -> String { "" } }
enum TMDBClient { static func tmdbNumericID(imdbID: String, type: String) async -> Int? { nil } }
struct JSProviderRuntime {
    static let shared = Self()
    struct Invocation {
        let providerID: String, code: String, tmdbId: String, mediaType: String
        let season: Int?, episode: Int?, settingsJSON: String
    }
    func getStreams(_ invocation: Invocation) async -> Result<[[String: Any]], Error> { .success([]) }
}
@MainActor final class CommunityStreamGateway {
    static let shared = CommunityStreamGateway()
    private(set) var invalidations = 0
    func invalidateCommunity() { invalidations += 1 }
}

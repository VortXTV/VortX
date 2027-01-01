import Foundation

struct PlaybackMeta: Sendable {}

enum SeriesSourceSticky {
    struct Snapshot: Equatable, Sendable {}
}

// Provider/host seams only. The collector, deadline/pool and ordering under test are production source.
struct CoreStream: Decodable, Equatable, Sendable {
    let id: String
    var isTorrent = false
    var url: String?
    var infoHash: String?, nzbUrl: String?, name: String?, description: String?
    var fileIdx: Int?
    var behaviorHints: CoreStreamBehaviorHints?
    var communityPlaybackGrant: UUID?
    var requestHeaders: [String: String]? { behaviorHints?.proxyHeaders?.request }
    enum CodingKeys: String, CodingKey { case id, isTorrent, url, infoHash, behaviorHints }
    init(id: String, isTorrent: Bool = false, url: String? = nil, requestHeaders: [String: String]? = nil) {
        self.id = id; self.isTorrent = isTorrent; self.url = url
        behaviorHints = requestHeaders.map { .init(proxyHeaders: .init(request: $0)) }
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? url ?? ""
        infoHash = try c.decodeIfPresent(String.self, forKey: .infoHash)
        isTorrent = try c.decodeIfPresent(Bool.self, forKey: .isTorrent) ?? (url == nil && infoHash != nil)
        behaviorHints = try c.decodeIfPresent(CoreStreamBehaviorHints.self, forKey: .behaviorHints)
    }
}
struct StreamSource: Equatable, Sendable { let base: String; let name: String }
enum PlaybackSettings { nonisolated(unsafe) static var directLinksOnly = false }
@MainActor final class ProfileStore { static let shared = ProfileStore(); var activeID: UUID? = UUID() }
@MainActor enum ContinueWatchingPreferences { static var selectionEpoch: UInt64 = 0 }
@MainActor final class CredentialScopeRegistry {
    static let shared = CredentialScopeRegistry()
    private(set) var generation: UInt64 = 1
    func capture() -> UInt64 { generation }
    func isCurrent(_ capture: UInt64) -> Bool { capture == generation }
    func advance() { generation &+= 1 }
}
struct AddonResource: Decodable { let name: String; let types: [String]?; let idPrefixes: [String]? }
struct AddonManifest: Decodable { let id: String; let name: String; let types: [String]?; let idPrefixes: [String]?; let resources: [AddonResource] }
struct AddonDescriptor: Decodable { let transportUrl: String; let manifest: AddonManifest }
@MainActor final class StremioAccount {
    var credentialBoundaryGeneration: UInt64 = 0
    var streamSources: [StreamSource] = []
    var addons: [AddonDescriptor] = []
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var registryData: Data?
    var generation = UUID()
    func captureNativeEpisodeSourceRegistry() -> (data: Data, isCurrent: @MainActor () -> Bool)? {
        guard let data = registryData else { return nil }
        let captured = generation
        return (data, { self.generation == captured && self.registryData != nil })
    }
}
@MainActor class FixtureAuxiliary {
    static var neverSettles = false
    static var foreignPublication = false
    static var clearCount = 0
    var publishedTarget: SourceIndexIdentity.PublicationTarget?
    var streams: [CoreStream] { publishedTarget.map { [CoreStream(id: "E\($0.episode ?? -1)")] } ?? [] }
    func settlementState(for: SourceIndexIdentity.TargetResolution?) -> SourceContributorSettlement { Self.neverSettles ? .pending : .terminal }
    func clearResults() { Self.clearCount += 1; publishedTarget = nil }
    func begin(_ target: SourceIndexIdentity.TargetResolution) {
        publishedTarget = Self.foreignPublication ? SourceIndexIdentity.publicationTarget(.init(catalogID: "tt9999999", defaultVideoID: nil, currentVideoID: "E7", kind: .series), season: 1, episode: 7).target : target.target
    }
    static func merge(authorizedBy: SourceIndexIdentity.MergeAuthorization?, _ streams: [CoreStream], into groups: [CoreStreamSourceGroup]) -> [CoreStreamSourceGroup] {
        authorizedBy != nil ? groups + [CoreStreamSourceGroup(id: "aux", addon: "aux", streams: streams)] : groups
    }
}
@MainActor final class TorBoxSearchSource: FixtureAuxiliary {}
@MainActor final class SourceIndexServeSource: FixtureAuxiliary {}
@MainActor final class MediaServerSource {
    var publishedTarget: SourceIndexIdentity.MediaServerTarget?
    var groups: [CoreStreamSourceGroup] = []
    var settledGroups: [CoreStreamSourceGroup] {
        publishedTarget == nil || FixtureAuxiliary.neverSettles ? [] : groups
    }
    func settlementState(for: SourceIndexIdentity.MediaServerTarget?) -> SourceContributorSettlement { FixtureAuxiliary.neverSettles ? .pending : .terminal }
    func clearResults() { FixtureAuxiliary.clearCount += 1; publishedTarget = nil; groups = [] }
    func refresh(imdb: String?, season: Int?, episode: Int?, title: String?, publicationTarget: SourceIndexIdentity.MediaServerTarget?) {
        publishedTarget = FixtureAuxiliary.foreignPublication ? SourceIndexIdentity.mediaServerTarget(metaID: "foreign-E7") : publicationTarget
        groups = [.init(id: "media", addon: "media", streams: [.init(id: "E\(episode ?? -1)")])]
    }
    static func merge(authorizedBy: SourceIndexIdentity.MediaServerMergeAuthorization?, _ incoming: [CoreStreamSourceGroup], into groups: [CoreStreamSourceGroup]) -> [CoreStreamSourceGroup] {
        authorizedBy != nil ? groups + incoming : groups
    }
}
@MainActor enum AuxiliarySourcePipeline {
    static func refresh(target: SourceIndexIdentity.TargetResolution, torBox: TorBoxSearchSource, sourceIndex: SourceIndexServeSource, isSignedIn: Bool) {
        torBox.begin(target); sourceIndex.begin(target)
    }
}
/// Captures the collector's diagnostics lines; the production log writes them to disk.
final class DiagnosticsCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
    func drain() -> [String] { lock.lock(); defer { stored.removeAll(); lock.unlock() }; return stored }
}
enum DiagnosticsLog {
    static let capture = DiagnosticsCapture()
    static func log(_ category: String, _ message: String) { capture.append("[\(category)] \(message)") }
}
actor FetchProbe {
    var active = 0, peak = 0
    var starts: [String] = []
    var timeouts: [String: TimeInterval] = [:]
    func fetch(_ source: StreamSource, episode: String, timeout: TimeInterval) async -> EpisodeSourceCollection.Reply {
        timeouts[source.base] = timeout
        active += 1; peak = max(peak, active); starts.append(source.name)
        defer { active -= 1 }
        do { try await Task.sleep(for: .milliseconds(source.name == "0" ? 70 : 5)) } catch { return .failed }
        guard source.name != "failure" else { return .failed }
        return .answered(statusCode: 200, group: .init(id: source.base, addon: source.name, streams: [.init(id: episode)]))
    }
}

/// The real collector's URLSession and response decoder run against these wire fixtures. Held callbacks
/// remain pending through a registry edit so owner rejection is exercised after an actual metadata reply.
final class EpisodeFixtureState: @unchecked Sendable {
    private let condition = NSCondition()
    private var payloads: [String: Data] = [:]
    private var held: Set<String> = []
    private var requests: [URLRequest] = []
    private var active = 0, peak = 0
    func configure(_ payloads: [String: String], held: Set<String> = []) {
        condition.lock(); defer { condition.unlock() }
        self.payloads = payloads.mapValues { Data($0.utf8) }; self.held = held
        requests = []; active = 0; peak = 0
    }
    func reply(_ request: URLRequest) -> Data? {
        condition.lock(); defer { active -= 1; condition.unlock() }
        active += 1; peak = max(peak, active); requests.append(request)
        let path = request.url!.path
        while held.contains(path) { condition.wait() }
        return payloads[path]
    }
    func release(_ path: String) { condition.lock(); held.remove(path); condition.broadcast(); condition.unlock() }
    var snapshot: (requests: [URLRequest], peak: Int, active: Int) {
        condition.lock(); defer { condition.unlock() }; return (requests, peak, active)
    }
    func awaitRequest(_ path: String) async {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !snapshot.requests.contains(where: { $0.url?.path == path }) {
            precondition(ProcessInfo.processInfo.systemUptime < deadline, "fixture metadata request never started")
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
    func awaitIdle() async {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while snapshot.active != 0 {
            precondition(ProcessInfo.processInfo.systemUptime < deadline, "fixture response never retired")
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}
final class EpisodeFixtureProtocol: URLProtocol, @unchecked Sendable {
    static let state = EpisodeFixtureState()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "episode.fixture" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        DispatchQueue.global().async { [self] in
            let body = Self.state.reply(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: body == nil ? 404 : 200,
                                           httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let body { client?.urlProtocol(self, didLoad: body) }
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
@main enum EpisodeSourceCollectionTests {
    @MainActor static func main() async {
        func check(_ value: Bool, _ message: String) { precondition(value, message); print("PASS \(message)") }
        let sources = (0..<8).map { StreamSource(base: "https://fixture.invalid/\($0)", name: "\($0)") } + [.init(base: "https://fixture.invalid/failure", name: "failure")]
        func registry(_ sources: [StreamSource]) -> Data {
            try! JSONSerialization.data(withJSONObject: sources.map {
                ["transportUrl": $0.base + "/manifest.json", "manifest": ["name": $0.name, "resources": ["stream"], "types": ["series"]]] as [String: Any]
            })
        }
        CoreBridge.shared.registryData = registry(sources)
        let probe = FetchProbe()
        let fetch: EpisodeSourceCollection.Fetch = { await probe.fetch($0, episode: $1, timeout: $2) }
        let mountedE7 = [CoreStreamSourceGroup(id: "mounted", addon: "mounted", streams: [.init(id: "E7")])]
        let account = StremioAccount(); account.streamSources = sources
        let seriesID = "tt1234567"
        let owner = EpisodeSourceOwner(account: account)
        var completed = false
        let complete = Task { @MainActor in
            let result = await EpisodeSourceCollection.collect(seriesID: seriesID, videoID: "E8", season: 1, episode: 8, title: "Fixture",
                sources: owner.sources(for: "E8"), wantedAddon: "7", deadline: ProcessInfo.processInfo.systemUptime + 1,
                isSignedIn: false, fetch: fetch, isCurrent: { owner.isCurrent })
            completed = true
            return result
        }
        try? await Task.sleep(for: .milliseconds(20))
        check(!completed, "fast leg cannot open incomplete source set")
        let result = await complete.value!
        check(result.prefix(8).map(\.addon) == (0..<8).map(String.init), "registry order survives sticky priority, completion order and failed peer")
        check(result.flatMap(\.streams).allSatisfy { $0.id == "E8" }, "raw and auxiliary results belong only to E8")
        check(mountedE7[0].streams[0].id == "E7", "mounted E7 remains unchanged without a shared-slot input")
        let peak = await probe.peak, starts = await probe.starts
        check(peak == 5 && starts.prefix(5).contains("7"), "five-wide pool prioritizes remembered provider")
        let mixed = [CoreStreamSourceGroup(id: "mixed", addon: "mixed", streams: [.init(id: "torrent", isTorrent: true), .init(id: "direct")]),
                     CoreStreamSourceGroup(id: "torrent-only", addon: "torrent-only", streams: [.init(id: "torrent", isTorrent: true)])]
        PlaybackSettings.directLinksOnly = true
        check(EpisodeSourceCollection.displayGroups(mixed).flatMap(\.streams).map(\.id) == ["direct"], "direct-only removes torrent candidates and empty provider groups")
        PlaybackSettings.directLinksOnly = false
        check(EpisodeSourceCollection.displayGroups(mixed) == mixed, "normal mode preserves original direct and torrent inventory order")
        let preload = await EpisodeSourceCollection.rawGroups(sources: sources, episodeID: "E8", wantedAddon: "7",
            deadline: ProcessInfo.processInfo.systemUptime + 1, fetch: fetch)
        check(Array(result.prefix(8)) == preload, "preload and fallback share exact ordered raw candidates")
        await wantedAddonOutlivesBatch(check)

        FixtureAuxiliary.neverSettles = true
        let started = ProcessInfo.processInfo.systemUptime
        let deadlineResult = await EpisodeSourceCollection.collect(seriesID: seriesID, videoID: "E8", season: 1, episode: 8, title: nil,
            sources: sources, wantedAddon: nil, deadline: started + 0.025, isSignedIn: false, fetch: fetch, isCurrent: { true })
        check(deadlineResult != nil && ProcessInfo.processInfo.systemUptime - started < 0.5, "deadline returns bounded settled subset despite pending contributor")
        FixtureAuxiliary.neverSettles = false
        FixtureAuxiliary.foreignPublication = true
        let foreign = await EpisodeSourceCollection.collect(seriesID: seriesID, videoID: "E8", season: 1, episode: 8, title: nil,
            sources: [], wantedAddon: nil, deadline: ProcessInfo.processInfo.systemUptime + 1, isSignedIn: false, fetch: fetch, isCurrent: { true })
        check(foreign == [], "foreign auxiliary identity is never merged")
        FixtureAuxiliary.foreignPublication = false

        let capturedProfile = ProfileStore.shared.activeID
        let oldA = Task { @MainActor in
            await EpisodeSourceCollection.collect(seriesID: seriesID, videoID: "E8", season: 1, episode: 8, title: nil,
                sources: sources, wantedAddon: nil, deadline: ProcessInfo.processInfo.systemUptime + 1, isSignedIn: false, fetch: fetch, isCurrent: { owner.isCurrent })
        }
        try? await Task.sleep(for: .milliseconds(10))
        ProfileStore.shared.activeID = UUID(); ContinueWatchingPreferences.selectionEpoch += 1
        ProfileStore.shared.activeID = capturedProfile; ContinueWatchingPreferences.selectionEpoch += 1
        let newOwner = EpisodeSourceOwner(account: account)
        let newA = await EpisodeSourceCollection.collect(seriesID: seriesID, videoID: "E9", season: 1, episode: 9, title: nil,
            sources: [], wantedAddon: nil, deadline: ProcessInfo.processInfo.systemUptime + 1, isSignedIn: false, fetch: fetch, isCurrent: { newOwner.isCurrent })
        check(await oldA.value == nil && newA?.flatMap(\.streams).allSatisfy { $0.id == "E9" } == true, "profile ABA rejects old output without clearing replacement's sources")
        let cancelled = Task { @MainActor in
            await EpisodeSourceCollection.collect(seriesID: seriesID, videoID: "E8", season: 1, episode: 8, title: nil,
                sources: sources, wantedAddon: nil, deadline: ProcessInfo.processInfo.systemUptime + 1, isSignedIn: false, fetch: fetch, isCurrent: { true })
        }
        try? await Task.sleep(for: .milliseconds(10)); cancelled.cancel()
        check(await cancelled.value == nil, "parent cancellation rejects partial output")
        check(FixtureAuxiliary.clearCount == 18, "each isolated auxiliary owner cleaned exactly once")
        func rows(_ videoID: String, season: Int?, episode: Int?, fallback: Int? = nil) async -> [String]? {
            await EpisodeSourceCollection.collect(seriesID: seriesID, videoID: videoID,
                season: season, episode: episode, title: "Fixture", indexSeasonFallback: fallback,
                providers: [], wantedAddon: nil,
                deadline: ProcessInfo.processInfo.systemUptime + 1, isSignedIn: false, fetch: fetch,
                isCurrent: { true })?.map(\.addon)
        }
        check(await rows("E3", season: nil, episode: nil) == ["aux", "aux"],
              "missing episode coordinates retain shared contributors but never request a server movie")
        check(await rows("\(seriesID):1:3", season: 0, episode: 3) == ["aux", "aux"],
              "contradictory episode leaves the non-server collection unchanged")
        check(await rows("\(seriesID):0:3", season: 0, episode: 3) == ["aux", "aux", "media"],
              "explicit season-zero special still merges eligible server files")
        check(await rows("\(seriesID):0:3", season: nil, episode: 3, fallback: 0) == ["aux", "aux"],
              "the index keeps its display season without granting a server special")
        check(await rows("E3", season: nil, episode: 3, fallback: 2) == ["aux", "aux"],
              "a regular display season does not authorize an opaque episode")
        account.streamSources = []
        check(newOwner.isCurrent && newOwner.sources(for: "E8") == sources, "native-only inventory works without Stremio token or legacy sources")
        account.streamSources = Array(sources.reversed())
        check(newOwner.isCurrent && newOwner.sources(for: "E8") == sources, "different legacy order cannot replace native profile registry order")
        account.credentialBoundaryGeneration += 1
        check(newOwner.isCurrent && newOwner.sources(for: "E8") == sources, "legacy account publication cannot replace the captured native registry authority")
        let credentialOwner = EpisodeSourceOwner(account: account)
        check(credentialOwner.isCurrent, "native credential receipt starts current")
        CredentialScopeRegistry.shared.advance()
        check(!credentialOwner.isCurrent, "native credential epoch replacement retires the captured source owner without a registry change")
        let registryOwner = EpisodeSourceOwner(account: account)
        check(registryOwner.isCurrent, "fresh native source owner captures the replacement credential epoch")
        CoreBridge.shared.generation = UUID()
        check(!registryOwner.isCurrent, "acknowledged native registry generation independently retires a fresh credential receipt")
        CoreBridge.shared.registryData = nil
        let unavailable = EpisodeSourceOwner(account: account)
        check(!unavailable.isCurrent && unavailable.sources(for: "E8").isEmpty, "absent native registry fails closed without legacy fallback")
        CoreBridge.shared.registryData = registry(sources)
        let manifests = Data(#"[{"transportUrl":"https://fixture.invalid/config/manifest.json?key=fixture","manifest":{"name":"first","types":["series"],"idPrefixes":["tt"],"resources":["stream"]}},{"transportUrl":"https://fixture.invalid/movies/manifest.json","manifest":{"name":"movie","types":["movie"],"resources":["stream"]}},{"transportUrl":"https://fixture.invalid/override/manifest.json","manifest":{"name":"override","types":["movie"],"idPrefixes":["movie"],"resources":[{"name":"stream","types":["series"],"idPrefixes":["tt"]}]}},{"transportUrl":"https://fixture.invalid/inherit/manifest.json","manifest":{"name":"inherit","types":["series"],"idPrefixes":["tt"],"resources":[{"name":"stream","types":[]}]}},{"transportUrl":"https://fixture.invalid/meta/manifest.json","manifest":{"name":"meta","types":["series"],"resources":["meta"]}},{"transportUrl":"https://fixture.invalid/all/manifest.json","manifest":{"name":"all","types":["series"],"idPrefixes":["movie"],"resources":[{"name":"stream","idPrefixes":[]}]}}]"#.utf8)
        let inventory = try! JSONDecoder().decode(EpisodeSourceInventory.self, from: manifests)
        var withMalformed = try! JSONSerialization.jsonObject(with: manifests) as! [Any]
        withMalformed.insert(["transportUrl": "https://fixture.invalid/broken", "manifest": ["resources": ["stream"]]], at: 1)
        let partialInventory = try! JSONDecoder().decode(EpisodeSourceInventory.self, from: JSONSerialization.data(withJSONObject: withMalformed))
        check(partialInventory.sources(for: "tt123:1:8") == inventory.sources(for: "tt123:1:8"), "malformed descriptor fails closed per provider without losing valid registry peers")
        check(inventory.sources(for: "tt123:1:8").map(\.name) == ["first", "override", "inherit", "all"], "native resource/type/prefix eligibility preserves exact registry order")
        check(inventory.sources(for: "other").map(\.name) == ["all"], "explicit empty resource prefix overrides manifest constraint")
        check(inventory.providers(seriesID: "tt123", videoID: "tt123:1:8").map(\.source.name)
            == ["first", "override", "inherit", "meta", "all"], "metadata capability joins registry order without weakening stream-only eligibility")
        let movie = inventory.providers(seriesID: nil, videoID: "tt123", mediaType: "movie")
        check(movie.map(\.source.name) == ["movie"] && movie.first?.metadataID == nil,
              "movie lookup honors resource overrides without borrowing series-only providers")
        check(EpisodeSourceCollection.resourceURL(base: movie[0].source.base, resource: "stream", id: "tt123", mediaType: "movie")?.path == "/movies/stream/movie/tt123.json",
              "the read-only movie lookup uses the installed movie endpoint")
        check(inventory.providers(seriesID: nil, videoID: "tt123", mediaType: "../series").isEmpty &&
              EpisodeSourceCollection.resourceURL(base: movie[0].source.base, resource: "stream", id: "tt123", mediaType: "../movie") == nil,
              "a peer cannot choose a resource type or path")
        let url = EpisodeSourceCollection.resourceURL(base: inventory.sources(for: "tt123")[0].base, episodeID: "tt123:1:8/a?b")!
        check(url.query == "key=fixture" && url.absoluteString.contains("/config/stream/series/tt123:1:8%2Fa%3Fb.json?"), "configured query and path survive exact episode segment escaping")
        await mergeFixtures(check)
        await metadataFixtures(check)
        let receiptOwner = EpisodeSourceOwner(account: account)
        let receipt = EpisodeSourceReceipt(videoID: "E8", owner: receiptOwner)
        await EpisodeSourceCollection.$receipt.withValue(receipt) {
            _ = await EpisodeSourceCollection.collect(seriesID: seriesID, videoID: "E8", season: 1, episode: 8, title: nil,
                sources: sources, wantedAddon: nil, deadline: ProcessInfo.processInfo.systemUptime + 1, isSignedIn: false, fetch: fetch, isCurrent: { receiptOwner.isCurrent })
        }
        check(receipt.groups?.count == 11, "task-local cold handoff retains complete source set without changing stream schema")
        let heldReceipt = EpisodeSourceReceipt(videoID: "E8", owner: receiptOwner)
        let replacementReceipt = EpisodeSourceReceipt(videoID: "E8", owner: receiptOwner)
        heldReceipt.accept(mountedE7, videoID: "E7")
        check(heldReceipt.groups == nil && replacementReceipt.groups == nil, "different video and same-video replacement receipts do not share mutable groups")
        let foreignMeta: [String: Any] = ["base": "https://foreign.invalid", "path": ["resource": "meta", "type": "series", "id": "foreign"]]
        let exactBinding = EpisodeEngineBindingRequest.build(libraryID: seriesID, native: true, sourceBase: "https://fixture.invalid",
            residentMetaRequest: foreignMeta, residentSourceBase: "https://foreign.invalid")!
        check((exactBinding.metaRequest["path"] as? [String: Any])?["id"] as? String == seriesID
            && exactBinding.sourceBase == "https://fixture.invalid", "native binding uses exact incoming title rather than unrelated resident detail")
        check(EpisodeEngineBindingRequest.build(libraryID: seriesID, native: true, sourceBase: nil,
            residentMetaRequest: nil, residentSourceBase: nil) != nil, "native episode binding does not require resident detail")
        check(EpisodeEngineBindingRequest.build(libraryID: nil, native: true, sourceBase: nil,
            residentMetaRequest: foreignMeta, residentSourceBase: nil) == nil, "native missing title cannot borrow arbitrary resident attribution")
        check(EpisodeEngineBindingRequest.build(libraryID: seriesID, native: false, sourceBase: nil,
            residentMetaRequest: foreignMeta, residentSourceBase: nil) == nil, "legacy exact-title binding refuses unrelated resident request")
        let firstAttempt = UUID(), nextAttempt = UUID()
        check(EpisodeRefindCompletionPolicy.action(attempt: firstAttempt, active: firstAttempt, sameMediaGeneration: true,
            sameTarget: true, exited: false, cancelled: false) == .restoreFailure, "refind owner retirement restores terminal state for same mounted generation")
        check(EpisodeRefindCompletionPolicy.action(attempt: firstAttempt, active: nextAttempt, sameMediaGeneration: true,
            sameTarget: true, exited: false, cancelled: true) == .ignore, "late cancelled refind never clears successor latch")
        check(EpisodeRefindCompletionPolicy.action(attempt: firstAttempt, active: firstAttempt, sameMediaGeneration: false,
            sameTarget: true, exited: false, cancelled: true) == .clear, "cancelled or replaced media retires only its own old refind latch")
        var activeRefind: UUID? = firstAttempt
        var refinding = true, failed = false
        let heldRefind = Task { @MainActor in
            defer {
                let action = EpisodeRefindCompletionPolicy.action(attempt: firstAttempt, active: activeRefind,
                    sameMediaGeneration: true, sameTarget: true, exited: false, cancelled: Task.isCancelled)
                if action != .ignore { activeRefind = nil; refinding = false; failed = action == .restoreFailure }
            }
            return await EpisodeSourceCollection.collect(seriesID: seriesID, videoID: "E8", season: 1, episode: 8, title: nil,
                sources: sources, wantedAddon: nil, deadline: ProcessInfo.processInfo.systemUptime + 1,
                isSignedIn: false, fetch: fetch, isCurrent: { receiptOwner.isCurrent })
        }
        try? await Task.sleep(for: .milliseconds(10))
        ContinueWatchingPreferences.selectionEpoch += 1
        check(await heldRefind.value == nil && !refinding && failed, "held refind owner retirement clears overlay and restores same-target terminal failure")
        receipt.accept(mountedE7, videoID: "E8")
        check(receipt.groups?.first?.streams.first?.id == "E8", "retired receipt rejects a same-video late payload after owner ABA")
        let successorOwner = EpisodeSourceOwner(account: account)
        let successorReceipt = EpisodeSourceReceipt(videoID: "E8", owner: successorOwner)
        successorReceipt.accept(result, videoID: "E8")
        activeRefind = firstAttempt; refinding = true; failed = false
        let lateCancellation = Task { @MainActor in
            defer {
                let action = EpisodeRefindCompletionPolicy.action(attempt: firstAttempt, active: activeRefind,
                    sameMediaGeneration: true, sameTarget: true, exited: false, cancelled: Task.isCancelled)
                if action != .ignore { activeRefind = nil; refinding = false; failed = action == .restoreFailure }
            }
            return await EpisodeSourceCollection.collect(seriesID: seriesID, videoID: "E8", season: 1, episode: 8, title: nil,
                sources: sources, wantedAddon: nil, deadline: ProcessInfo.processInfo.systemUptime + 1,
                isSignedIn: false, fetch: fetch, isCurrent: { successorOwner.isCurrent })
        }
        try? await Task.sleep(for: .milliseconds(10))
        activeRefind = nextAttempt; lateCancellation.cancel()
        check(await lateCancellation.value == nil && refinding && !failed && activeRefind == nextAttempt
            && successorReceipt.groups == result, "held cancelled refind cannot clear successor overlay or source receipt")
        await demandedPanel(account: account, check: check)
        await watchedAdvance(owner: EpisodeSourceOwner(account: account), check: check)
        func source(_ path: String) -> String { try! String(contentsOfFile: path, encoding: .utf8) }
        func region(_ text: String, _ start: String, _ end: String) -> String {
            let tail = text.components(separatedBy: start).last!
            precondition(tail != text && tail.contains(end)); return tail.components(separatedBy: end).first!
        }
        let ios = source("app/SourcesiOS/iOSDetailView.swift"), tv = source("app/SourcesTV/TVPlayerView.swift")
        typealias Panel = TVSourcePanelPolicy
        check([0, 1, 4].allSatisfy { Panel.canOpen(playable: $0, hasOnlineTitle: true) }
            && !Panel.canOpen(playable: 0, hasOnlineTitle: false)
            && !Panel.canOpen(playable: 1, hasOnlineTitle: false),
            "TV Sources stays reachable across zero, one and many results for an online title")
        check(Panel.status(playable: 0, pending: true) == "Finding sources…"
            && Panel.status(playable: 1, pending: true) == "Finding more sources…"
            && Panel.status(playable: 0, pending: false) == "No playable sources found."
            && Panel.status(playable: 1, pending: false) == "One playable source"
            && Panel.status(playable: 2, pending: false) == nil,
            "TV distinguishes searching, partial, settled empty, one and many")
        let e7 = Panel.Target(titleID: seriesID, videoID: "E7", sourceGeneration: 1, episodeGeneration: 1)
        let e8 = Panel.Target(titleID: seriesID, videoID: "E8", sourceGeneration: 1, episodeGeneration: 2)
        let selectedStream = CoreStream(id: "same", requestHeaders: ["X-Test": "a"])
        let selectedOrigin = SourceOrigin(id: sources[0].base, addon: sources[0].name)
        let selectedGroup = CoreStreamSourceGroup(id: selectedOrigin.id, addon: selectedOrigin.addon, streams: [selectedStream])
        let otherGroup = CoreStreamSourceGroup(id: sources[1].base, addon: selectedOrigin.addon, streams: [selectedStream])
        let changedGroup = CoreStreamSourceGroup(id: selectedOrigin.id, addon: selectedOrigin.addon,
            streams: [.init(id: "same", requestHeaders: ["X-Test": "b"])])
        CoreBridge.shared.registryData = registry(sources)
        func displayedRow() -> Panel.Row {
            Panel.Row(target: e8, owner: EpisodeSourceOwner(account: account), revision: 3,
                      origin: selectedOrigin, stream: selectedStream)
        }
        let picked = displayedRow()
        let claimed = Panel.Target(titleID: seriesID, videoID: "E8", sourceGeneration: 2, episodeGeneration: 2)
        let otherTitle = Panel.Target(titleID: "different", videoID: "E8", sourceGeneration: 2, episodeGeneration: 2)
        check(picked.admits(current: e8, revision: 3, groups: [otherGroup, selectedGroup])
            && !picked.admits(current: e7, revision: 3, groups: [selectedGroup])
            && !picked.admits(current: claimed, revision: 3, groups: [selectedGroup])
            && !picked.admits(current: e8, revision: 4, groups: [selectedGroup])
            && !picked.admits(current: e8, revision: 3, groups: [otherGroup])
            && !picked.admits(current: e8, revision: 3, groups: [changedGroup])
            && !picked.admits(current: e8, revision: 3, groups: [selectedGroup, selectedGroup]),
            "TV displayed picks reject replaced links, credentials, origin and duplicate groups before resolving")
        check(picked.admits(current: claimed, revision: 3, claimedGeneration: 2, groups: [selectedGroup])
            && !picked.admits(current: otherTitle, revision: 3, claimedGeneration: 2, groups: [selectedGroup])
            && !picked.admits(current: claimed, revision: 3, claimedGeneration: 2, groups: [changedGroup]),
            "TV manual resolution claims just its own source generation and keeps the original title and full row")
        CredentialScopeRegistry.shared.advance()
        check(!picked.admits(current: e8, revision: 3, groups: [selectedGroup])
            && !picked.admits(current: claimed, revision: 3, claimedGeneration: 2, groups: [selectedGroup]),
            "TV same-title credential rotation blocks both pending dispatch and a late mount")
        let oldRegistry = displayedRow()
        CoreBridge.shared.generation = UUID()
        CoreBridge.shared.registryData = registry(Array(sources.dropFirst()))
        check(!oldRegistry.admits(current: e8, revision: 3, groups: [selectedGroup])
            && !oldRegistry.admits(current: claimed, revision: 3, claimedGeneration: 2, groups: [selectedGroup])
            && !displayedRow().admits(current: e8, revision: 3, groups: [selectedGroup]),
            "TV removed providers cannot reuse a cached row or revive it from an old detail response")
        CoreBridge.shared.registryData = registry(sources)
        CoreBridge.shared.generation = UUID()
        func missing(_ previous: Panel.Target?, registered: Int = 0, groups: Bool = false, advancing: Bool = false) -> Bool {
            Panel.needsLookup(target: e8, requested: previous, hasGroups: groups,
                              registered: registered, ownedByAdvance: advancing)
        }
        check(missing(nil) && missing(e7) && !missing(e8) && !missing(nil, registered: 1)
            && !missing(nil, groups: true) && !missing(nil, advancing: true),
            "TV requests a missing episode once without racing registered, retained or advancing sources")
        check(tv.contains("if canOpenSources { c.append(.sources) }")
            && tv.contains("if canOpenSources { ctrlButton(.sources,")
            && tv.contains("hasOtherSources: canOpenSources"),
            "TV remote, gamepad and visible Sources use the same pending-capable gate")
        let opening = region(tv, "private func openPanel(", "private func closePanel()")
        let sourceRows = region(tv, "private func sourceRows()", "private func audioLanguageFilterRows()")
        check(opening.contains("if kind == .sources { requestMissingEpisodeSources() }")
            && !sourceRows.contains("requestMissingEpisodeSources()") && !sourceRows.contains("core.loadMeta(")
            && sourceRows.contains("TVSourcePanelPolicy.status(") && sourceRows.contains("sources.close")
            && sourceRows.contains("resolveAndSwitchStream(row)"),
            "TV opens missing sources once outside row rendering, offers an exit and uses the guarded switch")
        let panelGroups = region(tv, "private var sourcePanelGroups:", "private func playableURL(")
        let availability = region(tv, "private func sourcePanelProgress(", "private func requestMissingEpisodeSources()")
        let lookup = region(tv, "private func requestMissingEpisodeSources()", "private var hasQualityOptions:")
        check(availability.contains("owned.titleID == target.titleID")
            && availability.contains("isolatedEpisodeSourceOwner?.isCurrent == true")
            && availability.contains("selectedMetaID == target.titleID")
            && availability.contains("core.streamLoadProgress(forStreamId: target.videoID)")
            && lookup.contains("sourcePanelProgress(for: target)") && sourceRows.contains("sourcePanelProgress(for: key)")
            && !lookup.contains("core.streamLoadProgress(") && !sourceRows.contains("core.streamLoadProgress("),
            "TV lookup and pending state ignore retained and resident progress for a covered title with the same video ID")
        let qualityRows = region(tv, "case .quality:\n            // Best playable", "private func groupedTrackRows(")
        let switching = region(tv, "private func resolveAndSwitchStream(", "private func resetRuntimeForIssuedSourceSwitch(")
        let beforeClaim = switching.components(separatedBy: "sourceSwitchGeneration &+= 1").first!
        let beforeDispatch = region(switching, "let resolutionTask = Task", "let ref = await resolvedEpisodeRef(")
        let beforeMount = region(switching, "let ref = await resolvedEpisodeRef(", "if !switchStream(")
        check(panelGroups.contains("selectedMetaID == target.titleID")
            && panelGroups.contains("core.streamGroups(forStreamId: target.videoID)")
            && !panelGroups.contains("core.streamGroups()") && panelGroups.contains("owned.titleID == target.titleID")
            && qualityRows.contains("resolveAndSwitchStream(row)") && qualityRows.contains("sourcePanelGroups")
            && sourceRows.contains("sourcePanelGroups")
            && beforeClaim.contains("admitsSourcePanelRow(row)")
            && beforeDispatch.contains("admitsSourcePanelRow(row, claimedGeneration: generation)")
            && beforeMount.contains("admitsSourcePanelRow(row, claimedGeneration: generation)")
            && beforeMount.contains("ref?.nativeUsenetLease?.close()")
            && switching.contains("selectedBase: row.origin.id"),
            "TV keeps source and quality scoped to one title, checks the displayed pick before paid dispatch and mount, and releases rejected leases")
        let routes = [region(ios, "func iOSResolveEpisodeStream(", "/// Resolve the frozen ordered list"),
            region(ios, "private func loadEpisodeStream(", "/// Builds a fresh fence"),
            region(tv, "private func play(episode", "/// FIRST-FRAME COMMIT"),
            region(source("app/SourcesTV/TVEpisodePanel.swift"), "func tvResolveEpisodeRequest(", "/// Tell the embedded server")]
        check(routes.allSatisfy { $0.contains("EpisodeSourceCollection.collect(") && !$0.contains("core.loadMeta") && !$0.contains("core.refindSources") && !$0.contains("core.streamLoadProgress") }, "every player/CW episode route uses isolated collection without global slot mutation/wait")
        check(routes.allSatisfy { $0.contains("EpisodeSourceOwner(core: core, account: account)") && $0.contains("SeriesSourceSticky.admits") }, "all episode routes retain owner and frozen source-choice fences")
        let player = source("app/Sources/PlayerScreen.swift")
        let admission = region(player, "private func goToEpisode(", "/// FIRST-FRAME COMMIT")
        check(!admission.contains("core.loadMeta") && admission.contains("EpisodeSourceCollection.$receipt.withValue") && admission.contains("sourceReceipt.groups ?? fallback"), "player admission consumes owned sources without shared detail mutation")
        check(admission.range(of: "let issued = switchStream(")!.lowerBound < admission.range(of: "deferredEpisodeSourceHydration = sourceReceipt.needsPanel ? (meta: es.meta, receipt: sourceReceipt) : nil")!.lowerBound, "prepared command issues before alternative collection is scheduled")
        check(!admission.contains("hydrateEpisodeSources(es.meta"), "alternative collection never races the incoming episode's cold open")
        for host in [player, tv] {
            let origin = region(host, "private var mountedOrigin:", "private var ownsWatchedRelease:")
            let refresh = region(host, "private func retainEpisodeSources(", "\n    }\n")
            check(origin.contains(".evidence") && origin.contains("isolatedEpisodeSourceOwner?.isCurrent == true")
                && refresh.contains("episodePanel") && refresh.contains("isolatedEpisodeSourceOwner?.isCurrent == true")
                && refresh.contains("mountedInstallation") && refresh.contains("curSourceStream"),
                "a partial refresh keeps accepted evidence under the same episode, profile and installation")
            let hydration = region(host, host == tv ? "private func hydrateEpisodeSourcesForPlayerUI(" : "private func hydrateEpisodeSources(", "\n    }\n")
            let beforeFetch = hydration.components(separatedBy: "await EpisodeSourceCollection.collect(").first ?? ""
            check(beforeFetch.contains("WatchedRelease.resumeEvidence") && beforeFetch.contains("owner.isCurrent")
                && beforeFetch.contains("playbackMutationTarget.stillOwnsCurrentContext") && beforeFetch.contains("startedFromResume")
                && beforeFetch.contains("core.streamGroups(forStreamId:") && beforeFetch.contains("installed: owner.installed")
                && hydration.contains("resume: resume") && refresh.contains("sameMount") && refresh.contains("resume"),
                "resume proof is scoped before fetching, rechecked on the same mount and separate from fresh choices")
            let rollback = region(host, "private func currentEpisodeSourceSnapshot()", "private func restoreEpisodeSourceSnapshot(")
            check(rollback.contains("groups: mountedSourceEvidence") && origin.contains("groups: mountedSourceEvidence"),
                  "rollback before the first frame preserves the mounted installation even when a partial refresh omits it")
            check(host.contains("episode advance declined reason="), "a refused transition names the failed gate without a URL")
        }
        check(player.contains("owner: owner, refreshing: true)") &&
              tv.contains("owner: sourceOwner, refreshing: true)") && tv.contains("owner: owner, refreshing: true)"),
              "both post-advance refreshes and TV background refresh protect the mounted proof")
        let advanceCommit = region(player, "private func commitPendingAdvanceOnFirstFrame(", "/// FOREGROUND RECONCILE")
        let loadFailure = region(player, "private func handleLoadFailure(", "guard autoRetryCount < maxAutoRetries")
        check(advanceCommit.contains("startDeferredEpisodeSourceHydration(for: pending.meta.videoId)")
            && loadFailure.contains("if pendingAdvance?.selectionReceipt?.directNext == nil {\n            startDeferredEpisodeSourceHydration(")
            && player.contains("private func presentTerminalLoadFailure() {\n        startDeferredEpisodeSourceHydration("),
              "a pending retry keeps its fresh provider reply until the first frame or a terminal failure")
        let tvFailure = region(tv, "private func handleLoadFailure(", "\n    }\n")
        let tvTerminal = region(tv, "private func presentTerminalLoadFailure()", "\n    }\n")
        let tvPending = tv.contains("private func hydratePendingEpisodeAfterFailure(")
            ? region(tv, "private func hydratePendingEpisodeAfterFailure(", "\n    }\n") : ""
        check(tvFailure.contains("hydratePendingEpisodeAfterFailure(terminal: false)") &&
              tvTerminal.contains("hydratePendingEpisodeAfterFailure(terminal: true)") &&
              tvPending.contains("terminal || receipt.directNext == nil") &&
              tvPending.contains("receipt.owner.isCurrent") &&
              tvPending.contains("sourcePanelRequest != target || directResumeSourceTask == nil") &&
              tvPending.contains("hydrateEpisodeSourcesForPlayerUI(pending.meta, remaining: receipt)"),
              "TV loads choices for an unproven episode and terminal failures without stealing the live retry reply")
        let resumeHydration = region(player, "private func hydrateDirectResumeMetadataForPlayerUI()", "private func hydrateDirectResumeSeriesInventory")
        check(resumeHydration.contains("if isEpisodePlaybackContext {") && resumeHydration.contains("hydrateEpisodeSources(current, owner: owner)\n            return"), "current-series resume sources cannot evict shared detail while movie route remains unchanged")
        let tvResume = region(tv, "private func hydrateDirectResumeMetadataForPlayerUI()", "private func hydrateDirectResumeSeriesInventory")
        check(tvResume.contains("EpisodeSourceCollection.collect(") && tvResume.contains("sourceTargetMeta?.videoId == current.videoId")
            && tvResume.contains("return\n        }\n        // Movie"), "TV current-series resume has its own exact-video source task and preserves movie route")
        let refind = region(tv, "private func refindSourcesAndRetry()", "/// Nudge subtitle sync")
        let exhaustion = region(tv, "private var sourcesExhausted:", "private var refindingOverlay:")
        check(exhaustion.contains("hasManualAlternative") && !exhaustion.contains("nextUntriedStream()"),
              "TV remains able to pick a different source when automatic recovery has no authority")
        check(refind.contains("if settled, hasManualAlternative") && refind.contains("openPanel(.sources)")
              && !refind.contains("if settled, nextUntriedStream() != nil"),
              "settled movie results reopen manual choice even with zero automatic candidates")
        check(refind.contains("if hasManualAlternative(in: groups)") && refind.contains("re-find fresh episode sources"),
              "episode refresh without the expired original row still offers deliberate choice")
        check(refind.contains("defer {") && refind.contains("EpisodeRefindCompletionPolicy.action") && refind.contains("episodeRefindAttempt == attempt"), "TV refind installs attempt-owned cleanup on every return")
        for host in [player, tv] {
            let reload = region(host, "private func retryLoad(resetAutoRetries: Bool = true, trailerRetry: TrailerRenditionRecovery.Retry? = nil,", "startLoadTimeout()")
            check(reload.contains("!resetAutoRetries, decodedQualityGateApplies")
                  && reload.contains("!WatchedRelease.admitsDirectURL(curURL ?? url)")
                  && reload.contains("pendingAdvance == nil ? curDebridRef : pendingAdvance?.debridRef"),
                  "delayed automatic retry rechecks direct link expiry without borrowing a prior episode's provider")
            let renewal = region(host, "if let freshRef = resolvedRef {", "startLoadTimeout()")
            check(renewal.contains("guard let issuedToken = load") && renewal.contains("presentTerminalLoadFailure()"),
                  "a refused fresh link terminates after invalidating the old player token")
            check(host.contains("WatchedRelease.engineBase(") && host.contains("selectedInstallation: mountedInstallation")
                  && host.contains("selectedInstallation: choice.installation)")
                  && host.contains("let selectedBase = closest?.base ?? recoveryChoice.flatMap("),
                  "switches and renewals bind the chosen installation when peer rows compare equal")
            check(host.contains("let nextHeaders = debridRef == nil ? stream.requestHeaders : nil"),
                  "resolved provider links never inherit the original row's proxy headers")
            let inventory = region(host, "private func admitIncomingEpisodeAudio(", "if decision == .accepted")
            let recheck = region(host, "private func recheckParkedAssetAfterTelemetry(", "handleProperty(")
            check(!inventory.contains("guard let pending = pendingAdvance, pending.loadToken == loadToken else { return true }")
                  && inventory.contains("decodedQualityGateApplies") && inventory.contains("pendingAdvance == nil")
                  && recheck.contains("pendingAdvance == nil") && recheck.contains("incomingAudioInventory.owner == loadToken"),
                  "Home and recovery without a pending episode verify actual tracks and can re-enter a parked first frame")
            check(inventory.contains("let selected = tracks.first(where: \\.selected)")
                  && inventory.contains("selectedLanguage: admission.id == nil ? selected?.lang : nil")
                  && inventory.contains("verifiedMember: canUseUntagged && admittedFile != nil")
                  && inventory.contains("sourceOwner.audioAdmission(release,")
                  && inventory.contains("committed: pendingAdvance == nil ? committedEpisodeAudio : nil")
                  && host.contains("pendingAdvance?.audioAdmission = admittedFile")
                  && host.contains("committedEpisodeAudio = pending.audioAdmission")
                  && host.contains("committedEpisodeAudio?.renewed(from: stream, at: failed,")
                  && inventory.contains("receipt: pendingAdvance?.selectionReceipt")
                  && inventory.contains("incomingAudioInventory.requestSelection(owner: loadToken"),
                  "the player verifies unlabelled members and requests a known track at most once")
            check(host.contains("incomingEpisodeChoice = initialPreparedChoice")
                  && host.contains("incomingEpisodeChoice = recoveryChoice"),
                  "Up next and an admitted replacement carry watched audio to auto-selection")
        }
        let reload = region(player, "private func loadIntoPlayer(", "sourceSwitchGeneration &+= 1")
        let claim = region(tv, "private func resolveAndSwitchStream(", "sourceSwitchGeneration &+= 1")
        let replacement = region(tv, "private func switchStream(to stream:", "curURL = newURL")
        check(reload.contains("if pendingAdvance == nil, case .mounted = nativeSource") &&
              reload.contains("committedEpisodeAudio?.reissuingMount(") &&
              claim.contains("if pendingAdvance == nil") && claim.contains("committedEpisodeAudio?.reissuingMount(") &&
              replacement.contains("committedEpisodeAudio = nil"),
              "same-file reloads and TV re-selection retain committed audio until actual replacement")
        check(tv.contains("let nextHeaders = selected.ref == nil ? s.requestHeaders : nil"),
              "TV cold episode advance separates debrid and direct request headers")
        let tvHome = source("app/SourcesTV/HomeView.swift"), iosHome = source("app/SourcesiOS/iOSRootView.swift")
        let rootTV = source("app/SourcesTV/RootTabView.swift")
        check(rootTV.contains("headers: req.debridRef == nil ? req.headers : nil")
                && ios.components(separatedBy: "headers: launch.debridRef == nil ? launch.headers : nil").count == 3
                && iosHome.contains("entry.debridService == nil && !refreshed ? entry.headers : nil")
                && tvHome.contains("entry.debridService == nil ? entry.headers : nil"),
              "launch and remembered links never forward add-on headers to a provider's replacement origin")
        for home in [tvHome, iosHome] {
            check(home.contains("proof.preparedRow(") && home.contains("sourceInstallation: preparedChoice?.installation")
                  && home.contains("preparedChoice: preparedChoice"),
                  "prepared launch cannot borrow an equal URL, change installations or lose watched tracks after a wait")
        }
        check(tvHome.contains("entry.replayRow(url: forceDirect || entry.torrent != true ? url : nil, resolved: forceDirect)")
              && iosHome.contains("entry.replayRow(url: refreshed ? playURL : nil, resolved: refreshed)"),
              "a resume through a debrid key keeps the file its add-on lists, so Next stays with that release")
        let handoff = region(tvHome, "guard let eps = await launchEpisodes(requirePreparedRow: startsUpNext)",
                             "let source = origin?.stream ?? resumeSource(entry: entry, url: resolvedURL, groups: groups)")
        check(handoff.contains("let origin = startsUpNext ? nil : entry.directEpisodeOrigin("),
              "a same-episode direct receipt must never supply the origin of an Up Next launch")
        check(handoff.contains("guard isActive, detailTarget == nil, upNextStartIsCurrent(upNextLock)") &&
              handoff.contains("let fresh = preparedUpNextEntry(item, profileID: pid)") &&
              handoff.contains("fresh.entry == entry, fresh.choice == preparedChoice") &&
              handoff.contains("AppleCWCard(item).acceptsPrepared(exact, target: next)") &&
              handoff.contains("resolveResume(item)\n                    return") && handoff.contains("groups = [exact]"),
              "same-owner late invalidation resolves a fresh resume without showing stale Details")
        let preparer = source("app/SourcesiOS/iOSNextEpisodePreparer.swift")
        check(preparer.contains("sourceOwner.automaticProviders(seriesID: context.seriesID, videoID: video.id, preferring: choice)")
            && tv.contains("sourceOwner.automaticProviders(seriesID: (curMeta ?? meta)?.libraryId, videoID: next.id, preferring: choice)"),
              "both preload lanes collect every eligible leg of the same exact-video watched installation")
        let explicitLines = (player + tv + ios + source("app/SourcesTV/TVEpisodePanel.swift")).components(separatedBy: "\n")
            .filter { $0.contains("for: ") && $0.contains("videoId:") }
        check(explicitLines.count == 10 && explicitLines.allSatisfy { $0.contains("libraryId:") }, "every owned explicit episode binding carries its exact library identity")
    }

    /// Hold every peer across selection and the first panel request. The watched legs can
    /// finish without letting a single unrelated resource off the network.
    private actor HeldPanel {
        var starts: [String] = []
        var active = 0, peak = 0, cancelled = 0
        var released = false
        let holdWatched: Bool
        init(holdWatched: Bool = false) { self.holdWatched = holdWatched }
        func release() { released = true }
        func waitForStarts(_ count: Int) async -> [String] {
            let end = ProcessInfo.processInfo.systemUptime + 1
            while starts.count < count && ProcessInfo.processInfo.systemUptime < end {
                try? await Task.sleep(for: .milliseconds(2))
            }
            return starts.sorted()
        }
        func reply(_ source: StreamSource, _ kind: String) async -> EpisodeSourceCollection.Reply {
            let id = source.name + kind
            starts.append(id)
            active += 1; peak = max(peak, active)
            defer { active -= 1 }
            while !released && (holdWatched || source.name != "W") {
                do { try await Task.sleep(for: .milliseconds(2)) }
                catch { cancelled += 1; return .failed }
            }
            return .answered(statusCode: 200, group: .init(id: source.base, addon: source.name,
                                                          streams: [.init(id: id)]))
        }
    }

    @MainActor static func demandedPanel(account: StremioAccount, check: (Bool, String) -> Void) async {
        let owner = EpisodeSourceOwner(account: account)
        let names = ["A", "W", "B", "C", "D", "E"]
        let providers = names.map { name in
            EpisodeSourceProvider(source: .init(base: "https://fixture.invalid/" + name, name: name),
                videoID: "E8", streamID: "E8", metadataID: "TITLE", matchesWatchedInstallation: name == "W")
        }
        @MainActor func lookup(_ purpose: EpisodeSourceCollection.Purpose, _ probe: HeldPanel,
                               refind: Bool = false) async -> [CoreStreamSourceGroup]? {
            await EpisodeSourceCollection.collect(seriesID: "TITLE", videoID: "E8", season: 1, episode: 8,
                title: nil, providers: providers, wantedAddon: "W", deadline: ProcessInfo.processInfo.systemUptime + 3,
                isSignedIn: false, purpose: purpose, refind: refind,
                fetch: { source, _, _ in await probe.reply(source, "s") },
                fetchMetadata: { source, _, _, _ in await probe.reply(source, "m") }, isCurrent: { true })
        }

        let receipt = EpisodeSourceReceipt(videoID: "E8", owner: owner)
        let probe = HeldPanel()
        let clears = FixtureAuxiliary.clearCount
        let early = await lookup(.advance(receipt), probe)
        check(await probe.waitForStarts(5) == ["Am", "As", "Bm", "Wm", "Ws"]
              && early?.flatMap(\.streams).map(\.id) == ["Wm", "Ws"] && FixtureAuxiliary.clearCount == clears,
              "demanded Next overlaps exactly three peer reads and admits only the complete watched installation")
        let panel = Task { @MainActor in await lookup(.remaining(receipt), probe) }
        check(await probe.waitForStarts(7) == ["Am", "As", "Bm", "Bs", "Cm", "Wm", "Ws"],
              "hydration fills the two released slots without starting another copy of a held peer")
        await probe.release()
        let full = await panel.value
        check(full?.prefix(names.count).flatMap(\.streams).map(\.id) == names.flatMap { [$0 + "m", $0 + "s"] }
              && full?.last?.addon == "media", "the full picker restores metadata and streams in installation order")
        let peak = await probe.peak
        check(await probe.starts.count == 12 && peak == NextEpisodePreparationBudget.addonConcurrencyLimit,
              "mixed-resource panel always stays five-wide across both phases with one read per resource")

        let isolated = HeldPanel()
        _ = await lookup(.advance(nil), isolated)
        check(await isolated.starts.sorted() == ["Wm", "Ws"], "a resolver without a player picker starts no peer reads")
        let pending = HeldPanel(holdWatched: true)
        let cancelled = Task { @MainActor in await lookup(.advance(receipt), pending) }
        _ = await pending.waitForStarts(5)
        cancelled.cancel()
        let stopped = await cancelled.value
        check(await pending.cancelled == 5 && stopped == nil, "cancelling demanded Next drains both watched and picker reads")
        let first = HeldPanel()
        _ = await lookup(.advance(receipt), first)
        _ = await first.waitForStarts(5)
        let refresh = HeldPanel()
        _ = await lookup(.advance(receipt), refresh, refind: true)
        let refreshed = await refresh.starts
        check(await first.cancelled == 3 && refreshed.sorted() == ["Wm", "Ws"],
              "re-find drains the old peer wave before one fresh watched lookup")
        let noVideo = providers.map { provider in
            EpisodeSourceProvider(source: provider.source, videoID: "", streamID: "", metadataID: "TITLE",
                                  matchesWatchedInstallation: provider.matchesWatchedInstallation)
        }
        let rejected = HeldPanel()
        await rejected.release()
        _ = await EpisodeSourceCollection.collect(seriesID: "TITLE", videoID: "", season: nil, episode: nil,
            title: nil, providers: noVideo, wantedAddon: "W", deadline: ProcessInfo.processInfo.systemUptime + 1,
            isSignedIn: false, purpose: .advance(EpisodeSourceReceipt(videoID: "", owner: owner)),
            fetch: { source, _, _ in await rejected.reply(source, "s") },
            fetchMetadata: { source, _, _, _ in await rejected.reply(source, "m") }, isCurrent: { true })
        check(await rejected.starts.isEmpty, "an empty episode cannot start a peer lookup")
        let retired = HeldPanel()
        _ = await lookup(.advance(receipt), retired)
        _ = await retired.waitForStarts(5)
        CoreBridge.shared.generation = UUID()
        let stale = await lookup(.remaining(receipt), retired)
        check(await retired.cancelled == 3 && stale == nil,
              "a retired registry cannot publish an old picker or start more work under a new owner")
        let replacement = EpisodeSourceReceipt(videoID: "E8", owner: EpisodeSourceOwner(account: account))
        let joining = HeldPanel()
        _ = await lookup(.advance(replacement), joining)
        let waiting = Task { @MainActor in await lookup(.remaining(replacement), joining) }
        _ = await joining.waitForStarts(7)
        CredentialScopeRegistry.shared.advance()
        await joining.release()
        let late = await waiting.value
        check(await joining.starts.count == 7 && late == nil,
              "credential replacement during a join prevents publication and all unstarted work")
    }

    @MainActor static func watchedAdvance(owner: EpisodeSourceOwner, check: (Bool, String) -> Void) async {
        let providers = ["0", "7", "1"].map { name in
            EpisodeSourceProvider(source: .init(base: "https://fixture.invalid/" + name, name: name),
                videoID: "E8", streamID: "E8", metadataID: name == "7" ? "TITLE" : nil,
                matchesWatchedInstallation: name == "7")
        }
        let metadata: EpisodeSourceCollection.MetadataFetch = { source, title, episode, _ in
            guard title == "TITLE", episode == "E8" else { return .failed }
            do { try await Task.sleep(for: .milliseconds(15)) } catch { return .failed }
            return .answered(statusCode: 200, group: .init(id: source.base, addon: source.name, streams: [.init(id: "embedded")]))
        }
        let handoff = EpisodeSourceReceipt(videoID: "E8", owner: owner)
        let probe = FetchProbe()
        let fetch: EpisodeSourceCollection.Fetch = { await probe.fetch($0, episode: $1, timeout: $2) }
        let start = ProcessInfo.processInfo.systemUptime
        let issued = await EpisodeSourceCollection.collect(seriesID: "TITLE", videoID: "E8", season: 1, episode: 8,
            title: nil, providers: providers, wantedAddon: "7", deadline: start + 1,
            isSignedIn: false, purpose: .advance(handoff), fetch: fetch, fetchMetadata: metadata, isCurrent: { owner.isCurrent })
        let duration = ProcessInfo.processInfo.systemUptime - start
        let requested = await probe.starts
        print("Cold advance elapsedMs=\(duration * 1_000) streamRequests=\(requested.count)")
        check(requested.contains("7") && issued?.map(\.addon) == ["7"],
              "only the watched installation reaches ranking during a cold advance")
        check(issued?.first?.streams.map(\.id) == ["embedded", "E8"],
              "the slower metadata leg still participates in exact-installation identity and ranking")
        let panel = await EpisodeSourceCollection.collect(seriesID: "TITLE", videoID: "E8", season: 1, episode: 8,
            title: nil, providers: providers, wantedAddon: "7", deadline: start + 1,
            isSignedIn: false, purpose: .remaining(handoff), fetch: fetch, fetchMetadata: metadata, isCurrent: { owner.isCurrent })
        check(panel?.map(\.addon) == ["0", "7", "1", "media"] && panel?[1] == issued?.first,
              "manual picker restores the full registry order and auxiliary rows")
        check(await probe.starts.sorted() == ["0", "1", "7"],
              "the manual picker reuses the just-finished lookup without repeating its stream request")
        let retry = EpisodeSourceReceipt(videoID: "E8", owner: owner)
        func advance(_ inventory: [EpisodeSourceProvider], refind: Bool = false,
                     fetch operation: @escaping EpisodeSourceCollection.Fetch) async -> [CoreStreamSourceGroup]? {
            await EpisodeSourceCollection.collect(seriesID: "TITLE", videoID: "E8", season: 1, episode: 8,
                title: nil, providers: inventory, wantedAddon: "7", deadline: ProcessInfo.processInfo.systemUptime + 1,
                isSignedIn: false, purpose: .advance(retry), refind: refind, fetch: operation, fetchMetadata: metadata,
                isCurrent: { owner.isCurrent })
        }
        guard let group = issued?.first else { return }
        func seed(deadline: TimeInterval = ProcessInfo.processInfo.systemUptime + 1) {
            retry.acceptWatched(group, seriesID: "TITLE", provider: providers[1], deadline: deadline)
        }
        func take(_ inventory: [EpisodeSourceProvider] = providers) -> CoreStreamSourceGroup? {
            retry.takeWatched(seriesID: "TITLE", videoID: "E8", providers: inventory)
        }
        seed()
        let fresh = await EpisodeSourceCollection.collect(seriesID: "TITLE", videoID: "E8", season: 1, episode: 8,
            title: nil, providers: providers, wantedAddon: "7", deadline: ProcessInfo.processInfo.systemUptime + 1,
            isSignedIn: false, purpose: .remaining(retry), refind: true, fetch: fetch, fetchMetadata: metadata, isCurrent: { owner.isCurrent })
        check(await probe.starts.count == 6 && fresh == panel && take() == nil,
              "explicit re-find bypasses and discards a pending reply")
        seed(deadline: ProcessInfo.processInfo.systemUptime - 1)
        check(take() == nil, "the original request deadline bounds reuse")
        seed()
        check(take([providers[0], providers[2]]) == nil && take() == nil,
              "a withdrawn installation cannot reappear through a second handoff")
        seed()
        check(take(providers + [providers[1]]) == nil, "ambiguous installation identity prevents reuse")
        seed()
        check(retry.takeWatched(seriesID: "other", videoID: "E8", providers: providers) == nil,
              "the same episode key in another series cannot borrow a reply")
        seed()
        check(retry.takeWatched(seriesID: "TITLE", videoID: "E7", providers: providers) == nil,
              "the same series cannot borrow a different episode reply")
        let pending = EpisodeSourceReceipt(videoID: "E8", owner: owner)
        let failedAddress = EpisodeSourceReceipt.DirectNext.RefusedFile(cause: .unavailable, location: 1,
                                                                       filename: nil, videoHash: nil)
        func carry(_ deadline: TimeInterval = ProcessInfo.processInfo.systemUptime + 1) {
            pending.acceptWatched(group, seriesID: "TITLE", provider: providers[1], deadline: deadline)
            retry.directNext = .init(seriesID: "TITLE", title: "Series", season: 1, episode: 8, current: .init(id: "E7"),
                                     excluded: [], audio: "en", rejected: [failedAddress])
            retry.inheritRemaining(from: pending)
        }
        let count = await probe.starts.count
        carry()
        let siblingRows = await advance(providers, fetch: fetch)
        check(await probe.starts.count == count && siblingRows == issued && take() == group,
              "a failed open ranks the remaining exact reply without another request")
        carry(0)
        let expired = await advance(providers, fetch: fetch)
        check(await probe.starts.count > count && expired == issued,
              "an answer from long ago is no answer any more")
        let late = await probe.starts.count
        carry(ProcessInfo.processInfo.systemUptime)
        let outlived = await advance(providers, fetch: fetch)
        check(await probe.starts.count == late && outlived == issued && retry.answeredFromPreparation,
              "after a slow open the first answer stays in use, by the rules of a prepared one")
        carry(0)
        let refound = await probe.starts.count
        carry()
        let refetch = await advance(providers, refind: true, fetch: fetch)
        check(await probe.starts.count > refound && refetch == issued,
              "explicit re-find cannot use another opening's reply")
        // A prepared start never asked the add-on. Its pick fails, and the whole prepared answer is still here.
        var opened = EpisodeSourceReceipt(videoID: "E8", owner: owner)
        opened.accept([.init(id: group.id, addon: group.addon, streams: [group.streams[1]])], videoID: "E8")
        opened.keepPrepared(group, seriesID: "TITLE")
        check(!opened.needsPanel && opened.groups?.first?.streams.count == 1 && !opened.answeredFromPreparation,
              "a prepared answer waits in the background and leaves the panel alone")
        let silent: EpisodeSourceCollection.Fetch = { _, _, _ in .failed }
        func hop(_ inventory: [EpisodeSourceProvider], series: String = "TITLE",
                 cause: EpisodeSourceReceipt.DirectNext.RefusedFile.Cause = .unavailable,
                 fetch operation: @escaping EpisodeSourceCollection.Fetch) async -> [CoreStreamSourceGroup]? {
            let next = EpisodeSourceReceipt(videoID: "E8", owner: owner)
            next.directNext = .init(seriesID: series, title: "Series", season: 1, episode: 8, current: .init(id: "E7"),
                                    excluded: [], audio: "en", rejected: [.init(cause: cause, location: 1, filename: nil, videoHash: nil)])
            next.inheritRemaining(from: opened)
            opened = next
            return await EpisodeSourceCollection.collect(seriesID: "TITLE", videoID: "E8", season: 1, episode: 8,
                title: nil, providers: inventory, wantedAddon: "7", deadline: ProcessInfo.processInfo.systemUptime + 1,
                isSignedIn: false, purpose: .advance(next), fetch: operation, fetchMetadata: metadata, isCurrent: { owner.isCurrent })
        }
        let watchedOnly = [EpisodeSourceProvider(source: providers[1].source, videoID: "E8", streamID: "E8",
                                                 metadataID: nil, matchesWatchedInstallation: true)]
        var asked = await probe.starts.count
        for turn in 1...2 {
            let kept = await hop(watchedOnly, fetch: fetch)
            check(await probe.starts.count == asked && kept == [group] && opened.answeredFromPreparation,
                  "copy \(turn) after a dead prepared pick comes from the prepared answer without a new question")
        }
        let renewed = await hop(watchedOnly, fetch: fetch)
        check(await probe.starts.count == asked + 1 && renewed?.first?.streams.map(\.id) == ["E8"] && !opened.answeredFromPreparation,
              "two more dead copies are reason enough to ask the add-on again")
        opened = EpisodeSourceReceipt(videoID: "E8", owner: owner)
        opened.keepPrepared(group, seriesID: "TITLE")
        for _ in 1...2 { _ = await hop(watchedOnly, fetch: fetch) }
        let unanswered = await hop(watchedOnly, fetch: silent)
        check(unanswered == [group] && opened.answeredFromPreparation,
              "an add-on that does not answer in time leaves the prepared copies in use")
        asked = await probe.starts.count
        let stays = await hop(watchedOnly, fetch: fetch)
        check(await probe.starts.count == asked && stays == [group], "with copies left a silent add-on is not waited for again")
        opened = EpisodeSourceReceipt(videoID: "E8", owner: owner)
        opened.keepPrepared(group, seriesID: "other")
        let borrowed = await hop(watchedOnly, fetch: silent)
        check(borrowed?.isEmpty == true, "no prepared answer after another series")
        opened = EpisodeSourceReceipt(videoID: "E8", owner: owner)
        opened.keepPrepared(group, seriesID: "TITLE")
        asked = await probe.starts.count
        let afterAudio = await hop(watchedOnly, cause: .audio, fetch: fetch)
        check(await probe.starts.count == asked + 1 && !opened.answeredFromPreparation && afterAudio?.isEmpty == false,
              "after a file in the wrong language the add-on is asked first")
        opened = EpisodeSourceReceipt(videoID: "E8", owner: owner)
        opened.keepPrepared(group, seriesID: "TITLE")
        let silentAudio = await hop(watchedOnly, cause: .audio, fetch: silent)
        check(silentAudio == [group] && !opened.keptWithoutAsking, "and its prepared answer stays for when it is silent")
        opened = EpisodeSourceReceipt(videoID: "E8", owner: owner)
        opened.keepPrepared(group, seriesID: "TITLE")
        let elsewhere = await hop([.init(source: providers[0].source, videoID: "E8", streamID: "E8",
                                         metadataID: nil, matchesWatchedInstallation: true)], fetch: silent)
        check(elsewhere?.isEmpty == true, "a prepared answer belongs to the installation that gave it")
        retry.directNext = nil
        seed()
        let unscoped = providers.map { record in
            EpisodeSourceProvider(source: record.source, videoID: record.videoID, streamID: record.streamID,
                                  metadataID: record.metadataID)
        }
        let broad = await advance(unscoped, fetch: fetch)
        check(broad == panel && retry.groups == panel && !retry.needsPanel,
              "legacy label-only advances retain the full inventory without a second fetch")
        let streamOnly = EpisodeSourceProvider(source: providers[1].source, videoID: "E8", streamID: "E8",
                                               metadataID: nil, matchesWatchedInstallation: true)
        seed()
        let failed = await advance([streamOnly], refind: true, fetch: { _, _, _ in .failed })
        check(failed?.isEmpty == true && retry.groups?.isEmpty == true && take() == nil,
              "a failed retry cannot hand off a stale first-attempt result")
        seed()
        CredentialScopeRegistry.shared.advance()
        check(take() == nil, "a replacement credential invalidates the one-shot reply")
        let attempts = await probe.starts
        let retired = await EpisodeSourceCollection.collect(seriesID: "TITLE", videoID: "E8", season: 1, episode: 8,
            title: nil, providers: providers, wantedAddon: "7", deadline: ProcessInfo.processInfo.systemUptime + 1,
            isSignedIn: false, purpose: .advance(retry), fetch: fetch, fetchMetadata: metadata, isCurrent: { true })
        check(await probe.starts == attempts && retired == nil,
              "a retired advance cannot use an unrelated current scope to make a new request")
    }

    /// The remembered add-on is often an aggregator that answers after the shared batch (16 to 36 s in the
    /// S2E15 incident load). Scaled down: the batch is 0.3 s and the remembered add-on answers at 0.9 s.
    @MainActor static func wantedAddonOutlivesBatch(_ check: (Bool, String) -> Void) async {
        let sources = ["Wanted", "R1", "R2"].map { (name: String) -> StreamSource in
            StreamSource(base: "https://late.invalid/\(name)", name: name)
        }
        let repeated = ["first", "watched"].map { id in
            EpisodeSourceProvider(source: StreamSource(base: "https://late.invalid/" + id, name: "Wanted"),
                                  videoID: "E8", streamID: "E8", metadataID: nil, matchesWatchedInstallation: id == "watched")
        }
        let exact = await EpisodeSourceCollection.rawGroups(providers: repeated, episodeID: "E8", wantedAddon: "wanted",
            deadline: ProcessInfo.processInfo.systemUptime + 20, fetchBudget: 0.25, fetch: lateFetch(wanted: .milliseconds(600)))
        check(exact.map(\.id) == [repeated[1].source.base],
              "the watched installation gets the extra time even when an earlier installation has the same name")
        let missing = await EpisodeSourceCollection.rawGroups(providers: [repeated[0]], episodeID: "E8", wantedAddon: "wanted",
            deadline: ProcessInfo.processInfo.systemUptime + 20, fetchBudget: 0.25, fetch: lateFetch(wanted: .milliseconds(600)))
        check(missing.isEmpty, "a missing watched installation cannot lend its extended deadline to a namesake")
        for legacy in [true, false] {
            var providers = repeated
            if legacy {
                for index in providers.indices { providers[index].matchesWatchedInstallation = nil }
            }
            let probe = FetchProbe()
            _ = await EpisodeSourceCollection.rawGroups(providers: providers, episodeID: "E8", wantedAddon: "wanted",
                deadline: ProcessInfo.processInfo.systemUptime + 20, wantedAddonReserve: nil,
                fetch: { await probe.fetch($0, episode: $1, timeout: $2) })
            let caps = await probe.timeouts
            let sticky = NextEpisodePreparationBudget.stickyAddonRequestTimeout
            check(caps[repeated[0].source.base] == (legacy ? sticky : NextEpisodePreparationBudget.addonRequestTimeout)
                  && caps[repeated[1].source.base] == sticky,
                  legacy ? "both label-only matches keep their in-batch timeout" : "only the watched installation gets the longer in-batch timeout")
        }
        let late = lateFetch(wanted: .milliseconds(900))
        _ = DiagnosticsLog.capture.drain()
        let started = ProcessInfo.processInfo.systemUptime
        let groups = await EpisodeSourceCollection.rawGroups(sources: sources, episodeID: "E8", wantedAddon: "wanted",
            deadline: started + 20, fetchBudget: 0.3, fetch: late)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let rows = groups.flatMap(\.streams).map(\.id)
        check(rows.contains("rel-A"), "the wanted add-on answering after the batch budget still contributes")
        check(rows.contains("R1-E8"), "a fast add-on inside the batch still contributes beside the wanted add-on")
        check(!rows.contains("R2-E8"), "a non-wanted add-on answering after the batch budget is still dropped")
        check(groups.map(\.addon) == ["Wanted", "R1"], "the wanted add-on's late rows keep account order")
        check(elapsed < 3, "collection ends when the wanted add-on answers, not at the end of its window")
        let answered = DiagnosticsLog.capture.drain()
        check(answered.count == 1 && answered[0].contains("outcome=rows:1") && answered[0].contains("window=extended")
              && answered[0].contains("addon=\(VXProbeRedaction.identityToken("wanted"))")
              && answered[0].contains("target=\(VXProbeRedaction.identityToken("E8"))") && answered[0].contains("attempt=1"),
              "one wanted add-on line per collection names its rows and extended window by token")
        check(!answered.joined().lowercased().contains("=wanted") && !answered.joined().contains("late.invalid")
              && !answered.joined().contains("E8"), "the wanted add-on line never carries the add-on name, address or episode")

        // The window is bounded by the attempt deadline less the reserve: 1.2 s to the deadline less a 0.4 s
        // reserve leaves 0.8 s, so an answer at 2 s is dropped there and logged as a timeout.
        let boundedStart = ProcessInfo.processInfo.systemUptime
        let bounded = await EpisodeSourceCollection.rawGroups(sources: sources, episodeID: "E8", wantedAddon: "Wanted",
            deadline: boundedStart + 1.2, fetchBudget: 0.3, wantedAddonReserve: 0.4, fetch: lateFetch(wanted: .seconds(2)))
        let boundedElapsed = ProcessInfo.processInfo.systemUptime - boundedStart
        check(bounded.map(\.addon) == ["R1"] && boundedElapsed > 0.6 && boundedElapsed < 1.5,
              "the wanted add-on waits past the batch but is dropped at the deadline less the resolution reserve")
        check(DiagnosticsLog.capture.drain().first?.contains("outcome=timeout window=extended budgetMs=") == true,
              "a wanted add-on cut by its own window logs a timeout")

        // Somebody waits: a lost question is asked once more beside the first one, and hanging details hold nothing back.
        actor Questions {
            private(set) var count = 0
            func ask() -> Int { count += 1; return count }
        }
        typealias Plan = @Sendable (Int) -> (wait: Double, rows: [String]?)
        func foreground(reserve: TimeInterval? = 0, metadata: Bool = false, _ plan: @escaping Plan) async -> (rows: [String], asked: Int, took: TimeInterval) {
            let questions = Questions(), start = ProcessInfo.processInfo.systemUptime
            let provider = EpisodeSourceProvider(source: sources[0], videoID: "E8", streamID: "E8", metadataID: metadata ? "TITLE" : nil,
                                                 matchesWatchedInstallation: true)
            let groups = await EpisodeSourceCollection.rawGroups(providers: [provider], episodeID: "E8", wantedAddon: sources[0].name,
                deadline: start + 2, fetchBudget: 0.2, wantedAddonReserve: reserve, patience: 0.5, fetch: { source, _, _ in
                    let answer = plan(await questions.ask())
                    do { try await Task.sleep(for: .seconds(answer.wait)) } catch { return .failed }
                    return answer.rows.map { .answered(statusCode: 200, group: .init(id: source.base, addon: source.name, streams: $0.map { .init(id: $0) })) } ?? .failed
                }, fetchMetadata: { _, _, _, _ in
                    do { try await Task.sleep(for: .seconds(30)) } catch { return .failed }
                    return .failed
                })
            return (groups.flatMap(\.streams).map(\.id), await questions.count, ProcessInfo.processInfo.systemUptime - start)
        }
        let lost = await foreground { $0 == 1 ? (30, nil) : (0.2, ["second"]) }
        check(lost.rows == ["second"] && lost.asked == 2 && lost.took > 0.5 && lost.took < 1.2, "a lost question is asked again: \(lost)")
        let slow = await foreground { $0 == 1 ? (0.9, ["first"]) : (30, nil) }
        check(slow.rows == ["first"] && slow.asked == 2 && slow.took < 1.4, "a slow answer to the first question still counts: \(slow)")
        let refusing = await foreground { $0 == 1 ? (0.9, ["first"]) : (0.1, nil) }
        check(refusing.rows == ["first"], "a refused second question does not end the first: \(refusing)")
        let quick = await foreground { _ in (0.1, nil) }
        check(quick.rows.isEmpty && quick.asked == 1 && quick.took < 0.45, "a quick refusal ends it at once: \(quick)")
        let silent = await foreground { _ in (30, nil) }
        check(silent.rows.isEmpty && silent.asked == 2 && silent.took > 1.6 && silent.took < 2.6, "silence ends with the window: \(silent)")
        let background = await foreground(reserve: 0.1) { _ in (0.9, ["first"]) }
        check(background.rows == ["first"] && background.asked == 1, "preparing ahead asks once: \(background)")
        // The second question belongs to whoever pressed. It never goes out for the next viewer.
        let viewer = ContinueWatchingPreferences.selectionEpoch
        for changes in [false, true] {
            let questions = Questions(), owner = EpisodeSourceOwner(account: StremioAccount()), start = ProcessInfo.processInfo.systemUptime
            let provider = EpisodeSourceProvider(source: sources[0], videoID: "E8", streamID: "E8", metadataID: nil, matchesWatchedInstallation: true)
            let change = Task { @MainActor in
                try? await Task.sleep(for: .seconds(0.2))
                if changes { ContinueWatchingPreferences.selectionEpoch += 1 }
            }
            _ = await EpisodeSourceCollection.collect(seriesID: "TITLE", videoID: "E8", season: 1, episode: 8, title: nil, providers: [provider],
                wantedAddon: sources[0].name, deadline: start + 21.5, isSignedIn: false, purpose: .advance(.init(videoID: "E8", owner: owner)), patience: 0.5,
                fetch: { _, _, _ in
                    _ = await questions.ask()
                    do { try await Task.sleep(for: .seconds(1)) } catch {}
                    return .failed
                }, isCurrent: { true })
            await change.value
            let asked = await questions.count
            check(asked == (changes ? 1 : 2), "another viewer gets no second question: \(changes) \(asked)")
        }
        ContinueWatchingPreferences.selectionEpoch = viewer
        let details = await foreground(metadata: true) { _ in (0.1, ["first"]) }
        check(details.rows == ["first"] && details.asked == 1 && details.took < 1.1, "hanging details do not hold back the listing: \(details)")
        _ = DiagnosticsLog.capture.drain()

        // No reserve keeps the remembered add-on inside the batch (the cold path): it is cut with the batch.
        let cold = await EpisodeSourceCollection.rawGroups(sources: sources, episodeID: "E8", wantedAddon: "Wanted",
            deadline: ProcessInfo.processInfo.systemUptime + 20, fetchBudget: 0.3, wantedAddonReserve: nil, fetch: late)
        check(cold.map(\.addon) == ["R1"], "without a reserve the wanted add-on stays inside the shared batch")
        check(DiagnosticsLog.capture.drain().first?.contains("outcome=batchCut window=batch") == true,
              "a wanted add-on cut by the shared batch says so")

        // A window that does not outlast the batch leaves the batch unchanged.
        let short = await EpisodeSourceCollection.rawGroups(sources: sources, episodeID: "E8", wantedAddon: "Wanted",
            deadline: ProcessInfo.processInfo.systemUptime + 0.5, fetchBudget: 0.3, wantedAddonReserve: 0.4, fetch: late)
        check(short.map(\.addon) == ["R1"] && DiagnosticsLog.capture.drain().first?.contains("window=batch") == true,
              "a reserve that leaves less than the batch keeps the wanted add-on in the batch")

        let refused: EpisodeSourceCollection.Fetch = { (source: StreamSource, episode: String, _: TimeInterval) async -> EpisodeSourceCollection.Reply in
            source.name == "Wanted" ? .answered(statusCode: 503, group: nil)
                : .answered(statusCode: 200, group: .init(id: source.base, addon: source.name, streams: [.init(id: "\(source.name)-\(episode)")]))
        }
        _ = await EpisodeSourceCollection.rawGroups(sources: sources, episodeID: "E8", wantedAddon: "Wanted",
            deadline: ProcessInfo.processInfo.systemUptime + 20, fetch: refused)
        check(DiagnosticsLog.capture.drain().first?.contains("outcome=http:503") == true, "a refusing wanted add-on logs its HTTP status")
        _ = await EpisodeSourceCollection.rawGroups(sources: sources, episodeID: "E8", wantedAddon: "Missing",
            deadline: ProcessInfo.processInfo.systemUptime + 20, fetch: refused)
        check(DiagnosticsLog.capture.drain().first?.contains("outcome=notInstalled") == true,
              "a remembered add-on missing from the account logs notInstalled")
        _ = await EpisodeSourceCollection.rawGroups(sources: sources, episodeID: "E8", wantedAddon: nil,
            deadline: ProcessInfo.processInfo.systemUptime + 20, fetch: refused)
        check(DiagnosticsLog.capture.drain().isEmpty, "no remembered add-on means no wanted add-on line")

        check(NextEpisodePreparationBudget.attemptTimeout - NextEpisodePreparationBudget.wantedAddonResolutionReserve >= 40,
              "a 36-second aggregator response fits before the playback-link reserve")
        check(NextEpisodePreparationBudget.wantedAddonResolutionReserve > 0
              && NextEpisodePreparationBudget.attemptTimeout - NextEpisodePreparationBudget.wantedAddonResolutionReserve
                 > NextEpisodePreparationBudget.addonFetchBudget,
              "a full attempt gives the remembered add-on longer than the shared batch")
        check(NextEpisodePreparationBudget.wantedAddonWindow(batch: 14, untilDeadline: 34, reserve: 10) == 24
              && NextEpisodePreparationBudget.wantedAddonWindow(batch: 14, untilDeadline: 20, reserve: 10) == nil
              && NextEpisodePreparationBudget.wantedAddonWindow(batch: 14, untilDeadline: 34, reserve: nil) == nil,
              "the remembered add-on window is the attempt deadline less the reserve, only when it outlasts the batch")
    }

    /// R1 answers at 10 ms; Wanted answers with its release `rel-A` and R2 with its own row after `wanted`.
    static func lateFetch(wanted: Duration) -> EpisodeSourceCollection.Fetch {
        { (source: StreamSource, episode: String, _: TimeInterval) async -> EpisodeSourceCollection.Reply in
            let delay: Duration = source.name == "R1" ? .milliseconds(10) : wanted
            do { try await Task.sleep(for: delay) } catch { return .failed }
            let row = source.name == "Wanted" ? "rel-A" : "\(source.name)-\(episode)"
            return .answered(statusCode: 200, group: CoreStreamSourceGroup(id: source.base, addon: source.name, streams: [.init(id: row)]))
        }
    }

    @MainActor static func mergeFixtures(_ check: (Bool, String) -> Void) async {
        let sources = ["first", "second", "empty", "failed", "timeout"].map {
            StreamSource(base: "https://episode.fixture/\($0)", name: "Same label")
        }
        let providers = sources.map { EpisodeSourceProvider(source: $0, videoID: "E2", streamID: "E2",
                                                             metadataID: $0 == sources[0] ? "TITLE" : nil) }
        let rows = (0..<48).map { CoreStream(id: "\($0)", url: "https://media.fixture/\($0)") }
        var granted = rows[0], hinted = rows[0], headers = rows[0]
        granted.communityPlaybackGrant = UUID()
        hinted.behaviorHints = .init(bingeGroup: "different")
        headers.behaviorHints = .init(proxyHeaders: .init(request: ["Referer": "different"]))
        let distinct = [granted, hinted, headers]
        let metadata = Array(rows.prefix(32)) + [rows[3], rows[0], rows[31]]
        let direct = Array(rows.suffix(32)) + distinct + distinct + [rows[47]]
        _ = DiagnosticsLog.capture.drain()
        let groups = await EpisodeSourceCollection.rawGroups(providers: providers, episodeID: "E2", wantedAddon: "Same label",
            deadline: ProcessInfo.processInfo.systemUptime + 2, fetch: { source, _, _ in
                if source == sources[2] { return .answered(statusCode: 204, group: nil) }
                if source == sources[3] { return .failed }
                if source == sources[4] { return .timedOut }
                let streams = source == sources[0] ? direct : [rows[0], rows[0]]
                return .answered(statusCode: 200, group: .init(id: "reply", addon: "reply", streams: streams))
            }, fetchMetadata: { _, _, _, _ in
                .answered(statusCode: 200, group: .init(id: "reply", addon: "reply", streams: metadata))
            })
        check(groups.map(\.id) == sources.prefix(2).map(\.base) && groups.map(\.addon) == ["Same label", "Same label"],
              "exact configured providers stay separate and no empty, failed or timed-out peer creates a group")
        check(groups.first?.streams == rows + distinct && groups.last?.streams == [rows[0]],
              "first and later reply duplicates collapse in metadata-first order without losing different grants, hints or headers")
        check(DiagnosticsLog.capture.drain().first?.contains("outcome=rows:51 ") == true,
              "wanted outcome counts the exact provider's distinct streams")
    }

    @MainActor static func metadataFixtures(_ check: (Bool, String) -> Void) async {
        precondition(URLProtocol.registerClass(EpisodeFixtureProtocol.self))
        defer { URLProtocol.unregisterClass(EpisodeFixtureProtocol.self) }
        let fixture = EpisodeFixtureProtocol.state
        let renewal = StreamSource(base: "https://episode.fixture/installed", name: "Test")
        for (type, id) in [("series", "tt123:1:8"), ("movie", "tt123")] {
            let path = "/installed/stream/\(type)/\(id).json"
            fixture.configure([path: #"{"streams":[{"url":"https://media.fixture/rotated.mp4"}]}"#])
            let result = await EpisodeSourceCollection.fetchStreams(
                renewal, episodeID: id, timeout: 8, refind: true, mediaType: type)
            let requests = fixture.snapshot.requests
            check(requests.count == 1 && requests[0].url?.path == path &&
                  requests[0].cachePolicy == .reloadIgnoringLocalCacheData &&
                  requests[0].value(forHTTPHeaderField: "Cache-Control") == "no-cache" &&
                  result.group?.id == renewal.base && result.group?.streams.first?.url == "https://media.fixture/rotated.mp4",
                  "one uncached stream request for the exact mounted \(type) resource")
        }
        let registry = #"[{"transportUrl":"https://episode.fixture/config/meta/manifest.json?key=fixture","manifest":{"id":"meta","name":"meta-only","types":["series"],"idPrefixes":["TITLE"],"resources":["meta"]}},{"transportUrl":"https://episode.fixture/mixed/manifest.json","manifest":{"id":"mixed","name":"mixed","types":["movie"],"resources":[{"name":"meta","types":["series"],"idPrefixes":["TITLE"]},{"name":"stream","types":["series"],"idPrefixes":["E"]}]}},{"transportUrl":"https://episode.fixture/stream/manifest.json","manifest":{"id":"stream","name":"stream-only","types":["series"],"resources":["stream"]}},{"transportUrl":"https://episode.fixture/wrong/manifest.json","manifest":{"id":"wrong","name":"wrong-video","types":["series"],"resources":["meta"]}},{"transportUrl":"https://episode.fixture/malformed/manifest.json","manifest":{"id":"malformed","name":"malformed","types":["series"],"resources":["meta"]}},{"transportUrl":"https://episode.fixture/foreign/manifest.json","manifest":{"id":"foreign","name":"foreign-title","types":["series"],"resources":["meta"]}}]"#
        let data = Data(registry.utf8), inventory = try! JSONDecoder().decode(EpisodeSourceInventory.self, from: data)
        // Legacy descriptors use the exact same manifest capabilities, not a widened StreamSource list.
        let legacyJSON = try! JSONSerialization.jsonObject(with: data) as! [[String: Any]]
        let objectResources = legacyJSON.map { row -> [String: Any] in
            var row = row, manifest = row["manifest"] as! [String: Any]
            manifest["resources"] = (manifest["resources"] as! [Any]).map { item -> Any in
                if let name = item as? String { return ["name": name] }; return item
            }; row["manifest"] = manifest; return row
        }
        let addons = try! JSONDecoder().decode([AddonDescriptor].self, from: JSONSerialization.data(withJSONObject: objectResources))
        let account = StremioAccount(); account.addons = addons; account.streamSources = inventory.sources(for: "E2")
        CoreBridge.shared.registryData = data; CoreBridge.shared.generation = UUID()
        let owner = EpisodeSourceOwner(account: account)
        let providers = owner.providers(seriesID: "TITLE", videoID: "E2")
        check(providers.map(\.source.name) == ["meta-only", "mixed", "stream-only", "wrong-video", "malformed", "foreign-title"],
              "native and legacy captured manifests retain metadata-only providers and exact registry order")
        check(inventory.sources(for: "E2").map(\.name) == ["mixed", "stream-only"], "metadata-only addon never receives a stream-resource request")
        check(inventory.providers(seriesID: "OTHER", videoID: "E2").first?.source.name == "mixed"
            && inventory.providers(seriesID: "OTHER", videoID: "E2").first?.metadataID == nil,
              "metadata prefixes match library ID independently from episode stream prefixes")
        let metaPath = "/config/meta/meta/series/TITLE.json"
        let payloads = [
            metaPath: #"{"meta":{"id":"TITLE","type":"series","videos":[{"id":"E1","streams":[{"url":"https://media.fixture/E1"}]},{"id":"E2","streams":[{"url":"https://media.fixture/E2","behaviorHints":{"proxyHeaders":{"request":{"Referer":"https://headers.fixture","Authorization":"fixture"}}}},{"infoHash":"0123456789012345678901234567890123456789"}]}]}}"#,
            "/mixed/meta/series/TITLE.json": #"{"meta":{"id":"TITLE","videos":[{"bad":"malformed sibling"},{"id":"E2","streams":[{"url":"https://media.fixture/shared"},{"url":"https://media.fixture/shared","behaviorHints":{"proxyHeaders":{"request":{"Referer":"different"}}}}]}]}}"#,
            "/mixed/stream/series/E2.json": #"{"streams":[{"url":"https://media.fixture/shared"},{"url":"https://media.fixture/stream"}]}"#,
            "/stream/stream/series/E2.json": #"{"streams":[{"url":"https://media.fixture/direct"}]}"#,
            "/wrong/meta/series/TITLE.json": #"{"meta":{"id":"TITLE","streams":[{"url":"https://media.fixture/wrong-title-level"}],"videos":[{"id":"E1","streams":[{"url":"https://media.fixture/wrong-E1"}]}]}}"#,
            "/malformed/meta/series/TITLE.json": #"{"meta":{"id":"TITLE","videos":"malformed"}}"#,
            "/foreign/meta/series/TITLE.json": #"{"meta":{"id":"OTHER","videos":[{"id":"E2","streams":[{"url":"https://media.fixture/foreign"}]}]}}"#
        ]
        fixture.configure(payloads)
        let preload = await EpisodeSourceCollection.rawGroups(providers: providers, episodeID: "E2", wantedAddon: "mixed",
            deadline: ProcessInfo.processInfo.systemUptime + 2)
        check(preload.map(\.addon) == ["meta-only", "mixed", "stream-only"], "real metadata-only and mixed replies survive malformed and wrong-identity peers")
        check(preload[0].streams.first?.url == "https://media.fixture/E2" && preload[0].streams.first?.requestHeaders?["Authorization"] == "fixture",
              "only exact E2 embedded streams and their playback headers survive decode")
        check(preload[1].streams.map(\.url) == ["https://media.fixture/shared", "https://media.fixture/shared", "https://media.fixture/stream"],
              "mixed addon merges metadata before stream responses and deduplicates only full stream equality")
        let wire = fixture.snapshot
        check(wire.requests.count == 7 && wire.peak <= 5 && wire.requests.contains(where: {
            $0.url?.path == metaPath && $0.url?.query == "key=fixture" && $0.value(forHTTPHeaderField: "User-Agent")?.contains("Apple TV") == true
        }), "production requests retain configured metadata path query and CDN user agent within five-wide pool")
        check(!wire.requests.contains(where: { $0.url?.path == "/stream/meta/series/TITLE.json" || $0.url?.path == "/config/meta/stream/series/E2.json" }),
              "collector never invents metadata or stream capability for source-only peers")
        fixture.configure(payloads)
        let reloaded = await EpisodeSourceCollection.rawGroups(providers: providers, episodeID: "E2", wantedAddon: "mixed",
            deadline: ProcessInfo.processInfo.systemUptime + 2, attemptSequence: 2)
        let updatedWire = fixture.snapshot
        check(reloaded.map(\.addon) == preload.map(\.addon) && updatedWire.requests.count == wire.requests.count
              && updatedWire.requests.allSatisfy { $0.cachePolicy == .reloadIgnoringLocalCacheData
                  && $0.value(forHTTPHeaderField: "Cache-Control") == "no-cache" }
              && Set(updatedWire.requests.compactMap(\.url)) == Set(wire.requests.compactMap(\.url)),
              "fresh episode lookup revalidates metadata and stream URLs without modifying signed queries")
        fixture.configure(payloads)
        let wrongSnapshot = await EpisodeSourceCollection.rawGroups(providers: providers, episodeID: "E1", wantedAddon: nil,
            deadline: ProcessInfo.processInfo.systemUptime + 1)
        check(wrongSnapshot.isEmpty && fixture.snapshot.requests.isEmpty, "an E2 capability snapshot cannot fetch or publish a different episode")
        FixtureAuxiliary.foreignPublication = true
        fixture.configure(payloads)
        let receipt = EpisodeSourceReceipt(videoID: "E2", owner: owner)
        let cold = await EpisodeSourceCollection.$receipt.withValue(receipt) {
            await EpisodeSourceCollection.collect(seriesID: "TITLE", videoID: "E2", season: 1, episode: 2, title: "Fixture",
                providers: providers, wantedAddon: "mixed", deadline: ProcessInfo.processInfo.systemUptime + 2,
                isSignedIn: false, isCurrent: { owner.isCurrent })
        }
        check(cold == preload && receipt.groups == preload, "cold fallback and already-complete source handoff include the same embedded preload inventory")
        PlaybackSettings.directLinksOnly = true
        check(EpisodeSourceCollection.displayGroups(preload).flatMap(\.streams).allSatisfy { !$0.isTorrent },
              "direct-only filtering also applies to embedded metadata streams")
        PlaybackSettings.directLinksOnly = false
        fixture.configure(payloads, held: [metaPath])
        let boundedStart = ProcessInfo.processInfo.systemUptime
        let bounded = await EpisodeSourceCollection.rawGroups(providers: providers, episodeID: "E2", wantedAddon: "mixed",
            deadline: boundedStart + 0.05)
        fixture.release(metaPath)
        check(bounded.map(\.addon) == ["mixed", "stream-only"] && ProcessInfo.processInfo.systemUptime - boundedStart < 0.5,
              "metadata timeout retains completed stream peers inside the same absolute deadline")
        await fixture.awaitIdle()
        fixture.configure(payloads, held: [metaPath])
        let retiredReceipt = EpisodeSourceReceipt(videoID: "E2", owner: owner)
        let held = Task { @MainActor in
            await EpisodeSourceCollection.$receipt.withValue(retiredReceipt) {
                await EpisodeSourceCollection.collect(seriesID: "TITLE", videoID: "E2", season: 1, episode: 2, title: nil,
                    providers: providers, wantedAddon: nil, deadline: ProcessInfo.processInfo.systemUptime + 2,
                    isSignedIn: false, isCurrent: { owner.isCurrent })
            }
        }
        await fixture.awaitRequest(metaPath)
        CoreBridge.shared.registryData = try! JSONSerialization.data(withJSONObject: Array(legacyJSON.dropFirst()))
        CoreBridge.shared.generation = UUID()
        fixture.release(metaPath)
        check(await held.value == nil && retiredReceipt.groups == nil && !owner.isCurrent,
              "held metadata callback from removed registry provider cannot publish E2 or a source receipt")
        CoreBridge.shared.registryData = data; account.addons = addons
        let replacementOwner = EpisodeSourceOwner(account: account)
        let replacementReceipt = EpisodeSourceReceipt(videoID: "E2", owner: replacementOwner)
        fixture.configure(payloads, held: [metaPath])
        let replaced = Task { @MainActor in
            await EpisodeSourceCollection.$receipt.withValue(replacementReceipt) {
                await EpisodeSourceCollection.collect(seriesID: "TITLE", videoID: "E2", season: 1, episode: 2, title: nil,
                    providers: replacementOwner.providers(seriesID: "TITLE", videoID: "E2"), wantedAddon: nil,
                    deadline: ProcessInfo.processInfo.systemUptime + 2, isSignedIn: false,
                    isCurrent: { replacementOwner.isCurrent })
            }
        }
        await fixture.awaitRequest(metaPath)
        var replacedRows = objectResources
        replacedRows[0]["transportUrl"] = "https://episode.fixture/replaced/manifest.json?key=new-fixture"
        CoreBridge.shared.registryData = try! JSONSerialization.data(withJSONObject: replacedRows)
        CoreBridge.shared.generation = UUID()
        fixture.release(metaPath)
        check(await replaced.value == nil && replacementReceipt.groups == nil && !replacementOwner.isCurrent,
              "same descriptor ID with replaced configured transport rejects held metadata and complete handoff")
        FixtureAuxiliary.foreignPublication = false
        // Restore the original fixture registry for the remaining lifecycle tests.
        CoreBridge.shared.registryData = try! JSONSerialization.data(withJSONObject: (0..<8).map {
            ["transportUrl": "https://fixture.invalid/\($0)/manifest.json", "manifest": ["name": "\($0)", "resources": ["stream"], "types": ["series"]]] as [String: Any]
        } + [["transportUrl": "https://fixture.invalid/failure/manifest.json", "manifest": ["name": "failure", "resources": ["stream"], "types": ["series"]]]])
    }
}

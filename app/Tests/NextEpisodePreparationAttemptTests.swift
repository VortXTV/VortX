import Foundation

// This executable deliberately compiles the production iOS preparer against small, typed
// dependency doubles. The async warm/settlement/cleanup path remains production code; only
// provider, resolver, transport, and model edges are inert and deterministic.

struct NextEpisodePreparationRequest: Equatable, Sendable {
    let episodeID: String
    let attemptSequence: Int
    let deadline: TimeInterval
    let nearCredits: Bool
    let protectedTorrentHash: String?
    let preparedRemuxGeneration: UInt64
    let resumeOnNext: Bool
    let prepareLocalAVPlayerRemux: Bool

    init(episodeID: String, attemptSequence: Int, deadline: TimeInterval, nearCredits: Bool,
         protectedTorrentHash: String?, preparedRemuxGeneration: UInt64 = 0,
         resumeOnNext: Bool = false,
         prepareLocalAVPlayerRemux: Bool = false) {
        self.episodeID = episodeID
        self.attemptSequence = attemptSequence
        self.deadline = deadline
        self.nearCredits = nearCredits
        self.protectedTorrentHash = protectedTorrentHash
        self.preparedRemuxGeneration = preparedRemuxGeneration
        self.resumeOnNext = resumeOnNext
        self.prepareLocalAVPlayerRemux = prepareLocalAVPlayerRemux
    }
}

enum NextEpisodePreparationBudget {
    static let addonFetchBudget: TimeInterval = 0.4
}

@MainActor
enum BoundedPreloadWorkPool {
    static func valueBeforeDeadline<Output>(_ deadline: TimeInterval,
                                            operation: @escaping () async -> Output) async -> Output? {
        guard deadline > ProcessInfo.processInfo.systemUptime, !Task.isCancelled else { return nil }
        return await operation()
    }
}

struct StreamSource: Sendable {
    let addon: String?
    var base: String { addon ?? "" }
}

struct AddonDescriptor: Sendable {}

struct EpisodeSourceProvider: Sendable {
    let videoID: String
    let source: StreamSource
    var matchesWatchedInstallation: Bool? = nil
    var isWatched: Bool { matchesWatchedInstallation == true && source.base == "source-a" }
}

enum PlaybackInstallation {
    static func token(for base: String, profile: String) -> String? { profile + "/" + base }
}

struct ResolvedPin: Sendable {}

struct CoreVideo: Sendable {
    var title: String? { nil }
    func episodeSourceTitle(for seriesID: String) -> String? { title }
    let id: String
    let season: Int?
    let episode: Int?
    let episodeNumber: Int
    let thumbnail: String?
}

struct PlaybackMeta: Sendable {
    let libraryId: String
    let videoId: String
    let type: String
    let name: String
    let poster: String?
    let season: Int?
    let episode: Int?
}

struct CoreStreamBehaviorHints: Sendable, Equatable {
    var videoSize: Int64? = nil
}

struct CoreStream: Sendable, Equatable {
    let id: String
    var url: String?
    var requestHeaders: [String: String]?
    let fixtureVideoID: String
    var behaviorHints: CoreStreamBehaviorHints? = nil
    var infoHash: String?
    var fileIdx: Int?
    var sources: [String]?
    var nzbUrl: String?
    var nzbUrls: [String]?
    var servers: [String]?
    var fileMustInclude: String?
    var externalUrl: String?
    var ytId: String?
    var vortxProvider: String?
    var isCommunityJavaScriptProvider: Bool { vortxProvider?.hasPrefix("jsplugin:") == true }
}

struct CoreStreamSourceGroup: Sendable {
    var id = "addon"
    let streams: [CoreStream]
}

final class PreparedTorrentEngineLease: @unchecked Sendable {}

// Mirrors production: only a raw torrent is gated by its head warm.
enum PreparedTorrentAdmissionPolicy {
    static func admitsWarm(rawTorrent: Bool, bytes: Int, elapsed: TimeInterval) -> Bool {
        !rawTorrent || bytes > 0
    }

    static func keepWarmTailRange(totalLength: Int?, headBytes: Int) -> ClosedRange<Int>? { nil }
}

final class VortXPreparedRemuxAttachment: @unchecked Sendable {
    init(handle: VortXPreparedRemuxHandle, ownerIdentity: VortXPreparedRemuxOwnerIdentity) {}
    func abandon(reason: String) {}
}

struct VortXPreparedRemuxHandle: Sendable {}

struct VortXPreparedRemuxOwnerIdentity: Sendable {
    let mediaID: String
    let generation: UInt64
    let sourceSignature: String
}

struct PlayerEpisodeStream: Sendable {
    let stream: CoreStream
    let url: URL
    let meta: PlaybackMeta
    let title: String
    let resume: Double
    let debridRef: String?
    let engineAddonBase: String?
    let preparationRequest: NextEpisodePreparationRequest
    let torrentPreparationLease: PreparedTorrentEngineLease?
    let preparedRemux: VortXPreparedRemuxAttachment?
    // Mirrors production: a defaulted last field, so the baseline preparer's initializer still compiles.
    var supplyingAddon: String? = nil
    var preparedAlternatives: [CoreStreamSourceGroup] = []
    var preparedAnswer: CoreStreamSourceGroup? = nil
    var transport: PreparedTransport? = nil
}

enum PreparedEpisodeRewarm: Sendable {
    case refreshed(PlayerEpisodeStream)
    case unconfirmed(failureStatus: Int?)
    case rejectedTorrent
}

struct DebridEpisode: Sendable {
    let season: Int
    let episode: Int
}

// This transport fixture never supplies an alternate-release ticket.
@MainActor final class EpisodeSourceReceipt {
    func considerAlternate(_ video: CoreVideo, from source: PlaybackMeta?,
                           groups: [CoreStreamSourceGroup], providers: [EpisodeSourceProvider],
                           choice: SeriesSourceSticky.Snapshot?, deadline: TimeInterval) async {
        preconditionFailure("unexpected alternate in transport fixture")
    }
}

enum EpisodeSourceCollection {
    @TaskLocal static var preparingAlternate: EpisodeSourceReceipt?
    @TaskLocal static var preparingFrom: (stream: CoreStream?, meta: PlaybackMeta?)?
}

struct EpisodeSourceOwner: @unchecked Sendable {
    let sources: [StreamSource]
    private let current: () -> Bool

    init(legacySources: [StreamSource], legacyAddons: [AddonDescriptor] = [],
         legacyIsCurrent: @escaping () -> Bool) {
        sources = legacySources
        current = legacyIsCurrent
    }

    var isCurrent: Bool { current() }

    // This harness isolates transport ownership after the source policy stage.
    func automaticGroups(_ groups: [CoreStreamSourceGroup], choice: SeriesSourceSticky.Choice?,
                         season: Int?, episode: Int?, episodeTitle: String? = nil,
                         watching: CoreStream? = nil, preparingFrom origin: PlaybackMeta? = nil,
                         checkingAudioFor title: String? = nil) -> [CoreStreamSourceGroup] {
        groups
    }

    func sources(for episodeID: String) -> [StreamSource] {
        sources
    }

    func providers(seriesID: String?, videoID: String) -> [EpisodeSourceProvider] {
        sources.map { EpisodeSourceProvider(videoID: videoID, source: $0) }
    }

    func watchedRelease(_ choice: SeriesSourceSticky.Snapshot?) -> (profile: String, installation: String)? {
        guard let choice, isCurrent, SeriesSourceSticky.admits(choice) else { return nil }
        return ("fixture", "fixture/source-a")
    }
}

struct StickySource: Sendable {
    let addon: String?
}

enum SeriesSourceSticky {
    typealias Snapshot = Choice
    struct Choice: Sendable {
        let seriesKey = "fixture-series"
        let source: StickySource
        let audioLanguage: String?
        var resolution: Int? = nil
        var keepsInstantSource = false
        fileprivate let revision: Int
    }

    private static let state = LockedStickyState()

    static func set(addon: String?) {
        state.set(addon: addon)
    }

    static func snapshot(for seriesID: String) -> Choice {
        state.snapshot()
    }

    static func admits(_ choice: Choice) -> Bool {
        state.admits(choice)
    }
}

private final class LockedStickyState: @unchecked Sendable {
    private let lock = NSLock()
    private var addon: String?
    private var revision = 0

    func set(addon: String?) {
        lock.lock()
        self.addon = addon
        revision += 1
        lock.unlock()
    }

    func snapshot() -> SeriesSourceSticky.Choice {
        lock.lock()
        defer { lock.unlock() }
        return .init(source: StickySource(addon: addon), audioLanguage: nil, revision: revision)
    }

    func admits(_ choice: SeriesSourceSticky.Choice) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return choice.revision == revision
    }
}

enum SourceIndexIdentity {
    enum Kind: Sendable { case series }

    struct Roles: Sendable {
        let catalogID: String
        let defaultVideoID: String?
        let currentVideoID: String
        let kind: Kind
    }

    struct Resolved: Sendable {
        let titleID: String
    }

    struct TargetResolution: Sendable, Equatable {
        let key: String
    }

    struct MediaServerTarget: Sendable, Equatable {
        let key: String
    }

    struct Publication: Sendable, Equatable {
        let key: String
    }

    static func resolve(_ roles: Roles) -> Resolved {
        .init(titleID: roles.catalogID)
    }

    static func publicationTarget(_ roles: Roles, season: Int, episode: Int?) -> TargetResolution {
        .init(key: "\(roles.catalogID)|\(roles.defaultVideoID ?? "")|\(roles.currentVideoID)|\(season)|\(episode ?? -1)")
    }

    static func mediaServerTarget(preferring target: TargetResolution, metaID: String,
                                  videoID: String) -> MediaServerTarget? {
        .init(key: target.key)
    }

    static func mediaServerTarget(preferring target: TargetResolution, metaID: String,
                                  videoID: String, season: Int?, episode: Int?) -> MediaServerTarget? {
        guard let season, let episode, season >= 0, episode > 0 else { return nil }
        return .init(key: target.key)
    }

    static func mergeAuthorization(published: Publication?, page: TargetResolution) -> String? {
        published?.key == page.key ? page.key : nil
    }

    static func mediaServerMergeAuthorization(published: Publication?, page: MediaServerTarget?) -> String? {
        guard let page, published?.key == page.key else { return nil }
        return page.key
    }
}

enum ProbeSettlementState: Sendable {
    case loading
    case settled
}

struct ProbeSettlementDecision: Sendable {
    let isSettled: Bool
}

enum SourceSettlementPolicy {
    enum RawState: Sendable { case terminal }

    static func decide(raw: RawState, auxiliary: [ProbeSettlementState],
                       deadlineExpired: Bool) -> ProbeSettlementDecision {
        .init(isSettled: deadlineExpired || auxiliary.allSatisfy { $0 == .settled })
    }
}

private final class AuxiliaryProbe: @unchecked Sendable {
    let kind: String
    let ordinal: Int
    private let lock = NSLock()
    private var state: ProbeSettlementState = .loading
    private var publication: SourceIndexIdentity.Publication?
    private var streamValues: [CoreStream] = []
    private var groupValues: [CoreStreamSourceGroup] = []
    private(set) var clearCount = 0

    init(kind: String, ordinal: Int) {
        self.kind = kind
        self.ordinal = ordinal
    }

    func refresh(target: SourceIndexIdentity.TargetResolution) {
        let videoID = target.key.split(separator: "|").dropFirst(2).first.map(String.init) ?? "unknown"
        let stream = CoreStream(
            id: "aux-\(kind)-\(ordinal)-\(videoID)",
            url: "http://fixture.test/\(videoID)/\(kind)",
            requestHeaders: nil,
            fixtureVideoID: videoID
        )
        lock.lock()
        publication = .init(key: target.key)
        streamValues = [stream]
        groupValues = [.init(streams: [stream])]
        // The first invocation settles at once. Every successor starts in the populated/loading state,
        // which is the race window under test. A shared baseline therefore exposes its snapshots to the
        // old invocation's eventual clearResults call.
        state = (ordinal == 1 && clearCount == 0 && refreshCount == 0)
            || FixtureWorld.probes.successorStartsSettled
            ? .settled : .loading
        refreshCount += 1
        lock.unlock()
    }

    private var refreshCount = 0

    func settlement(for target: SourceIndexIdentity.TargetResolution) -> ProbeSettlementState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    func publishedTargetValue() -> SourceIndexIdentity.Publication? {
        lock.lock()
        defer { lock.unlock() }
        return publication
    }

    func streamsValue() -> [CoreStream] {
        lock.lock()
        defer { lock.unlock() }
        return streamValues
    }

    func groupsValue() -> [CoreStreamSourceGroup] {
        lock.lock()
        defer { lock.unlock() }
        return groupValues
    }

    func settle() {
        lock.lock()
        state = .settled
        lock.unlock()
    }

    func clear() {
        lock.lock()
        clearCount += 1
        publication = nil
        streamValues = []
        groupValues = []
        lock.unlock()
    }

    func isLoadingAndPopulated() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return state == .loading && !streamValues.isEmpty
    }

    func isCleared() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return clearCount > 0 && streamValues.isEmpty && publication == nil
    }

    var isSuccessor: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ordinal >= 2 || refreshCount >= 2
    }
}

private final class ProbeRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var nextOrdinal: [String: Int] = [:]
    private var probesByKind: [String: [AuxiliaryProbe]] = [:]
    private(set) var successorStartsSettled = false

    func reset(successorStartsSettled: Bool) {
        lock.lock()
        nextOrdinal = [:]
        probesByKind = [:]
        self.successorStartsSettled = successorStartsSettled
        lock.unlock()
    }

    func make(kind: String) -> AuxiliaryProbe {
        lock.lock()
        let ordinal = (nextOrdinal[kind] ?? 0) + 1
        nextOrdinal[kind] = ordinal
        let probe = AuxiliaryProbe(kind: kind, ordinal: ordinal)
        probesByKind[kind, default: []].append(probe)
        lock.unlock()
        return probe
    }

    func allProbes() -> [AuxiliaryProbe] {
        lock.lock()
        defer { lock.unlock() }
        return probesByKind.values.flatMap { $0 }
    }

    func successorIsLoadingAndPopulated() -> Bool {
        lock.lock()
        let probes = probesByKind.values.flatMap { $0 }
        lock.unlock()
        let successors = probes.filter { $0.isSuccessor }
        return successors.count >= 3 && successors.allSatisfy { $0.isLoadingAndPopulated() }
    }

    func settleSuccessors() {
        allProbes().filter { $0.isSuccessor }.forEach { $0.settle() }
    }

    func successorWasCleared() -> Bool {
        allProbes().contains { $0.isSuccessor && $0.isCleared() }
    }
}

private enum FixtureWorld {
    static let probes = ProbeRegistry()
    // Hold a metadata read so cancellation and ABA races do not depend on a provider side effect.
    static let metadata = MetadataGate()
    static let media = MediaCalls()
    @MainActor static var rankedInput: [CoreStream] = []
    @MainActor static var requests: [EpisodeSourceProvider] = []

    static func reset(heldCalls: Set<Int>, successorStartsSettled: Bool = false) async {
        probes.reset(successorStartsSettled: successorStartsSettled)
        SeriesSourceSticky.set(addon: "source-a")
        await metadata.reset(heldCalls: heldCalls)
    }
}

private actor MediaCalls {
    private var events: [String] = []
    func record(_ event: String) { events.append(event) }
    func reset() { events.removeAll() }
    func snapshot() -> [String] { events }
}

private actor MetadataGate {
    struct Call: Sendable {
        let ordinal: Int
        let videoID: String
    }

    private var calls: [Call] = []
    private var heldCalls: Set<Int> = []
    private var waiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
    func reset(heldCalls: Set<Int>) {
        self.heldCalls = heldCalls
        calls = []
        waiters = [:]
    }

    func read(videoID: String) async -> Double {
        let ordinal = calls.count + 1
        calls.append(.init(ordinal: ordinal, videoID: videoID))
        guard heldCalls.contains(ordinal) else { return 0 }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters[ordinal, default: []].append(continuation)
        }
        return 0
    }

    func release(_ ordinal: Int) {
        heldCalls.remove(ordinal)
        let pending = waiters.removeValue(forKey: ordinal) ?? []
        pending.forEach { $0.resume() }
    }

    func releaseAll() {
        let pending = waiters.values.flatMap { $0 }
        waiters = [:]
        heldCalls = []
        pending.forEach { $0.resume() }
    }

    func callsSnapshot() -> [Call] { calls }
}

final class TorBoxSearchSource: @unchecked Sendable {
    private let probe = FixtureWorld.probes.make(kind: "torbox")

    var streams: [CoreStream] { probe.streamsValue() }
    var publishedTarget: SourceIndexIdentity.Publication? { probe.publishedTargetValue() }

    func refresh(target: SourceIndexIdentity.TargetResolution) { probe.refresh(target: target) }
    func settlementState(for target: SourceIndexIdentity.TargetResolution) -> ProbeSettlementState {
        probe.settlement(for: target)
    }
    func clearResults() { probe.clear() }

    static func merge(authorizedBy: String?, _ auxiliary: [CoreStream],
                      into groups: [CoreStreamSourceGroup]) -> [CoreStreamSourceGroup] {
        guard authorizedBy != nil else { return groups }
        return groups + auxiliary.map { .init(streams: [$0]) }
    }
}

final class SourceIndexServeSource: @unchecked Sendable {
    private let probe = FixtureWorld.probes.make(kind: "source-index")

    var streams: [CoreStream] { probe.streamsValue() }
    var publishedTarget: SourceIndexIdentity.Publication? { probe.publishedTargetValue() }

    func refresh(target: SourceIndexIdentity.TargetResolution) { probe.refresh(target: target) }
    func settlementState(for target: SourceIndexIdentity.TargetResolution) -> ProbeSettlementState {
        probe.settlement(for: target)
    }
    func clearResults() { probe.clear() }

    static func merge(authorizedBy: String?, _ auxiliary: [CoreStream],
                      into groups: [CoreStreamSourceGroup]) -> [CoreStreamSourceGroup] {
        guard authorizedBy != nil else { return groups }
        return groups + auxiliary.map { .init(streams: [$0]) }
    }
}

final class MediaServerSource: @unchecked Sendable {
    private let probe = FixtureWorld.probes.make(kind: "media-server")

    var groups: [CoreStreamSourceGroup] { probe.groupsValue() }
    var settledGroups: [CoreStreamSourceGroup] { groups }
    var publishedTarget: SourceIndexIdentity.Publication? { probe.publishedTargetValue() }

    func refresh(imdb: String, season: Int?, episode: Int?, title: String,
                 publicationTarget target: SourceIndexIdentity.MediaServerTarget?) {
        if let target {
            let publicationTarget = SourceIndexIdentity.TargetResolution(key: target.key)
            probe.refresh(target: publicationTarget)
        }
    }

    func settlementState(for target: SourceIndexIdentity.MediaServerTarget?) -> ProbeSettlementState {
        guard let target else { return .settled }
        return probe.settlement(for: .init(key: target.key))
    }
    func clearResults() { probe.clear() }

    static func merge(authorizedBy: String?, _ auxiliary: [CoreStreamSourceGroup],
                      into groups: [CoreStreamSourceGroup]) -> [CoreStreamSourceGroup] {
        guard authorizedBy != nil else { return groups }
        return groups + auxiliary
    }
}

enum AuxiliarySourcePipeline {
    static func refresh(target: SourceIndexIdentity.TargetResolution,
                        torBox: TorBoxSearchSource, sourceIndex: SourceIndexServeSource,
                        isSignedIn: Bool) {
        torBox.refresh(target: target)
        sourceIndex.refresh(target: target)
    }
}

@MainActor
func warmFetchEpisodeSourceGroups(sources: [StreamSource], request: NextEpisodePreparationRequest,
                                  wantedAddon: String?) async -> [CoreStreamSourceGroup] {
    FixtureWorld.rankedInput.isEmpty ? [] : [.init(streams: FixtureWorld.rankedInput)]
}

@MainActor
func warmFetchEpisodeSourceGroups(providers: [EpisodeSourceProvider], sources: [StreamSource],
                                  request: NextEpisodePreparationRequest,
                                  wantedAddon: String?) async -> [CoreStreamSourceGroup] {
    await warmFetchEpisodeSourceGroups(sources: sources, request: request, wantedAddon: wantedAddon)
}

@MainActor
func warmFetchEpisodeSourceGroups(providers: [EpisodeSourceProvider],
                                  request: NextEpisodePreparationRequest,
                                  wantedAddon: String?) async -> [CoreStreamSourceGroup] {
    FixtureWorld.requests += providers
    if !FixtureWorld.rankedInput.isEmpty {
        return await warmFetchEpisodeSourceGroups(sources: [], request: request, wantedAddon: wantedAddon)
    }
    guard let target = providers.first(where: \.isWatched) else { return [] }
    return [.init(streams: [.init(id: "watched", url: "http://fixture.test/\(target.videoID).mkv",
                                  requestHeaders: nil, fixtureVideoID: target.videoID)])]
}

@MainActor
func iOSDisplayGroups(_ groups: [CoreStreamSourceGroup]) -> [CoreStreamSourceGroup] { groups }

enum StreamRanking {
    static func rankedCandidates(_ groups: [CoreStreamSourceGroup], continuity: String?, binge: String?,
                                 pin: ResolvedPin?, sticky: StickySource, stickyAuthoritative: Bool,
                                 preserveChosenRelease: Bool, desiredAudioLanguage: String?,
                                 qualityFloor: Int? = nil, keepInstantSource: Bool = false, strictEpisode: Bool = false,
                                 episodeTitle: String? = nil,
                                 providerPenalty: (String) -> Int, debridCachedHashes: Set<String>) -> [CoreStream] {
        groups.flatMap(\.streams)
    }

    static func episodeAlternatives(_ groups: [CoreStreamSourceGroup], ranked: [CoreStream],
                                    selected: CoreStream) -> [CoreStreamSourceGroup] { [] }
    static func continuityLanguageMismatch(_ stream: CoreStream, desired: String?) -> Bool { false }
    static func signature(_ stream: CoreStream) -> String { stream.id }
    static func isDolbyVision(_ signature: String) -> Bool { false }
}

enum ProviderHealth {
    static func penaltyActive(addonName: String) -> Int { 0 }
}

enum DiagnosticsLog {
    static func log(_ category: String, _ message: String) {}
}

enum VXProbeRedaction {
    static func identityToken(_ raw: String?) -> String { raw == nil ? "-" : "<id>" }
}

enum BingePickDiagnostics {
    static func chosenAddonRows(_ groups: [CoreStreamSourceGroup], chosenAddon: String?, desiredAudio: String?,
                                debridCachedHashes: Set<String>) -> String? { nil }
    static func supplyingAddon(of stream: CoreStream, in groups: [CoreStreamSourceGroup], chosenAddon: String?) -> String? { nil }
}

@MainActor
func iOSResolveRankedEpisodeCandidate(_ candidates: [CoreStream], episode: DebridEpisode?,
                                      requireInstant: Bool = false, waitForLocalUsenetNode: Bool, deadline: TimeInterval,
                                      stillCurrent: @escaping () -> Bool)
    async -> (stream: CoreStream, url: URL, ref: String?)? {
    guard let candidate = candidates.first else { return nil }
    await FixtureWorld.media.record("playback resolver")
    return (candidate, candidate.url.flatMap { URL(string: $0) } ?? URL(string: "https://fixture.invalid/play")!, nil)
}

enum VortXPreparedRemuxCallerPolicy {
    enum Mode: Sendable { case fixtureUnavailable }
    enum WarmPath: Equatable, Sendable { case prefixRange, none }

    static func mode(avPlayerActive: Bool, mountIsOnDevice: Bool, rawTorrent: Bool,
                     dolbyVision: Bool, dolbyVisionRemuxEligible: Bool,
                     plainRemuxEligible: Bool) -> Mode? { nil }
    static func transportWarmPath(preparedMode: Mode?) -> WarmPath { .prefixRange }
}

enum PlayerEngineRouter {
    static func shouldDVRemux(url: URL) -> Bool { false }
    static func shouldPlainRemux(url: URL) -> Bool { false }
}

// This ownership fixture has no saved language preferences.
enum PlayerAutomaticCaptionChoice {
    @MainActor static func preparedAudio(_ media: PlaybackMeta, episodeAudio: String?) -> [String] {
        episodeAudio.map { [$0] } ?? []
    }
}

enum AVPlayerEngineController {
    static func prepareRemuxTransport(input: URL, headers: [String: String]?,
                                      mode: VortXPreparedRemuxCallerPolicy.Mode?,
                                      startAtSeconds: Double,
                                      ownerIdentity: VortXPreparedRemuxOwnerIdentity,
                                      initialAudioLanguages: [String]? = nil)
        async -> VortXPreparedRemuxHandle? {
        await FixtureWorld.media.record("remux")
        return nil
    }
}

enum BoundedRangeWarmup {
    struct Result: Sendable {
        var byteCount = 0
        var totalLength: Int? = nil
    }
    enum WarmupError: Error, Equatable {
        case rangeNotHonored(statusCode: Int)
        case transport
    }
    struct Receipt: Sendable {
        struct Hop: Sendable {
            let statusCode: Int
            let fromHost: String
            let toHost: String
        }
        var statusCode: Int? = nil
        var hops: [Hop] = []
        var finalURL: URL? = nil
        var contentType: String? = nil
        var totalLength: Int? = nil
        var logFields: String { "-" }
        static func mediaType(_ raw: String?) -> String? { raw }
    }
    struct Probe: Sendable {
        let result: Swift.Result<Result, WarmupError>
        let receipt: Receipt
    }
    // Inert: the fixture never warms a real link, so every probe proves nothing.
    static func probe(_ request: URLRequest, limit: Int) async -> Probe {
        await FixtureWorld.media.record("range probe")
        return Probe(result: .failure(.transport), receipt: Receipt())
    }
    static func fetch(_ request: URLRequest, limit: Int,
                      report: (@Sendable (Receipt) -> Void)? = nil) async throws -> Result {
        await FixtureWorld.media.record("range fetch")
        return .init()
    }
    static func fetch(_ request: URLRequest, range: ClosedRange<Int>,
                      report: (@Sendable (Receipt) -> Void)? = nil) async throws -> Result {
        await FixtureWorld.media.record("range fetch")
        return .init()
    }
}

func prepareWarmTorrentEngine(_ stream: CoreStream,
                              request: NextEpisodePreparationRequest) async -> PreparedTorrentEngineLease? {
    await FixtureWorld.media.record("torrent")
    return nil
}

func retireWarmTorrentEngine(_ lease: PreparedTorrentEngineLease, reason: String) {}

func iOSEngineAddonBase(for stream: CoreStream, in groups: [CoreStreamSourceGroup]) -> String? { "fixture" }

#if PREPARATION_OWNERSHIP_BASELINE
extension iOSNextEpisodePreparationContext {
    init(seriesID: String, seriesName: String, defaultSeason: Int, poster: String?, sources: [StreamSource],
         legacyAddons: [AddonDescriptor], continuity: String?, binge: String?, pin: ResolvedPin?, cachedHashes: Set<String>,
         videos: @escaping () -> [CoreVideo], resumeOffset: @escaping (PlaybackMeta) async -> Double,
         isCurrent: @escaping () -> Bool) {
        self.init(seriesID: seriesID, seriesName: seriesName, defaultSeason: defaultSeason, defaultVideoID: nil,
                  poster: poster, sources: sources, legacyAddons: legacyAddons, continuity: continuity, binge: binge,
                  pin: pin, cachedHashes: cachedHashes, signedInToVortX: false, videos: videos,
                  resumeOffset: resumeOffset, isCurrent: isCurrent)
    }
}
#endif

@MainActor
private func fixtureContext(videos: [CoreVideo]) -> iOSNextEpisodePreparationContext {
    iOSNextEpisodePreparationContext(
        seriesID: "fixture-series",
        seriesName: "Fixture Series",
        defaultSeason: 1,
        poster: nil,
        sources: [.init(addon: "peer"), .init(addon: "source-a")],
        legacyAddons: [],
        continuity: nil,
        binge: nil,
        pin: nil,
        cachedHashes: ["cached"],
        videos: { videos },
        resumeOffset: { await FixtureWorld.metadata.read(videoID: $0.videoId) },
        isCurrent: { true }
    )
}

private func request(episodeID: String, sequence: Int, generation: UInt64 = 0) -> NextEpisodePreparationRequest {
    .init(episodeID: episodeID, attemptSequence: sequence,
          deadline: ProcessInfo.processInfo.systemUptime + 3,
          nearCredits: false, protectedTorrentHash: nil,
          preparedRemuxGeneration: generation, prepareLocalAVPlayerRemux: false)
}

private func launch(_ preparer: iOSNextEpisodePreparer,
                    request: NextEpisodePreparationRequest,
                    context: iOSNextEpisodePreparationContext) -> Task<PlayerEpisodeStream?, Never> {
    Task { @MainActor in
        await preparer.warm(request, context: context)
    }
}

private func waitUntil(_ predicate: @escaping @Sendable () async -> Bool,
                       attempts: Int = 300) async -> Bool {
    for _ in 0..<attempts {
        if await predicate() { return true }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return false
}

@main
@MainActor
private enum NextEpisodePreparationAttemptTests {
    private static var passed = 0

    private static func expect(_ condition: Bool, _ message: String) {
        if condition {
            passed += 1
            print("PASS  \(message)")
        } else {
            print("FAIL  \(message)")
            exit(1)
        }
    }

    @MainActor
    private static func makePreparerAndContext(videos: [CoreVideo]) ->
        (iOSNextEpisodePreparer, iOSNextEpisodePreparationContext) {
        (iOSNextEpisodePreparer(), fixtureContext(videos: videos))
    }

    static func main() async {
        let videos = [
            CoreVideo(id: "E2", season: 1, episode: 2, episodeNumber: 2, thumbnail: nil),
            CoreVideo(id: "E3", season: 1, episode: 3, episodeNumber: 3, thumbnail: nil)
        ]

        #if !PREPARATION_OWNERSHIP_BASELINE
        await watchedPreparation(videos: videos)
        await noSpeculativeMedia(videos: videos)
        await expiredMetadataDoesNotPublish(videos: videos)
        #endif
        await coreHeldCancellationRace(videos: videos)
        await immediateSameKeyRearm(videos: videos)
        await abaRearm(videos: videos)
        await changedRemuxGenerationDoesNotReuseTask(videos: videos)
        await cancelThenLateOldCompletion(videos: videos)

        print("PASS  all next-episode attempt ownership checks (\(passed) assertions)")
    }

    #if !PREPARATION_OWNERSHIP_BASELINE
    private static func watchedPreparation(videos: [CoreVideo]) async {
        await FixtureWorld.reset(heldCalls: [])
        FixtureWorld.requests = []
        let (preparer, context) = makePreparerAndContext(videos: videos)
        let choice = SeriesSourceSticky.snapshot(for: context.seriesID)
        func eligible(_ sources: [StreamSource], seriesID: String = "fixture-series", current: Bool = true) -> [EpisodeSourceProvider] {
            let owner = EpisodeSourceOwner(legacySources: sources, legacyIsCurrent: { current })
            return owner.automaticProviders(seriesID: seriesID, videoID: "E2", preferring: choice)
        }
        expect(eligible(context.sources, seriesID: "other").isEmpty && eligible(context.sources, current: false).isEmpty,
               "a foreign series or retired owner cannot authorize the preparation lookup")
        expect(eligible(context.sources + [.init(addon: "source-a")]).isEmpty
               && eligible([.init(addon: "peer")]).isEmpty,
               "missing or ambiguous installations cause no preparation request")
        let first = await preparer.warm(request(episodeID: "E2", sequence: 1), context: context)
        let start = ProcessInfo.processInfo.systemUptime
        let next = await preparer.warm(request(episodeID: "E3", sequence: 1), context: context)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        print("Watched preparation elapsedMs=\(Int(elapsed * 1_000)) requests=\(FixtureWorld.requests.count) auxiliaries=\(FixtureWorld.probes.allProbes().count)")
        expect(first?.stream.fixtureVideoID == "E2" && next?.stream.fixtureVideoID == "E3",
               "preparation keeps each episode on its exact watched installation")
        expect(FixtureWorld.requests.map(\.videoID) == ["E2", "E3"] && FixtureWorld.requests.allSatisfy(\.isWatched),
               "preparation never requests a peer that cannot supply the watched installation")
        expect(FixtureWorld.probes.allProbes().isEmpty, "preparation never waits for unrelated server or index results")
    }

    private static func expiredMetadataDoesNotPublish(videos: [CoreVideo]) async {
        await FixtureWorld.reset(heldCalls: [1], successorStartsSettled: true)
        let (preparer, context) = makePreparerAndContext(videos: videos)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.25
        let attempt = NextEpisodePreparationRequest(episodeID: "E2", attemptSequence: 1,
            deadline: deadline, nearCredits: false, protectedTorrentHash: nil)
        let held = launch(preparer, request: attempt, context: context)
        expect(await waitUntil({ await FixtureWorld.metadata.callsSnapshot().count == 1 }),
               "the same owner reaches the held resume metadata read before expiry")
        while ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        await FixtureWorld.metadata.release(1)
        expect(await held.value == nil,
               "late resume metadata cannot publish a pick without a cancellation or replacement")
        let retry = await preparer.warm(request(episodeID: "E2", sequence: 2), context: context)
        expect(retry?.meta.videoId == "E2", "an expired attempt leaves the next owner free to prepare")
    }

    private static func noSpeculativeMedia(videos: [CoreVideo]) async {
        await FixtureWorld.reset(heldCalls: [], successorStartsSettled: true)
        await FixtureWorld.media.reset()
        let (preparer, context) = makePreparerAndContext(videos: videos)
        let direct = CoreStream(id: "chosen", url: "https://fixture.invalid/item.mkv",
                                requestHeaders: nil, fixtureVideoID: "E2")
        let lower = CoreStream(id: "other", url: "https://fixture.invalid/lower.mkv",
                               requestHeaders: nil, fixtureVideoID: "E2")
        var retainedCount = 0
        var wrongPick = 0
        var unauthorizedRefreshes = 0
        for step in 0..<100 {
            SeriesSourceSticky.set(addon: "source-\(step)")
            let attempt = request(episodeID: "E2", sequence: step + 1)
            var candidate = direct
            switch step % 20 {
            case 0: break
            case 1: candidate.infoHash = "cached"
            case 2: candidate.url = nil; candidate.infoHash = "cached"
            case 3: candidate.url = nil; candidate.nzbUrl = "https://fixture.invalid/item.nzb"
            case 4: candidate.nzbUrls = ["https://fixture.invalid/item.nzb"]
            case 5: candidate.ytId = "trailer"
            case 6: candidate.vortxProvider = "jsplugin:fixture"
            case 7: candidate.url = "file:///unknown.mkv"
            case 8: candidate.fileIdx = 0
            case 9: candidate.url = "https://fixture@fixture.invalid/opaque"
            case 10: candidate.sources = ["tracker:fixture.invalid"]
            case 11: candidate.servers = ["fixture.invalid"]
            case 12: candidate.externalUrl = "https://fixture.invalid/external"
            case 13: candidate.fileMustInclude = "episode"
            case 14: candidate.url = "magnet:?fixture"
            case 15: candidate.url = "https://fixture.invalid/path?signature=synthetic"
            case 16: candidate.requestHeaders = ["Authorization": "fixture"]
            case 17: candidate.url = "https://fixture.invalid/opaque"
            case 18: candidate.url = "https://fixture.invalid/redirect"
            default: candidate.vortxProvider = "00000000-0000-0000-0000-000000000000"
            }
            FixtureWorld.rankedInput = [candidate, lower]
            let result = await preparer.warm(attempt, context: context)
            if let result {
                if result.stream != candidate || result.url.absoluteString != candidate.url
                    || (step % 20 != 0 && step % 20 < 15) { wrongPick += 1 }
                retainedCount += 1
                _ = await preparer.rewarm(result, request: attempt, context: context)
            }
            let old = PlayerEpisodeStream(stream: candidate, url: URL(string: direct.url!)!,
                meta: PlaybackMeta(libraryId: "fixture-series", videoId: "E2", type: "series",
                    name: "Fixture", poster: nil, season: 1, episode: 2),
                title: "E2", resume: 0, debridRef: "already-owned", engineAddonBase: nil,
                preparationRequest: attempt, torrentPreparationLease: nil, preparedRemux: nil)
            if case .refreshed = await preparer.rewarm(old, request: attempt, context: context) {
                unauthorizedRefreshes += 1
            }
            preparer.cancel()
        }
        FixtureWorld.rankedInput = []
        let calls = await FixtureWorld.media.snapshot()
        expect(calls.isEmpty, "100 ownership changes make zero playback resolver, range, remux or torrent calls (observed \(calls.count))")
        expect(unauthorizedRefreshes == 0, "retained provider data cannot authorize a refresh")
        expect(retainedCount == 30 && wrongPick == 0,
               "retain direct selection metadata only, never skip a denied winner to choose another release")
    }
    #endif

    private static func coreHeldCancellationRace(videos: [CoreVideo]) async {
        await FixtureWorld.reset(heldCalls: [1, 2])
        let (preparer, context) = makePreparerAndContext(videos: videos)
        let old = launch(preparer, request: request(episodeID: "E2", sequence: 2, generation: 10), context: context)
        expect(await waitUntil({ await FixtureWorld.metadata.callsSnapshot().count == 1 }),
               "old E2 attempt 2 reaches the non-cooperative resume read")
        #if PREPARATION_OWNERSHIP_BASELINE
        expect(await waitUntil({ FixtureWorld.probes.allProbes().count == 3 }),
               "old attempt has three production-owned auxiliary publishers")
        #else
        expect(FixtureWorld.probes.allProbes().isEmpty, "the held attempt owns only the watched installation")
        #endif

        SeriesSourceSticky.set(addon: "source-b")
        let successor = launch(preparer, request: request(episodeID: "E2", sequence: 1, generation: 11), context: context)
        #if PREPARATION_OWNERSHIP_BASELINE
        expect(await waitUntil({ FixtureWorld.probes.successorIsLoadingAndPopulated() }),
               "source-change rearm creates populated/loading successor snapshots")
        #else
        expect(await waitUntil({ await FixtureWorld.metadata.callsSnapshot().count == 2 }),
               "source-change rearm proceeds without unrelated lookups")
        #endif
        await FixtureWorld.metadata.release(1)
        let oldResult = await old.value
        expect(oldResult == nil, "late cancelled old attempt cannot publish a stream")
        #if PREPARATION_OWNERSHIP_BASELINE
        expect(!FixtureWorld.probes.successorWasCleared(),
               "old deferred cleanup does not clear successor auxiliary snapshots")
        FixtureWorld.probes.settleSuccessors()
        #endif
        await FixtureWorld.metadata.release(2)
        let successorResult = await successor.value
        expect(successorResult?.meta.videoId == "E2" && successorResult?.preparationRequest.attemptSequence == 1,
               "successor settles and yields the real prepared E2 stream")
        expect(successorResult?.url.scheme == "http" && successorResult?.debridRef == nil
                   && successorResult?.preparedRemux == nil,
               "prepared winner stays on the direct plain-HTTP, non-torrent, non-remux path")
    }

    private static func immediateSameKeyRearm(videos: [CoreVideo]) async {
        await FixtureWorld.reset(heldCalls: [1, 2], successorStartsSettled: true)
        let (preparer, context) = makePreparerAndContext(videos: videos)
        let first = launch(preparer, request: request(episodeID: "E2", sequence: 1, generation: 20), context: context)
        expect(await waitUntil({ await FixtureWorld.metadata.callsSnapshot().count == 1 }),
               "same-key first invocation reaches the resume read")
        await MainActor.run { preparer.cancel() }
        let second = launch(preparer, request: request(episodeID: "E2", sequence: 1, generation: 21), context: context)
        expect(await waitUntil({ await FixtureWorld.metadata.callsSnapshot().count == 2 }),
               "same-key rearm is a distinct metadata read")
        await FixtureWorld.metadata.release(1)
        expect(await first.value == nil, "cancelled same-key predecessor remains rejected when released")
        await FixtureWorld.metadata.release(2)
        let secondResult = await second.value
        expect(secondResult?.preparationRequest.preparedRemuxGeneration == 21,
               "same-key rearm retains the replacement remux generation")
    }

    private static func abaRearm(videos: [CoreVideo]) async {
        await FixtureWorld.reset(heldCalls: [1], successorStartsSettled: true)
        let (preparer, context) = makePreparerAndContext(videos: videos)
        let e2Old = launch(preparer, request: request(episodeID: "E2", sequence: 1), context: context)
        expect(await waitUntil({ await FixtureWorld.metadata.callsSnapshot().count == 1 }),
               "ABA old E2 reaches the resume read")
        let e3 = launch(preparer, request: request(episodeID: "E3", sequence: 1), context: context)
        let e3Result = await e3.value
        expect(e3Result?.meta.videoId == "E3", "E2 to other episode rearm publishes E3")
        let e2New = launch(preparer, request: request(episodeID: "E2", sequence: 1), context: context)
        let e2Result = await e2New.value
        expect(e2Result?.meta.videoId == "E2", "other episode back to E2 publishes a fresh E2")
        expect(await FixtureWorld.metadata.callsSnapshot().count == 3,
               "E2 to other to E2 uses three distinct invocations")
        await FixtureWorld.metadata.release(1)
        expect(await e2Old.value == nil, "the oldest ABA E2 completion remains rejected")
    }

    private static func changedRemuxGenerationDoesNotReuseTask(videos: [CoreVideo]) async {
        await FixtureWorld.reset(heldCalls: [1], successorStartsSettled: true)
        let (preparer, context) = makePreparerAndContext(videos: videos)
        let old = launch(preparer, request: request(episodeID: "E2", sequence: 1, generation: 30), context: context)
        expect(await waitUntil({ await FixtureWorld.metadata.callsSnapshot().count == 1 }),
               "generation baseline reaches the resume read")
        let replacement = launch(preparer, request: request(episodeID: "E2", sequence: 1, generation: 31), context: context)
        expect(await waitUntil({ await FixtureWorld.metadata.callsSnapshot().count == 2 }),
               "changed preparedRemuxGeneration does not reuse the old task")
        let result = await replacement.value
        expect(result?.preparationRequest.preparedRemuxGeneration == 31,
               "prepared stream carries the changed remux generation")
        await FixtureWorld.metadata.release(1)
        expect(await old.value == nil, "late generation-baseline completion is rejected")
    }

    private static func cancelThenLateOldCompletion(videos: [CoreVideo]) async {
        await FixtureWorld.reset(heldCalls: [1, 2], successorStartsSettled: true)
        let (preparer, context) = makePreparerAndContext(videos: videos)
        let old = launch(preparer, request: request(episodeID: "E2", sequence: 1, generation: 40), context: context)
        expect(await waitUntil({ await FixtureWorld.metadata.callsSnapshot().count == 1 }),
               "cancel-late-old baseline reaches the resume read")
        await MainActor.run { preparer.cancel() }
        let current = launch(preparer, request: request(episodeID: "E2", sequence: 1, generation: 41), context: context)
        expect(await waitUntil({ await FixtureWorld.metadata.callsSnapshot().count == 2 }),
               "cancel() permits the replacement task to reach the resume read")
        await FixtureWorld.metadata.release(1)
        expect(await old.value == nil, "late old completion after cancel() is rejected")
        // The new resume read is still held. If old completion retired the active owner, the replacement
        // would be unable to finish with its own prepared stream after the final release.
        await FixtureWorld.metadata.release(2)
        let currentResult = await current.value
        expect(currentResult?.preparationRequest.preparedRemuxGeneration == 41,
               "late old completion cannot cancel the active replacement")
    }
}

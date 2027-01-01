// BingeSourceMemoryRaceContractTests: a standalone, runnable proof of the complete-set decision used by
// automatic source selection. The historical gate opened on an early matching quality or preferred add-on,
// while a slower contributor could still return a superior stream. This harness drives the real
// StreamRanking.resolveSettled and proves that ranking starts only after every registered raw contributor is
// terminal, or after the shared bounded deadline.
//
// VortX's Apple app has no Xcode unit-test bundle (verification is build + on-device, per the repo guide), so,
// like app/Tests/SearchIdleStateContractTests.swift, this is a self-contained executable that compiles the real
// production sources plus small stubs for the peripheral types the ranker names but the settle gate never calls
// (SourcePreferences read surface, pin/health/sticky). Run:
//
//   bash scripts/test-binge-language-continuity.sh

import Foundation

// MARK: - Minimal CoreModels dependencies (mirrors SearchIdleStateContractTests' stub block)

enum DebridService: String, CaseIterable { case torBox }

/// No installed origins in this ranking fixture. A persisted binding cannot
/// become a standalone stream merely because no matching add-on is attached.
#if !VORTX_GUARDED_METADATA_PRESENTATION
@MainActor final class CoreBridge {}
#endif
@MainActor extension CoreBridge {
    static let shared = CoreBridge()
    func installedDebridGeneration() -> UUID? { nil }
    func installedDebridChoice(for transport: String, generation: UUID) -> InstalledDebridAccess.Selection? { nil }
    func restoredDebridID(slot: String?, service: DebridService) -> UUID? {
        slot == nil ? nil : InstalledDebridAccess.unresolved
    }
}

struct DebridEpisode { let season: Int; let episode: Int; var sourceFilename: String? = nil }

@MainActor enum LastStreamStore {
    struct Entry {
        let videoId: String
        var url: String
        let type: String
        var debridService: String?
        var debridOrigin: String? = nil
        var infoHash: String?
        var linkSavedAt: Date?
        var debridTorrentId: Int?
        var debridFileId: Int?
        let fileIdx: Int?
        let season: Int?
        let episode: Int?
        var headers: [String: String]? = nil
        var approvedPublicFile: Bool? = nil
    }

    // CoreModels compiles its real recordPresented extension in these non-playback harnesses.
    // Keep this fixture's viewer and route dependencies local to that extension.
    struct CredentialScopeRegistry: Sendable {
        struct Capture: Sendable {}
        static let shared = Self()
        func capture() -> Capture { preconditionFailure("Unexpected playback owner read") }
        func isCurrent(_ capture: Capture) -> Bool { false }
    }

    enum WatchPartyCatalog {
        static func directMedia(_ stream: CoreStream, episode: Bool) -> URL? { nil }
    }

    static func record(libraryId: String, entry: Entry, profileID: UUID?,
                       isCurrent: @escaping @MainActor () -> Bool) {
        preconditionFailure("Unexpected playback write")
    }
}

actor DebridCoordinator {
    static let shared = DebridCoordinator()
    func reresolve(service: DebridService, infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                   episode: DebridEpisode? = nil, requiresSemanticSelection: Bool, installedServiceID: UUID?) async throws -> (url: URL, torrentId: Int?, fileId: Int?) {
        throw StubError.unavailable
    }
}

enum StubError: Error { case unavailable }

enum VortXSyncManager { static let appliedAddonOrder: [String] = [] }
enum AddonTombstones { static func normalize(_ value: String) -> String { value } }

final class DebridKeys {
    static let shared = DebridKeys()
    var revision: UInt64 { 0 }
    func isConfigured(_ service: DebridService) -> Bool { false }
}

enum UsenetProviderStore { static let isConfigured = false }

enum StremioServer {
    static let usenetNodeBase: String? = nil
    static let base = "http://127.0.0.1:11470"
    static let trailerResolverBase = "https://trailer.invalid"
}

enum PlaybackSettings { static let torrentsDisabled = false }

// Current CoreModels also references these Apple playback seams. They are outside this ranker/settlement
// contract, so lightweight stubs keep this executable focused on compiling the real StreamRanking source.
struct AppleCWSeriesEpisode: Equatable, Hashable {
    let id: String
    let season: Int
    let episode: Int
}

struct AppleCWSeriesInventory: Equatable {
    enum Authority: Equatable { case launch, authoritativeFullSeries }
    let ordered: [AppleCWSeriesEpisode]
    init?(raw: [AppleCWSeriesEpisode], authority: Authority) {
        guard !raw.isEmpty else { return nil }
        ordered = raw.sorted {
            $0.season != $1.season ? $0.season < $1.season
                : ($0.episode != $1.episode ? $0.episode < $1.episode : $0.id < $1.id)
        }
    }
    func index(of id: String) -> Int? { ordered.firstIndex { $0.id == id } }
}

enum AppleCWSeriesRefreshResult: Equatable { case notAttempted, completedWithoutFullInventory, completedWithFullInventory }
enum AppleCWSeriesTerminalDecision: Equatable { case refresh, advance(String), keepState }
enum AppleCWSeriesTerminalPolicy {
    static func decide(currentID: String, inventory: AppleCWSeriesInventory?,
                       refresh: AppleCWSeriesRefreshResult) -> AppleCWSeriesTerminalDecision { .keepState }
}

final class CommunityStreamGateway {
    static let shared = CommunityStreamGateway()
    func localURLIfReady(for stream: CoreStream, upstream: URL) -> URL? { upstream }
}

final class DebridPlaybackAvailability {
    static let shared = DebridPlaybackAvailability()
    func canResolveUsenet(savedProviderConfigured: Bool, addonServersAvailable: Bool) -> Bool { false }
    var canResolveUsenetRemotely: Bool { false }
}

// MARK: - StreamRanking peripheral stubs (the ranker names them; the settle gate never calls them)

/// The read surface `StreamRanking` needs from source preferences at score / filter time. Mirror of the real
/// `SourcePrefsReading` protocol; only `useAddonOrder` + `typeOrder` are read by `resolveSettled`, the rest are
/// here so the whole real StreamRanking.swift (computeScore / applyUserFilters) compiles.
protocol SourcePrefsReading {
    var useAddonOrder: Bool { get }
    var typeOrder: [SourceType] { get }
    var noFiltersActive: Bool { get }
    var keywordsAreRegex: Bool { get }
    var excludeRegex: NSRegularExpression? { get }
    var includeRegex: NSRegularExpression? { get }
    var excludeTerms: [String] { get }
    var patternTerms: [String] { get }
    var includeTerms: [String] { get }
    var preferTerms: [String] { get }
    var avoidBehavior: String { get }
    var autoPickBest: Bool { get }
    var safetyMode: String { get }
    var instantOnly: Bool { get }
    var hideDeadTorrents: Bool { get }
    var excludeAV1: Bool { get }
    var hdrOnly: Bool { get }
    var maxResolution: Int { get }
    var minResolution: Int { get }
    var hideUnknownResolution: Bool { get }
    var preferredAudioOnly: Bool { get }
    var maxFileSizeGB: Double { get }
    func tierWeight(for type: SourceType) -> Int
    func matches(_ regex: NSRegularExpression, _ text: String) -> Bool
}

enum SourceType: String, CaseIterable, Codable, Sendable {
    case mediaServer, debrid, usenet, torrent, direct
}

struct StubPrefs: SourcePrefsReading, Sendable {
    var useAddonOrder = false
    var typeOrder: [SourceType] = [.debrid, .usenet, .torrent, .direct]
    var noFiltersActive = true
    var keywordsAreRegex = false
    var excludeRegex: NSRegularExpression? = nil
    var includeRegex: NSRegularExpression? = nil
    var excludeTerms: [String] = []
    var patternTerms: [String] = []
    var includeTerms: [String] = []
    var preferTerms: [String] = []
    var avoidBehavior = "hide"
    var autoPickBest = false
    var safetyMode = "off"
    var instantOnly = false
    var hideDeadTorrents = false
    var excludeAV1 = false
    var hdrOnly = false
    var maxResolution = 0
    var minResolution = 0
    var hideUnknownResolution = false
    var preferredAudioOnly = false
    var maxFileSizeGB = 0.0
    func tierWeight(for type: SourceType) -> Int {
        let weights = [60_000, 45_000, 30_000, 15_000, 0]
        guard let idx = typeOrder.firstIndex(of: type), idx < weights.count else { return 0 }
        return weights[idx]
    }
    func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

enum SourcePreferences {
    typealias Snapshot = StubPrefs
    static var stub = StubPrefs()
    static var reading: SourcePrefsReading { stub }
}

struct ResolvedPin: Equatable, Sendable { var addon: String? = nil }

enum SourcePinStore {
    static func matches(_ s: CoreStream, addon: String, groupID: String, pin: ResolvedPin) -> Bool { addon == pin.addon }
}

enum ProviderHealth {
    static func penaltyActive(addonName: String) -> Bool { false }
}

enum SeriesSourceSticky {
    static func preference(for key: String) -> (addon: String?, bingeGroup: String?)? { nil }
}

struct TrackPreferencesSnapshot { var audioLanguages: [String] = [] }
enum TrackPreferences {
    /// Mirrors the production source-picker scope: each ranking task can temporarily select a language without
    /// mutating the persisted profile preference. The cache regression below must use the real ranker under
    /// two simultaneous task-local values, not a hand-written score mirror.
    @TaskLocal static var audioLanguagesOverride: [String]? = nil
    static var current: TrackPreferencesSnapshot {
        TrackPreferencesSnapshot(audioLanguages: audioLanguagesOverride ?? [])
    }
}

enum ProfileStore {
    static func activeIsKids() -> Bool { false }
    static func activeDisabledAddons() -> Set<String> { [] }
    static func activeAddonOrder(accountOrder: [String]) -> [String] { accountOrder }
}

// MARK: - Assertion harness

private var failures = 0
private func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
    if condition() { print("PASS  \(name)") }
    else { failures += 1; print("FAIL  \(name)") }
}

// MARK: - Fixtures

private func stream(_ json: String) -> CoreStream {
    try! JSONDecoder().decode(CoreStream.self, from: Data(json.utf8))
}

private func group(_ addon: String, _ streams: [CoreStream]) -> CoreStreamSourceGroup {
    CoreStreamSourceGroup(id: addon, addon: addon, streams: streams)
}

/// A fast rival: a direct 1080p WEB stream (non-torrent, playable). It matches the remembered quality, but
/// that hint must affect ranking only after the complete contributor set settles.
private let cometDirect1080 = stream(#"{"url":"https://cdn.invalid/comet-1080p.mkv","name":"Comet 1080p WEB-DL"}"#)
/// The user's remembered aggregator, arrived: a real playable stream.
private let aioDirect = stream(#"{"url":"https://cdn.invalid/aio.mkv","name":"AIOStreams 1080p WEB"}"#)
/// The aggregator group carrying ONLY a bare trailer: present in the list, but not a real arrival.
private let bareTrailer = stream(#"{"ytId":"abc123XYZ","name":"Trailer"}"#)
/// A 1080p WEB raw torrent (movie file idx 0), for the torrent-order branch of the no-wanted path.
private let cometTorrent1080 = stream(#"{"infoHash":"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef","fileIdx":0,"name":"Comet 1080p WEB"}"#)
private let unselectedTorrent1080 = stream(#"{"infoHash":"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef","name":"Comet 1080p WEB"}"#)
/// A 720p direct stream: playable, but does NOT match the 1080p remembered quality.
private let direct720 = stream(#"{"url":"https://cdn.invalid/x-720p.mkv","name":"Provider 720p WEB"}"#)

private let hint1080 = "1080p WEB"
private let wanted = "aiostreams"

// Convenience wrappers around the REAL function so the call sites read as behavior, not plumbing.
private func settledNew(_ groups: [CoreStreamSourceGroup], loaded: Int, total: Int,
                        seconds: TimeInterval, quality: String?, wantedAddon: String?) -> Bool {
    StreamRanking.resolveSettled(groups, loaded: loaded, total: total,
                                 secondsSinceRequestStart: seconds, rememberedQuality: quality,
                                 wantedAddon: wantedAddon)
}
private func settledOld(_ groups: [CoreStreamSourceGroup], loaded: Int, total: Int,
                        seconds: TimeInterval, quality: String?) -> Bool {
    StreamRanking.resolveSettled(groups, loaded: loaded, total: total,
                                 secondsSinceRequestStart: seconds, rememberedQuality: quality,
                                 wantedAddon: nil)
}

@main
enum BingeSourceMemoryRaceContractTests {
    static func main() async {
        ranksOnlyTheRequestedOrder()
        watchedSourcePermutations()
        SourcePreferences.stub = StubPrefs()   // default order: debrid first (torrents NOT ranked first)

        let french = stream(#"{"url":"https://cdn.invalid/french.mkv","name":"Naruto 1080p French","behaviorHints":{"bingeGroup":"pack"}}"#)
        let english = stream(#"{"url":"https://cdn.invalid/english.mkv","name":"Naruto 720p English"}"#)
        let dual = stream(#"{"url":"https://cdn.invalid/dual.mkv","name":"Naruto 1080p Dual Audio"}"#)
        let unknown = stream(#"{"url":"https://cdn.invalid/unknown.mkv","name":"Naruto 720p WEB"}"#)
        let isoFrench = stream(#"{"url":"https://cdn.invalid/fre.mkv","name":"Naruto 1080p FRE"}"#)
        let preference = (addon: Optional("Chosen"), bingeGroup: Optional("pack"))
        for addonOrder in [false, true] {
            SourcePreferences.stub.useAddonOrder = addonOrder
            for alternative in [english, dual, unknown] {
                let groups = [group("Chosen", [french]), group("Alternate", [alternative])]
                let rank = StreamRanking.rankedCandidates(groups, continuity: nil,
                    pin: ResolvedPin(addon: "Chosen"), sticky: preference,
                    preserveChosenRelease: true, desiredAudioLanguage: "eng")
                expect(rank.first?.id == alternative.id, "binge language precedes release/addon/pin, addonOrder=\(addonOrder)")
                expect(rank.last?.id == french.id, "known-foreign fallback remains exhaustible")
                expect(StreamRanking.best(groups, continuity: nil, pin: ResolvedPin(addon: "Chosen"),
                    sticky: preference, preserveChosenRelease: true, desiredAudioLanguage: "en")?.id == rank.first?.id,
                    "the release-preserving best and its ranked list share the language-compatible winner")
                // Every automatic lane (prepare, preload, cold advance, episode panel, failover) ranks strictly.
                let automatic = automaticNext(groups, anchor: preference, floor: nil, keep: false,
                                              pin: ResolvedPin(addon: "Chosen"))
                expect(automatic.first?.id == alternative.id,
                       "automatic binge: the chosen audio language precedes the watched release and the pin, addonOrder=\(addonOrder)")
                expect(automatic.last?.id == french.id,
                       "automatic binge: the watched release in a foreign language stays a last fallback, addonOrder=\(addonOrder)")
                expect(StreamRanking.best(groups, continuity: nil, pin: ResolvedPin(addon: "Chosen"),
                    sticky: preference)?.id == french.id, "fresh and explicit saved-pin selection remains unchanged")
            }
        }
        SourcePreferences.stub = StubPrefs()
        expect(StreamRanking.continuityLanguageMismatch(isoFrench, desired: "en"), "ISO FRE is a positive foreign audio claim")
        let frenchWithEnglishSubs = stream(#"{"url":"https://cdn.invalid/subs.mkv","name":"Naruto 1080p French English Subtitles"}"#)
        expect(StreamRanking.continuityLanguageMismatch(frenchWithEnglishSubs, desired: "en"), "English subtitles cannot satisfy English audio")
        expect(!StreamRanking.continuityLanguageMismatch(french, desired: "fra"), "viewer-selected French remains valid")
        expect(!StreamRanking.continuityLanguageMismatch(unknown, desired: "en"), "unknown language is never rejected from metadata")
        // An add-on name that carries only the quality ahead of the release name: the source list reads the title
        // words between the two as the title, so binge must not call the same release foreign and drop it.
        let qualityOnlyNameTitleWord = stream(#"{"url":"https://cdn.invalid/harbor.mkv","name":"Lantern\n1080p","description":"The.French.Harbor.S01E02.1080p.WEB-DL.x264"}"#)
        expect(!StreamRanking.continuityLanguageMismatch(qualityOnlyNameTitleWord, desired: "en"),
               "a language word in the title after a quality-only add-on name is not a foreign audio claim")
        let qualityOnlyNameRussianTitle = stream(#"{"url":"https://cdn.invalid/doll.mkv","name":"Lantern\n1080p","description":"Russian.Doll.S01E02.1080p.WEB.H264"}"#)
        expect(!StreamRanking.continuityLanguageMismatch(qualityOnlyNameRussianTitle, desired: "en"),
               "binge agrees with the source list that a title word is not the audio language")
        let qualityOnlyNameFrenchTag = stream(#"{"url":"https://cdn.invalid/harbor-fr.mkv","name":"Lantern\n1080p","description":"The.Harbor.2026.S01E02.1080p.FRENCH.WEB-DL.x264"}"#)
        expect(StreamRanking.continuityLanguageMismatch(qualityOnlyNameFrenchTag, desired: "en"),
               "a real FRENCH tag after the year is still a foreign audio claim")
        expect(StreamRanking.rankedCandidates([group("Chosen", [french])], continuity: nil,
            sticky: preference, preserveChosenRelease: true, desiredAudioLanguage: "en").first?.id == french.id,
            "all-foreign set still resolves for actual-inventory validation")

        // Quality ratchet: one fallback episode played 720p, so the next episode's continuity hints point at that
        // 720p release. The explicit 1080p pick's resolution floor must bring the binge back once 1080p returns.
        let ep1080 = stream(#"{"url":"https://cdn.invalid/ep3-1080.mkv","name":"Naruto 1080p WEB","behaviorHints":{"bingeGroup":"debrid|ep3-1080"}}"#)
        let ep720 = stream(#"{"url":"https://cdn.invalid/ep3-720.mkv","name":"Naruto 720p WEB","behaviorHints":{"bingeGroup":"debrid|720"}}"#)
        let ep480 = stream(#"{"url":"https://cdn.invalid/ep3-480.mkv","name":"Naruto 480p WEB","behaviorHints":{"bingeGroup":"debrid|480"}}"#)
        let chosen1080 = (addon: Optional("Debrid"), bingeGroup: Optional("debrid|ep1-1080"))
        let ratchet = [group("Debrid", [ep480, ep720, ep1080])]
        func nextEpisode(_ groups: [CoreStreamSourceGroup], floor: Int?) -> [CoreStream] {
            automaticNext(groups, anchor: chosen1080, floor: floor, keep: false, hint: "naruto 720p web", binge: "debrid|720")
        }
        expect(nextEpisode(ratchet, floor: nil).first?.id == ep720.id,
               "fixture: without a floor the fallback's continuity hints keep the binge on 720p (the ratchet)")
        expect(nextEpisode(ratchet, floor: 1080).map(\.id) == [ep1080.id],
               "the watched resolution floor returns the next episode to 1080p; lower releases are not automatic candidates")
        let rival1080 = stream(#"{"url":"https://cdn.invalid/rival-1080.mkv","name":"Naruto 1080p WEB Rival"}"#)
        expect(nextEpisode([group("Debrid", [ep720]), group("Rival", [rival1080])], floor: 1080).map(\.id) == [rival1080.id],
               "a source at the watched resolution from another add-on beats a lower release from the watched one")
        expect(nextEpisode([group("Debrid", [ep720, ep480])], floor: 1080).isEmpty,
               "with nothing at the floor, the viewer chooses from the source list")
        watchedReleaseKeepsTheBinge()
        watchedHashReleaseKeepsTheBinge()
        staleReleaseHintNeverOverridesTheAnchor()
        automaticFallbackKeepsClassAndFloor()
        automaticEpisodeAdmission()
        sameAddonSignatureStandsInForTheRelease()
        for rung in [4000, 2160, 1440, 1080, 720, 576, 540, 480, 360, 0] {
            expect(EpisodicAssetSanityPolicy.qualityStep(rung) == StreamRanking.resolutionTierStep(rung),
                   "the first-frame quality floor and the failover quality cap share one ladder at \(rung)")
        }

        // Sanity on the fixtures themselves (proves the real CoreStream decode + classification we rely on).
        expect(cometDirect1080.playableURL != nil && !cometDirect1080.isTorrent && !cometDirect1080.isYouTubeTrailer,
               "fixture: the rival is a playable non-torrent, non-trailer stream")
        expect(cometDirect1080.isTorrent == false && cometTorrent1080.isTorrent,
               "fixture: the torrent variant classifies as a torrent, the direct one does not")
        expect(cometTorrent1080.fileIdx == 0 && cometTorrent1080.playableURL?.lastPathComponent == "0",
               "fixture: an explicit movie file index zero resolves that exact file")
        expect(unselectedTorrent1080.isTorrent && unselectedTorrent1080.needsMovieFile &&
               unselectedTorrent1080.fileIdx == nil && unselectedTorrent1080.playableURL == nil,
               "fixture: a movie without a selected member cannot silently play file zero")
        expect(bareTrailer.isYouTubeTrailer && bareTrailer.playableURL != nil,
               "fixture: the bare trailer is playable BUT flagged a YouTube trailer (must not count as arrival)")
        expect(StreamRanking.continuityBonus(cometDirect1080, hint: hint1080) > 0,
               "fixture: the rival really matches the remembered quality (so the OLD gate would open on it)")

        // MARK: 1 - Late superior contributor cannot lose to an early matching rival
        // Only the rival has answered (1 of 3), the user's aggregator is still loading, 5s in.
        let raceGroups = [group("comet", [cometDirect1080])]
        let old = settledOld(raceGroups, loaded: 1, total: 3, seconds: 5, quality: hint1080)
        let new = settledNew(raceGroups, loaded: 1, total: 3, seconds: 5, quality: hint1080, wantedAddon: wanted)
        expect(old == false,
               "race: matching remembered quality cannot open a partial contributor set")
        expect(new == false,
               "race: a remembered source that has not arrived cannot commit off a rival")
        expect(old == new,
               "race: quality and wanted-source hints share the complete-set gate")

        // MARK: 2 - Wanted present is still partial and must wait
        let presentGroups = [group("comet", [cometDirect1080]), group("aiostreams", [aioDirect])]
        expect(settledNew(presentGroups, loaded: 2, total: 3, seconds: 1, quality: hint1080, wantedAddon: wanted) == false,
               "present: the wanted source cannot open while another contributor remains pending")
        expect(settledNew(presentGroups, loaded: 2, total: 3, seconds: 1, quality: hint1080, wantedAddon: "AIOStreams") == false,
               "present: wanted-source case does not change settlement")
        // Present in the list but only as a bare trailer: NOT an arrival, so the bounded wait still holds.
        let trailerOnlyGroups = [group("comet", [cometDirect1080]), group("aiostreams", [bareTrailer])]
        expect(settledNew(trailerOnlyGroups, loaded: 2, total: 3, seconds: 1, quality: hint1080, wantedAddon: wanted) == false,
               "present: a wanted group carrying only a trailer is not an arrival -> keep waiting")

        // MARK: 3 - Everyone answered -> commit even if the wanted source never came
        expect(settledNew(raceGroups, loaded: 3, total: 3, seconds: 0, quality: hint1080, wantedAddon: wanted),
               "everyone-answered: loaded >= total commits, so a wanted source that never returns cannot hang it")

        // MARK: 4 - Deadline: partial contributors are bounded by the shared 20 second cap
        expect(settledNew(raceGroups, loaded: 1, total: 3, seconds: 19.9, quality: hint1080, wantedAddon: wanted) == false,
               "deadline: a partial set remains closed immediately before the shared deadline")
        expect(settledNew(raceGroups, loaded: 1, total: 3, seconds: 20, quality: hint1080, wantedAddon: wanted),
               "deadline: the bounded fallback opens at the shared deadline")
        expect(settledNew(raceGroups, loaded: 1, total: 3, seconds: 20, quality: nil, wantedAddon: nil),
               "deadline: a first playable arriving late cannot reset the request-owned settlement clock")
        expect(StreamRanking.completeSetDeadline == SourceSettlementPolicy.maximumWait,
               "deadline: raw waits use the shared complete-set ceiling")

        // MARK: 5 - Fresh/resume/torrent hints all wait for full registration
        expect(settledNew([group("comet", [cometDirect1080])], loaded: 1, total: 3, seconds: 5, quality: nil, wantedAddon: nil) == false,
               "no-wanted fresh: the old four-second early-open window is closed")
        expect(settledOld([group("p", [direct720])], loaded: 1, total: 3, seconds: 1, quality: hint1080) == false,
               "no-wanted resume: a non-matching quality holds early")
        let torrentGroups = [group("comet", [cometTorrent1080])]
        expect(settledOld(torrentGroups, loaded: 1, total: 3, seconds: 1, quality: hint1080) == false,
               "no-wanted resume: a matching torrent cannot open a partial set")
        SourcePreferences.stub.typeOrder = [.torrent, .debrid, .usenet, .direct]
        expect(settledOld(torrentGroups, loaded: 1, total: 3, seconds: 1, quality: hint1080) == false,
               "no-wanted resume: torrent-first preference affects rank, not settlement")
        SourcePreferences.stub = StubPrefs()

        // MARK: guards
        expect(settledNew([], loaded: 0, total: 0, seconds: 99, quality: hint1080, wantedAddon: wanted) == false,
               "guard: an empty group set never settles")
        // A wanted source that is present remains partial until all contributors finish.
        let presentButNoQuality = [group("aiostreams", [direct720])]
        expect(settledNew(presentButNoQuality, loaded: 1, total: 3, seconds: 1, quality: hint1080, wantedAddon: wanted) == false,
               "present: wanted arrival alone cannot commit before all contributors finish")

        // Ranking sees the late superior source only after the complete-set gate opens.
        let inferior = stream(#"{"url":"https://cdn.invalid/inferior.mkv","name":"Comet 720p WEBRip"}"#)
        let superior = stream(#"{"url":"https://cdn.invalid/superior.mkv","name":"AIOStreams 2160p REMUX DV"}"#)
        let completeGroups = [group("comet", [inferior]), group("aiostreams", [superior])]
        expect(settledNew(completeGroups, loaded: 2, total: 2, seconds: 0, quality: nil, wantedAddon: nil),
               "late superior: the complete contributor set settles immediately")
        expect(StreamRanking.best(completeGroups, continuity: nil, pin: nil)?.url == superior.url,
               "late superior: ranking the complete set selects the superior late source")

        // MARK: 6 - Task-local source-audio choice must partition StreamRanking's score memo
        // The same English-tagged stream is deliberately scored under English and Japanese. English carries the
        // requested audio and ranks normally; Japanese gets the ranker's conservative single-foreign-audio
        // demotion. If audio preference is omitted from scoreCache's key, whichever task runs first poisons the
        // other result. Use the real `score`, rather than a mirror, because the regression is specifically in
        // memo identity and task-local capture.
        let englishTagged = stream(#"{"url":"https://cdn.invalid/english.mkv","name":"Example 1080p WEB-DL English"}"#)
        func score(_ languages: [String]) -> Int {
            TrackPreferences.$audioLanguagesOverride.withValue(languages) {
                StreamRanking.score(englishTagged)
            }
        }
        StreamRanking.invalidateCaches()
        let englishPreferred = score(["en"])
        let japanesePreferred = score(["ja"])
        expect(japanesePreferred == englishPreferred - 5000,
               "audio cache sequential: Japanese cannot reuse the English-ranked score")

        // Canonicalisation is semantic, not cosmetic: the picker/profile may carry whitespace, case variants,
        // duplicates, or a different order, but all mean the same language membership for ranking and memo use.
        StreamRanking.invalidateCaches()
        let noisyEnglishPreferred = score([" EN ", "en", "EN"])
        let reorderedEnglishPreferred = score(["en", " EN "])
        expect(noisyEnglishPreferred == englishPreferred && reorderedEnglishPreferred == englishPreferred,
               "audio cache canonicalisation: case, whitespace, duplicate, and order noise share English semantics")

        // Start both task-local preferences from an empty memo concurrently. The old Int-only key makes all
        // results equal to whichever task wins the first write; the repaired key keeps every result bound to the
        // preference that invoked `score`.
        StreamRanking.invalidateCaches()
        let concurrentScores = await withTaskGroup(of: (String, Int).self, returning: [(String, Int)].self) { group in
            for _ in 0..<32 {
                group.addTask {
                    ("en", TrackPreferences.$audioLanguagesOverride.withValue(["en"]) {
                        StreamRanking.score(englishTagged)
                    })
                }
                group.addTask {
                    ("ja", TrackPreferences.$audioLanguagesOverride.withValue(["ja"]) {
                        StreamRanking.score(englishTagged)
                    })
                }
            }
            var collected: [(String, Int)] = []
            for await score in group { collected.append(score) }
            return collected
        }
        let concurrentEnglish = concurrentScores.filter { $0.0 == "en" }.map(\.1)
        let concurrentJapanese = concurrentScores.filter { $0.0 == "ja" }.map(\.1)
        expect(concurrentEnglish.count == 32 && concurrentJapanese.count == 32
               && concurrentEnglish.allSatisfy { $0 == englishPreferred }
               && concurrentJapanese.allSatisfy { $0 == japanesePreferred },
               "audio cache concurrent: each task-local language receives its own memoized score")

        let callerPaths = [
            "app/SourcesiOS/iOSDetailView.swift",
            "app/SourcesiOS/iOSBatchDownloadCoordinator.swift",
            "app/SourcesTV/TVEpisodePanel.swift",
            "app/SourcesTV/TVPlayerView.swift",
        ]
        let callerSource = callerPaths.compactMap { try? String(contentsOfFile: $0, encoding: .utf8) }
            .joined(separator: "\n")
        let collector = (try? String(contentsOfFile: "app/SourcesShared/EpisodeSourceCollection.swift", encoding: .utf8)) ?? ""
        let expiry = "ProcessInfo.processInfo.systemUptime >= auxiliaryDeadline"
        let usesExpiry = collector.contains("deadlineExpired: \(expiry))")
            || (collector.contains("let expired = \(expiry)\n") && collector.contains("deadlineExpired: expired)"))
        expect(callerSource.components(separatedBy: "EpisodeSourceCollection.collect(").count - 1 == 7
               && usesExpiry
               && collector.contains("let auxiliaryDeadline = min(deadline,"),
               "caller clock: episode/CW/refind collection uses an owned absolute settlement deadline")
        expect(!callerSource.contains("secondsSinceFirstPlayable"),
               "caller clock: no production raw settle loop retains the first-playable reset")
        expect(callerSource.components(separatedBy: "NextEpisodePreparationBudget.sourceWindow(wantedAddon:").count - 1 == 5
               && callerSource.components(separatedBy: ".startedAt + NextEpisodePreparationBudget.sourceWindow(wantedAddon:").count - 1 == 2
               && callerSource.components(separatedBy: "resolutionBudget.firstDeadline(").count - 1 == 3
               && callerSource.contains("slotPolicy.settlementStartedAt")
               && collector.contains("deadline - ProcessInfo.processInfo.systemUptime"),
               "caller clock: raw requests and batch slot own an absolute settlement start")
        let directDeadlineBreaks = callerSource.components(
            separatedBy: "if elapsed >= StreamRanking.completeSetDeadline { break }"
        ).count - 1
        expect(directDeadlineBreaks == 1 && collector.contains("timeoutNanoseconds: UInt64(remaining * 1_000_000_000)")
               && callerSource.contains("now - slotPolicy.startedAt >= slotPolicy.maximumDuration"),
               "caller clock: the shared batch and direct loops retain their own hard deadlines")

        print(failures == 0 ? "\nALL PASS" : "\n\(failures) FAILURE(S)")
        exit(failures == 0 ? 0 : 1)
    }

    /// Owner rule, automatic binge: when the add-on and release being watched have the next episode, that row
    /// leads every other add-on, whatever its cache state, source type, resolution, opaque group, add-on order,
    /// pin or continuity text. Only a known foreign-audio claim comes first. When the watched release is missing,
    /// the binge falls back to the best qualifying source instead of stranding at the source list, the viewer's
    /// pin leads that fallback, and add-on loyalty gives the watched add-on's other releases no special lead.
    private static func watchedReleaseKeepsTheBinge() {
        let anchor = (addon: Optional("AIOStreams"), bingeGroup: Optional("rel-A"))
        let sameRelease = stream(#"{"url":"https://cdn.invalid/rel-a-1080.mkv","name":"Show S02E16 1080p WEB","behaviorHints":{"bingeGroup":"rel-A"}}"#)
        let otherRelease = stream(#"{"url":"https://cdn.invalid/rel-z-1080.mkv","name":"Show S02E16 1080p WEB","behaviorHints":{"bingeGroup":"rel-Z"}}"#)
        let cachedHash = String(repeating: "b2", count: 20)
        let cached2160 = stream(#"{"url":"https://debrid.invalid/rival-2160.mkv","infoHash":"\#(cachedHash)","name":"[RD+] Show S02E16 2160p","behaviorHints":{"bingeGroup":"rel-A"}}"#)
        let usenet1080 = stream(#"{"url":"https://nzb.invalid/get/16","name":"Usenet Show S02E16 1080p WEB"}"#)
        let hinted1080 = stream(#"{"url":"https://cdn.invalid/hinted-1080.mkv","name":"Show S02E16 1080p WEB","behaviorHints":{"bingeGroup":"debrid|1080"}}"#)
        let rivals = [group("Debridio", [cached2160]), group("Usenet", [usenet1080]), group("Comet", [hinted1080])]
        let hint = "show s02e15 1080p web"
        for addonOrder in [false, true] {
            SourcePreferences.stub = StubPrefs()
            SourcePreferences.stub.useAddonOrder = addonOrder
            for groups in [rivals + [group("AIOStreams", [otherRelease, sameRelease])],
                           [group("AIOStreams", [otherRelease, sameRelease])] + rivals] {
                let ranked = automaticNext(groups, anchor: anchor, floor: 1080, keep: true, hint: hint,
                                           binge: "debrid|1080", cached: [cachedHash])
                expect(ranked.first?.id == sameRelease.id,
                       "owner rule: the watched add-on and release lead every other row, addonOrder=\(addonOrder)")
                expect(ranked.count == 5, "every qualifying row stays reachable behind it, addonOrder=\(addonOrder)")
                expect(automaticNext(groups, anchor: anchor, floor: 1080, keep: true, hint: hint,
                                     pin: ResolvedPin(addon: "Comet"), cached: [cachedHash]).first?.id == sameRelease.id,
                       "a pin on another add-on never pulls the binge off the watched release, addonOrder=\(addonOrder)")
                if !addonOrder {
                    expect(automaticNext(groups, anchor: anchor, floor: 1080, keep: true, hint: hint,
                                         cached: [cachedHash], unhealthy: ["AIOStreams"]).first?.id == cached2160.id,
                           "a watched add-on that just failed loses its lead to the best qualifying source")
                }
            }
            let missing = automaticNext(rivals + [group("AIOStreams", [otherRelease])], anchor: anchor, floor: 1080,
                                        keep: true, hint: hint, cached: [cachedHash])
            expect(Set(missing.map(\.id)) == Set([cached2160.id, usenet1080.id, hinted1080.id, otherRelease.id]),
                   "watched release missing: every source at the watched class and resolution qualifies, addonOrder=\(addonOrder)")
            if !addonOrder {
                expect(missing.first?.id == cached2160.id,
                       "watched release missing: source-type tier and cache order pick the fallback, not add-on loyalty")
            }
            expect(automaticNext(rivals + [group("AIOStreams", [otherRelease])], anchor: anchor, floor: 1080, keep: true,
                                 hint: hint, pin: ResolvedPin(addon: "Comet"), cached: [cachedHash]).first?.id == hinted1080.id,
                   "watched release missing: the viewer's pin leads the fallback, addonOrder=\(addonOrder)")
            expect(automaticNext(rivals, anchor: anchor, floor: 1080, keep: true, cached: [cachedHash]).count == 3,
                   "watched add-on silent: the binge falls back instead of stranding, addonOrder=\(addonOrder)")
        }
        SourcePreferences.stub = StubPrefs()
    }

    /// The watched release often reaches the ranker as a hash row whose cache state is unknown: the next episode's
    /// debrid check has not run, so the row looks like a raw torrent. It still leads; the resolver must prove its
    /// debrid link (an uncached hash is refused) and the next qualifying row plays instead. A hash outside the
    /// watched release still follows every non-P2P row.
    private static func watchedHashReleaseKeepsTheBinge() {
        let watchedHash = String(repeating: "a1", count: 20)
        let watched = stream(#"{"infoHash":"\#(watchedHash)","fileIdx":6,"name":"Show S01E07 1080p WEB-DL","behaviorHints":{"bingeGroup":"R"}}"#)
        let rivalDirect = stream(#"{"url":"https://debrid.invalid/b-1080.mkv","name":"[RD+] Show S01E07 1080p WEB-DL"}"#)
        let otherHash = stream(#"{"infoHash":"\#(String(repeating: "c7", count: 20))","fileIdx":6,"name":"Show S01E07 1080p WEB-DL","behaviorHints":{"bingeGroup":"Q"}}"#)
        let anchor = (addon: Optional("A"), bingeGroup: Optional("R"))
        expect(StreamRanking.isPeerToPeer(watched), "fixture: with no cache state the watched hash looks peer to peer")
        for addonOrder in [false, true] {
            SourcePreferences.stub = StubPrefs()
            SourcePreferences.stub.useAddonOrder = addonOrder
            for groups in [[group("B", [rivalDirect]), group("A", [watched])],
                           [group("A", [watched]), group("B", [rivalDirect])]] {
                expect(automaticNext(groups, anchor: anchor, floor: 1080, keep: true).map(\.id) == [watched.id, rivalDirect.id],
                       "the watched release leads as a hash of unknown cache state, the other add-on stays next, addonOrder=\(addonOrder)")
                expect(automaticNext(groups, anchor: anchor, floor: 1080, keep: true, cached: [watchedHash]).first?.id == watched.id,
                       "the watched release leads as a confirmed cached hash, addonOrder=\(addonOrder)")
                expect(automaticNext(groups, anchor: anchor, floor: 1080, keep: true,
                                     pin: ResolvedPin(addon: "B")).first?.id == watched.id,
                       "a pin on another add-on never pulls the binge off a watched hash release, addonOrder=\(addonOrder)")
            }
            expect(automaticNext([group("C", [otherHash]), group("B", [rivalDirect])], anchor: anchor, floor: 1080,
                                 keep: true).map(\.id) == [rivalDirect.id, otherHash.id],
                   "a hash outside the watched release still follows every non-P2P row, addonOrder=\(addonOrder)")
        }
        SourcePreferences.stub = StubPrefs()
    }

    private static func coldAutomaticNext() {
        let base = "https://source.example.org/install", profile = "cold-next"
        let release = "torrentio|" + String(repeating: "a", count: 40)
        let next = "torrentio|" + String(repeating: "b", count: 40)
        let token = PlaybackInstallation.token(for: base, profile: profile)
        let proof = WatchedRelease(installed: [(base, "Torrentio")], profile: profile, installation: token,
                                   addon: "Torrentio", release: release, language: "en",
                                   resolution: 1080, measured: 2160, instant: true)!
        let filename = "Test Series S01E02 Cat's in the Bag... (2160p x265 10bit Joy).mkv"
        let mounted = stream(#"{"url":"https://cdn.example.org/current.mkv","name":"[RD+] Torrentio 4K","title":"Test Series S01E01 (2160p x265 10bit Joy).mkv","behaviorHints":{"bingeGroup":"\#(release)"}}"#)
        let row = stream(#"{"url":"https://cdn.example.org/play.mkv","name":"[RD+] Torrentio 4K","title":"\#(filename)\n👤 27 💾 1.41 GB ⚙️ Index","behaviorHints":{"bingeGroup":"\#(next)"}}"#)
        let group = CoreStreamSourceGroup(id: base, addon: "Torrentio", streams: [row])
        expect(proof.groups([group], directOnly: true, advancing: true).isEmpty,
               "preparation and strict selection still require the watched group and declared audio")
        let groups = proof.directNextGroups([group], title: "Test Series", season: 1, episode: 2,
                                            watching: mounted, audio: "en", excluding: [])
        let candidates = StreamRanking.rankedCandidates(groups, continuity: nil, binge: release,
            sticky: ("Torrentio", release), stickyAuthoritative: false, preserveChosenRelease: true,
            desiredAudioLanguage: "en", qualityFloor: 1080, keepInstantSource: true, strictEpisode: true)
        expect(candidates == [row], "cold automatic Next accepts an exact untagged 2160p member after re-listing")
        func candidate(_ member: String, location: String = "https://cdn.example.org/candidate.mkv",
                       group token: String? = nil, label: String = "[RD+] Torrentio 4K",
                       extra: [String: Any] = [:]) -> CoreStream {
            var object: [String: Any] = ["url": location, "name": label.hasPrefix("[") ? label : "[RD+] " + label,
                "behaviorHints": ["filename": member, "bingeGroup": token ?? next]]
            object.merge(extra) { _, new in new }
            return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let prior = candidate("Test.Series.S01E01.2160p.mkv", location: mounted.url!, group: release)
        func recovered(_ rows: [CoreStream], as anchor: WatchedRelease? = nil, watching: CoreStream? = nil,
                       from source: String? = nil, addon: String = "Torrentio", audio: String = "en",
                       excluding urls: Set<URL> = [], title: String = "Test Series") -> [CoreStream] {
            let input = CoreStreamSourceGroup(id: source ?? base, addon: addon, streams: rows)
            let accepted = (anchor ?? proof).directNextGroups([input], title: title, season: 1, episode: 2,
                watching: watching ?? prior, audio: audio, excluding: urls)
            return StreamRanking.rankedCandidates(accepted, continuity: nil, binge: release,
                sticky: ("Torrentio", release), stickyAuthoritative: false, preserveChosenRelease: true,
                desiredAudioLanguage: "en", qualityFloor: 1080, keepInstantSource: true, strictEpisode: true)
        }
        func anchor(_ group: String, addon: String = "Torrentio", language: String = "en",
                    instant: Bool = true, grade: String? = nil, team: String? = nil) -> WatchedRelease {
            WatchedRelease(installed: [(base, addon)], profile: profile, installation: token, addon: addon,
                release: group, language: language, resolution: 1080, measured: 2160, instant: instant,
                sourceGrade: grade, releaseTeamKey: team)!
        }
        let same = candidate(filename, group: release)
        let tagged = candidate("Test.Series.S01E02.2160p.English.mkv")
        let expired = candidate(filename, location: "https://cdn.example.org/old.mkv?expires=1")
        expect(recovered([same]) == [same] && recovered([tagged]) == [tagged],
               "the same group missing English or a new per-file group with English can recover")
        expect(recovered([expired, row]) == [row], "an expired first link does not strand the valid second link")
        expect(recovered([row], from: base + "/changed").isEmpty && recovered([row], excluding: [row.playableURL!]).isEmpty,
               "another installation and exhausted or current media are ineligible")
        let conflict = candidate("Test.Series.S01E03.2160p.mkv", location: row.url!, group: "another")
        expect(recovered([row, conflict]).isEmpty && recovered([conflict, row]).isEmpty && recovered([row, row]).isEmpty,
               "the entire reply counts when a duplicate URL claims another episode or release")
        let signed = candidate(filename, location: "https://cdn.example.org/play.mkv?e=4102444800&sig=first")
        let rotated = candidate("Other.S01E03.mkv", location: "https://CDN.example.org/play.mkv?sig=second&e=4102444801", group: "other")
        expect(recovered([signed]) == [signed] && recovered([candidate(filename, location: "https://cdn.example.org/play.mkv?e=1")]).isEmpty,
               "signed links require an unexpired timestamp including the short expiry key")
        expect(recovered([signed, rotated]).isEmpty && recovered([rotated, signed]).isEmpty,
               "query rotation cannot split contradictory raw claims to the same media path")
        expect(recovered([row], addon: "Torrentio AD").isEmpty && recovered([row], addon: "Other").isEmpty,
               "the response group label must agree with the watched installation")
        let otherName = WatchedRelease(installed: [(base, "Torrentio")], profile: profile, installation: token,
                                       addon: "Other", release: release, language: "en",
                                       resolution: 1080, measured: 2160, instant: true)!
        expect(recovered([row], as: otherName).isEmpty,
               "an installation token alone does not reconcile contradictory provider labels")
        for label in ["[RD+] [AD+] Torrentio 2160p", "[AD+] [RD+] Torrentio 2160p",
                      "[RD+] [TB⚡] Torrentio 2160p", "[RD+] [ZZ+] Torrentio 2160p"] {
            let mixed = candidate(filename, label: label)
            let previous = candidate("Test.Series.S01E01.2160p.mkv", location: mounted.url!, group: release, label: label)
            expect(recovered([mixed]).isEmpty && recovered([row], watching: previous).isEmpty,
                   "multiple debrid services on either side cannot be resolved by tag order")
        }
        let unrelated = "Unrelated.Show.S01E02.2160p.English.mkv"
        let wrongShow = candidate("Unrelated.Show.S01E01.2160p.mkv", location: mounted.url!, group: release)
        expect(recovered([candidate(unrelated)]).isEmpty && recovered([row], watching: wrongShow).isEmpty,
               "both the watched and proposed media must identify the intended show")
        expect(recovered([candidate("S01E02.2160p.English.mkv")]).isEmpty,
               "correct episode numbers alone do not establish a changed release")
        expect(recovered([candidate(filename, extra: ["title": unrelated])]).isEmpty &&
               recovered([candidate(filename, label: "[RD+] " + unrelated)]).isEmpty,
               "a correct member does not overrule a contradictory title or label")
        let english = "Test.Series.S01E02.2160p.English.mkv"
        for title in ["Russian Doll", "The French Harbor", "The Torbox Club", "The CamRip Club"] {
            let stem = title.replacingOccurrences(of: " ", with: ".")
            let first = candidate("\(stem).S01E01.2160p.English.mkv", location: mounted.url!, group: release)
            let name = "\(stem).S01E02.2160p.English.mkv"
            let second = candidate(name, location: "https://cdn.example.org/" + name, group: release)
            expect(recovered([second], watching: first, title: title) == [second],
                   "a series title is not a language, service or quality tag in \(title)")
        }
        for tracks in ["English.French", "French.English"] {
            let dual = candidate("Test.Series.S01E02.2160p.\(tracks).mkv", group: release)
            expect(recovered([dual]) == [dual], "dual audio retains the observed English track in either order")
        }
        let dualFields = candidate(english, extra: ["title": "Audio: French / English"])
        expect(recovered([dualFields]) == [dualFields], "a full multi-track audio field includes the selected language")
        expect(recovered([candidate(english, extra: ["title": "Audio: French"])]).isEmpty &&
               recovered([candidate("Test.Series.S01E02.2160p.French.English.Subs.mkv")]).isEmpty,
               "separate contradictory audio or English subtitles alone cannot satisfy an English session")
        let noService = candidate(english, extra: ["name": "Torrentio 2160p"])
        let noPreviousService = candidate("Test.Series.S01E01.2160p.English.mkv", location: mounted.url!,
                                          group: release, extra: ["name": "Torrentio 2160p"])
        expect(recovered([noService], watching: noPreviousService).isEmpty,
               "two unlabelled services cannot establish continuity")
        let previousService = StreamRanking.perFileService(noPreviousService, addon: "Torrentio")
        let nextService = StreamRanking.perFileService(noService, addon: "Torrentio")
        expect(previousService?.admits(nextService, recovering: false) == true &&
               previousService?.admits(nextService, recovering: true) == false,
               "only an already proven release can omit both service labels")
        for key in ["abc-def_xyz", "51568ca2-7d24-464a-95ca-84952087fc95"] {
            let opaque = candidate(english, location: "https://cdn.example.org/\(key).mkv", group: release)
            expect(recovered([opaque]) == [opaque], "a transport key is not the title of another release")
        }
        for key in ["another-show_S01E02", "another-movie_2024", "abc-def_French", "abc-def_1080p"] {
            let conflict = candidate(english, location: "https://cdn.example.org/\(key).mkv", group: release)
            expect(recovered([conflict]).isEmpty, "a delimited key must not conceal a contradictory release")
        }
        for suffix in ["French.WEB-DL.2160p", "WEB-DL.French.2160p", "2160p.French.WEB-DL",
                       "2160p.WEB-DL.French", "NLD.WEB-DL.2160p", "French.x265.2160p"] {
            let link = candidate(english, location: "https://cdn.example.org/Test.Series.S01E02.\(suffix).mkv")
            expect(recovered([link]).isEmpty, "foreign audio remains a veto around technical markers \(suffix)")
        }
        let download = candidate(english, label: "[RD download] Test.Series.S01E02.2160p.English.mkv")
        let queued = candidate(english, label: "[RD+] Test.Series.S01E02.[RD download].2160p.English.mkv")
        expect(StreamRanking.deniesInstant(download, StreamRanking.signature(download)) &&
               recovered([download]).isEmpty && recovered([queued]).isEmpty,
               "a download status before or after the episode is never an instant candidate")
        let before = candidate(english, location: "https://cdn.example.org/Test.Series.S01E02.French.English.WEB-DL.2160p.mkv")
        expect(recovered([before]) == [before], "a bilingual technical prefix can still carry the selected language")
        let series = "The French Harbor"
        let playing = candidate("The.French.Harbor.S01E01.WEB-DL.2160p.mkv", location: mounted.url!, group: release)
        let following = candidate("The.French.Harbor.S01E02.WEB-DL.2160p.mkv")
        expect(recovered([following], watching: playing, title: series) == [following],
               "a verified series name remains outside the technical prefix even without an English tag")
        for leaf in [unrelated, "Another.Movie.2024.2160p.mkv", "Test.Series.S01E02.2160p.French.mkv",
                     "Test.Series.S01E02.2160p.NLD.mkv", "Test.Series.S01E02.2160p.nl.mkv",
                     "Test.Series.S01E02.Audio.FR.2160p.mkv", "Test.Series.S01E02.French.2160p.mkv",
                     "Test.Series.S01E02.AllDebrid.2160p.mkv",
                     "Test.Series.S01E02.CAMRip.2160p.mkv",
                     "Test.Series.S01E02.1080p.mkv",
                     "Test.Series.S01E02.2160p.%5BAD+%5D.mkv"] {
            expect(recovered([candidate(english, location: "https://cdn.example.org/" + leaf)]).isEmpty,
                   "a conflicting direct media name must not be hidden by the advertised English member")
        }
        expect(recovered([candidate(english, location: "https://cdn.example.org/" + english)]).count == 1,
               "consistent episode evidence in the link and filename remains playable")
        let dualLink = candidate(english, location: "https://cdn.example.org/Test.Series.S01E02.2160p.French.English.mkv")
        expect(recovered([dualLink]) == [dualLink], "a multi-track link that explicitly includes English remains compatible")
        for leaf in ["Unrelated.Show.S01E01.2160p.mkv", "Test.Series.S01E01.2160p.French.mkv",
                     "Test.Series.S01E01.2160p.%5BAD+%5D.mkv"] {
            let previous = candidate("Test.Series.S01E01.2160p.mkv", location: "https://cdn.example.org/" + leaf, group: release)
            expect(recovered([row], watching: previous).isEmpty, "the mounted URL must also agree with its episode evidence")
        }
        expect(recovered([candidate(english, location: "https://cdn.example.org/Test.Series.2020.2160p.mkv")]).isEmpty,
               "a movie-shaped direct member is not the named series episode")
        expect(recovered([candidate(english, location: "https://cdn.example.org/play.mkv?episode=3&audio=fr")]).isEmpty,
               "unknown query parameters may change the actual episode or audio")
        expect(recovered([candidate(english, location: "https://cdn.example.org/Test.Series.S01E02.2160p.CAMRip.mkv")]).isEmpty,
               "a direct link cannot conceal a lower quality source class")
        let member = "Test.Series.S01E02.2160p.BluRay.x265-Team.mkv"
        let team = StreamRanking.episodeFile(candidate(member)).teamKey
        let edition = anchor(release, grade: "bluRay", team: team)
        expect(team != nil && recovered([candidate(member)], as: edition).count == 1,
               "a per-file token can change without changing edition")
        for leaf in ["Test.Series.S01E02.2160p.WEB-DL.x265-Team.mkv", "Test.Series.S01E02.2160p.BluRay.x265-Other.mkv"] {
            expect(recovered([candidate(member, location: "https://cdn.example.org/" + leaf)], as: edition).isEmpty,
                   "a label cannot conceal a lower grade or changed team in the link")
        }
        for name in ["Test.Series.S01E02.2160p.WEB-DL.x265-Team.mkv", "Test.Series.S01E02.2160p.BluRay.x265-Other.mkv",
                     "Test.Series.S01E02.2160p.BluRay.mkv", "Test.Series.S01E02.2160p.x265-Team.mkv"] {
            expect(recovered([candidate(name)], as: edition).isEmpty, "missing or lower grade or changed team stays manual")
        }
        for bad in ["torrentio|", next + "b", String(next.dropLast()), next.uppercased(),
                    "other|" + String(repeating: "a", count: 40), String(next.dropLast()) + "ｂ", "torrentio|rd|4k"] {
            expect(recovered([candidate(filename, group: bad)]).isEmpty && recovered([row], as: anchor(bad)).isEmpty,
                   "both token prefixes and all forty ASCII hex positions must match the per-file grammar")
        }
        for other in [anchor(release, addon: "Other"), anchor(release, language: "fr"), anchor(release, instant: false)] {
            expect(recovered([row], as: other).isEmpty, "another add-on, observed language or source class stays manual")
        }
        for invalid in [
            candidate("Test.Series.2160p.mkv"), candidate("Test.Series.S01E01.2160p.mkv"),
            candidate("Test.Series.S01E02-03.2160p.mkv"), candidate("Test.Series.S01E02.2160p.sample.mkv"),
            candidate("Test.Series.S01E02.1080p.mkv"), candidate("Test.Series.S01E02.2160p.720p.mkv"),
            candidate(filename, label: "Test.S01E03.2160p"), candidate(filename, extra: ["title": "Test.S01E01.mkv"]),
            candidate(filename, label: "Audio: FR\n2160p"), candidate(filename, label: "2160p French"),
            candidate(filename, label: "2160p Spanish + French"), candidate(filename, label: "2160p 🇫🇷"),
            candidate(filename, label: "2160p Polish"), candidate(filename, label: "2160p Turkish"),
            candidate(filename, label: "2160p Dual Audio"), candidate(filename, label: "2160p [RD download]"),
            candidate(filename, location: "http://cdn.example.org/video.mkv"),
            candidate(filename, location: "https://cdn.example.org/no-media"),
            candidate(filename, location: "https://cdn.example.org/S01E01.mkv"),
            candidate(filename, location: "https://cdn.example.org/stream.m3u8"),
            candidate(filename, location: "https://cdn.example.org/play.mkv?target=other"),
            candidate(filename, location: "https://cdn.example.org/redirect/video.mkv"),
            candidate(filename, location: "https://cdn.example.org/play.mkv?redirectUrl=other"),
            candidate(filename, location: "https://cdn.example.org/play.mkv?token=opaque"),
            candidate(filename, extra: ["infoHash": String(repeating: "a", count: 40), "fileIdx": 1]),
            candidate(filename, extra: ["nzbUrl": "https://cdn.example.org/file.nzb"]),
            candidate(filename, extra: ["live": true]), candidate(filename, extra: ["type": "trailer"])
        ].enumerated() {
            expect(recovered([invalid.element]).isEmpty, "reject contradictory member, audio, quality or transport case \(invalid.offset)")
        }
        let changedCredit = candidate(filename.replacingOccurrences(of: "Joy", with: "Other"))
        expect(recovered([changedCredit], watching: mounted).isEmpty, "an explicit encoder credit after bit depth must not change on the next member")
        expect(recovered([row], audio: "fr").isEmpty && recovered([row], audio: "").isEmpty,
               "the observed audio must match the watched anchor")
        expect(recovered([candidate(filename, label: "[TB+] Torrentio 4K")]).isEmpty,
               "a different service within one configured installation cannot replace the one in use")
        let prefs = SourcePreferences.stub
        defer { SourcePreferences.stub = prefs }
        SourcePreferences.stub.noFiltersActive = false
        SourcePreferences.stub.preferredAudioOnly = true
        expect(recovered([row]).isEmpty && recovered([tagged]) == [tagged], "a strict language preference still needs positive audio")
        SourcePreferences.stub.preferredAudioOnly = false
        SourcePreferences.stub.maxResolution = 1080
        expect(recovered([row]).isEmpty, "source preference filters apply to recovered candidates")
    }

    /// A release hint the detail page or Continue Watching remembered from before an in-player switch must never
    /// name the watched release when the anchored add-on carries no such group, and it earns no bonus there.
    private static func watchedSourcePermutations() {
        let wanted = "https://install.invalid/B"
        let other = "https://install.invalid/A"
        let profile = "fixture-owner"
        let defaults = UserDefaults.standard
        let ownerKey = "vortx.devicePlaybackMemory.owner"
        let savedOwner = defaults.string(forKey: ownerKey)
        defer { defaults.set(savedOwner, forKey: ownerKey) }
        defaults.set("account-A", forKey: ownerKey)
        coldAutomaticNext()
        let installed = [(base: other, name: "Same"), (base: wanted, name: "Same")]
        let watched = stream(#"{"url":"https://fixture.invalid/e2.mkv","name":"2160p English","behaviorHints":{"bingeGroup":"cut"}}"#)
        let different = stream(#"{"url":"https://fixture.invalid/different.mkv","name":"2160p English REMUX HDR","behaviorHints":{"bingeGroup":"other"}}"#)
        let opaque = stream(#"{"url":"https://fixture.invalid/redirect","name":"2160p English","behaviorHints":{"bingeGroup":"cut"}}"#)
        let expired = stream(#"{"url":"https://fixture.invalid/old.mkv?expires=100","name":"2160p English","behaviorHints":{"bingeGroup":"cut"}}"#)
        let smaller = stream(#"{"url":"https://fixture.invalid/small.mkv","name":"720p English","behaviorHints":{"bingeGroup":"cut"}}"#)
        let foreign = stream(#"{"url":"https://fixture.invalid/fr.mkv","name":"2160p French","behaviorHints":{"bingeGroup":"cut"}}"#)
        let unlabelled = stream(#"{"url":"https://fixture.invalid/u.mkv","name":"English","behaviorHints":{"bingeGroup":"cut"}}"#)
        let raw = stream(#"{"infoHash":"abcdef","name":"2160p English","behaviorHints":{"bingeGroup":"cut"}}"#)
        let unknownAudio = stream(#"{"url":"https://fixture.invalid/no-audio.mkv","name":"2160p WEB","behaviorHints":{"bingeGroup":"cut"}}"#)
        let negatives = [different, opaque, expired, smaller, foreign, unlabelled, raw, unknownAudio]
        let token = PlaybackInstallation.token(for: wanted, profile: profile)
        func anchor(_ id: String?, _ inventory: [(base: String, name: String)]) -> WatchedRelease? {
            WatchedRelease(installed: inventory, profile: profile, installation: id, addon: "Same",
                           release: "cut", language: "en", resolution: 720, measured: 2160, instant: true)
        }
        guard let token, let proof = anchor(token, installed) else {
            expect(false, "admit one exact installation"); return
        }
        func namedFile(_ name: String) -> CoreStream {
            stream(#"{"url":"https://fixture.invalid/e2.mkv","name":"2160p WEB-DL English","behaviorHints":{"bingeGroup":"cut","filename":"\#(name)"}}"#)
        }
        expect(!proof.admits(namedFile("Series.S01E02.720p.WEB-DL.x265-TEAM.mkv"), directOnly: true),
               "a high add-on label cannot hide an explicitly smaller file inside the same binge group")
        expect(proof.admits(namedFile("Series - 720 [2160p].mkv"), directOnly: true),
               "an absolute episode number is not a quality downgrade")
        let watchedFile = StreamRanking.episodeFile(namedFile("Show.S01E01.2160p.BluRay.x264-TEAM.mkv"))
        guard let fileProof = WatchedRelease(installed: installed, profile: profile, installation: token, addon: "Same",
                                            release: "cut", language: "en", resolution: 2160, measured: 2160, instant: true,
                                            sourceGrade: watchedFile.grade?.rawValue, releaseTeamKey: watchedFile.teamKey) else {
            expect(false, "watching a named release establishes a floor"); return
        }
        let named = namedFile("Show.S01E02.2160p.BluRay.x265-Team.mkv")
        expect(fileProof.admits(named, directOnly: true), "codec and case may change inside the same edition")
        expect(fileProof.admits(namedFile("Show.S01E02.4K.BluRay.x265-TEAM.mkv")), "4K remains equivalent to 2160p")
        for bad in ["Show.S01E02.2160p.WEB-DL.x265-TEAM.mkv", "Show.S01E02.2160p.BluRay.x265-OTHER.mkv",
                    "Show.S01E02.UHD.BluRay.1080p.x265-TEAM.mkv", "Show.S01E02.BluRay.1920x1080.x265-TEAM.mkv",
                    "Show.S01E02.2160p.BluRay.720p.x265-TEAM.mkv", "Show.S01E02.BluRay.x265-OTHER.mkv",
                    "[Other] Show - 02 [2160p.BluRay].x265-Else.mkv"] {
            expect(!fileProof.admits(namedFile(bad), directOnly: true), "reject contradictory release evidence in \(bad)")
        }
        let web = WatchedRelease(installed: installed, profile: profile, installation: token, addon: "Same",
                                 release: "cut", language: "en", resolution: 2160, measured: 2160, instant: true,
                                 sourceGrade: "webDL")
        expect(web?.admits(namedFile("Show.S01E02.WEBRip.2160p.x265-TEAM.mkv")) == false,
               "the real WEBRip tag before the resolution overrides the display label")
        expect(proof.admits(namedFile("Show {bad('720p')} S01E02.2160p.mkv")), "unexpanded formatter values are ignored")
        for tag in ["DualAudio", "MultiSubs", "UHD", "ENG", "HEVC", "AAC", "FECAB438"] {
            expect(StreamRanking.episodeFile(namedFile("[\(tag)] Show - 02 [1080p].mkv")).teamKey == nil,
                   "technical and audio prefix \(tag) is not a team")
        }
        let team = StreamRanking.episodeFile(namedFile("[Group-Raws] Show - 01 [1080p].mkv")).teamKey
        expect(team != nil && team == StreamRanking.episodeFile(namedFile("[group-raws] Show - 02 [1080p].mkv")).teamKey,
               "same fansub prefix is stable across episode and case")
        for filename in ["Show.S01E02.x265.2160p.mkv", "Show.S01E02 x264.mkv", "Show.S01E02v2.2160p.mkv"] {
            expect(WatchedRelease.matchesEpisode(namedFile(filename), season: 1, episode: 2),
                   "an encoder or file revision is not an extra episode in \(filename)")
        }
        for filename in ["Show.S01E01.x265.2160p.mkv", "Show.S01E02x03.mkv", "Show.S01E02.x03.mkv",
                         "Show.S01E02-03.x265.mkv", "Show.S01E02E03.x265.mkv", "Show.S01E02v2-03.mkv",
                         "Show.S01E02v2-E03v2.mkv", "Show.S01E02.x265.E03v2.mkv",
                         "Show.S01E02.x265.S01E03.mkv", "Show.S01E02.x2650.mkv"] {
            expect(!WatchedRelease.matchesEpisode(namedFile(filename), season: 1, episode: 2),
                   "a wrong or multi-episode file cannot become a positive match in \(filename)")
        }
        var saved = PreparedEpisodePick(seriesID: "fixture", originVideoID: "e1", videoID: "e2",
            url: "https://fixture.invalid/e2.mkv", title: "Title", name: "Series", type: "series",
            season: 1, episode: 2, poster: nil, qualityText: "2160p English", bingeGroup: "cut",
            headers: nil, torrent: false, infoHash: nil, fileIdx: nil, debridService: nil, debridFileId: nil,
            debridTorrentId: nil, preparedAt: Date(), stickyAddon: "Same", stickyBingeGroup: "cut",
            stickyAudioLanguage: "en", stickyResolution: 2160, installation: token)
        for (query, accepted) in [("s=1&e=2", true), ("season=01&episode=02", true),
                                  ("s=1&e=3", false), ("season=0&episode=2", false),
                                  ("s=1&e=2&filename=Show.S01E03.mkv", false),
                                  ("name=Show.S01E02.mkv&file=Show.S01E03.mkv", false),
                                  ("path=Show%2FS02E02.mkv", false), ("name=Show.S01E03.mkv", false),
                                  ("file=Show.S01E02.mkv", true), ("s=opaque&e=4102444800", true),
                                  ("s=1&season=1&e=2", false), ("season=1&e=2&episode=2", false),
                                  ("s=1&e=2&token=opaque", false), ("s=1&e=2&expire=1", false),
                                  ("s=1&e=2&exp=4102444800&sig=x", true), ("s=1&e=2&redirect=other", false)] {
            var offer = saved
            offer.url += "?" + query
            expect(proof.admits(saved: offer) == accepted, "saved next episode query " + query)
            let row = stream(#"{"url":"https://fixture.invalid/Show.S01E02.mkv?\#(query)","name":"2160p English","behaviorHints":{"bingeGroup":"cut"}}"#)
            let allowed = proof.admits(row) && WatchedRelease.matchesEpisode(row, season: 1, episode: 2)
            expect(allowed == accepted, "source selection must agree with prepared episode for " + query)
        }
        expect(!WatchedRelease.admitsDirectURL(URL(string: "https://fixture.invalid/a.mkv?s=1&e=2")!, signedQueryOnly: true),
               "an episode pair cannot bypass the per-file query whitelist")
        expect(!fileProof.admits(saved: saved) && proof.admits(saved: saved), "legacy pick cannot bypass a newer file anchor")
        saved.fileEvidence = .init(height: 2160, sourceGrade: "bluRay", releaseTeamKey: watchedFile.teamKey)
        expect(fileProof.admits(saved: saved), "a matching saved file can still start immediately")
        saved.fileEvidence = .init(height: 720, sourceGrade: "bluRay", releaseTeamKey: watchedFile.teamKey)
        expect(!fileProof.admits(saved: saved), "a saved high label cannot hide the file's lower resolution")
        saved.fileEvidence = .init(height: 2160, sourceGrade: "webDL", releaseTeamKey: watchedFile.teamKey)
        expect(!fileProof.admits(saved: saved), "saved source quality is checked again at handoff")
        saved.fileEvidence = .init(height: 2160, sourceGrade: "bluRay", releaseTeamKey: "different")
        expect(!fileProof.admits(saved: saved), "saved team is checked again at handoff")
        expect(anchor(nil, installed) == nil && anchor(nil, [installed[1]])?.installation == token,
               "legacy names bind only against a unique installation")
        expect(anchor(token, [installed[0]]) == nil && PlaybackInstallation.token(for: wanted, profile: "other") != token,
               "removed installations and another profile cannot impersonate the watched source")
        expect(PlaybackInstallation.token(for: wanted + "/manifest.json", profile: profile) == token,
               "the registry transport and lower-level engine base have the same identity")
        expect(WatchedRelease(installed: installed, profile: profile, installation: token, addon: "Same",
                              release: "cut", language: nil, resolution: 720, measured: 2160, instant: true) == nil,
               "an unknown watched audio language cannot authorise automatic playback")
        expect(WatchedRelease(installed: installed, profile: profile, installation: token, addon: "Same",
                              release: "cut", language: "en", resolution: 720, measured: nil, instant: true) == nil,
               "the label cannot substitute for an unknown decoded picture")
        let episodeRelease = Date(timeIntervalSince1970: 1_800_000_000)
        for order in [[("a", 1, 1), ("b", 1, 2), ("c", 1, 3)], [("a", 1, 8), ("b", 2, 1), ("c", 2, 2)]] {
            let rows = order.map { (id: $0.0, season: Optional($0.1), episode: Optional($0.2)) }
            expect(!WatchedRelease.isSuccessor("b", after: "a", in: rows, releaseDate: episodeRelease,
                                              now: episodeRelease.addingTimeInterval(-0.5))
                   && WatchedRelease.isSuccessor("b", after: "a", in: rows, releaseDate: episodeRelease, now: episodeRelease)
                   && !WatchedRelease.isSuccessor("c", after: "a", in: rows, releaseDate: nil, now: episodeRelease),
                   "an unaired successor blocks preparation without skipping ahead, including season rollover")
        }
        expect(WatchedRelease.isSuccessor("b", after: "a", in: [("a", 1, 8), ("b", 2, 1)])
               && !WatchedRelease.isSuccessor("b", after: "a", in: [("a", 1, 1), ("b", nil, 2)])
               && !WatchedRelease.isSuccessor("b", after: "a", in: [("a", 1, 1), ("b", 1, 3)])
               && !WatchedRelease.isSuccessor("b", after: "a", in: [("a", 1, 1), ("b", 1, 2), ("other", 1, 2)]),
               "only ordered identified metadata can name the successor, including a season handoff")
        expect(proof.admitsPrepared(watched, url: URL(string: watched.url!)!, base: wanted)
               && !proof.admitsPrepared(watched, url: URL(string: watched.url!)!, base: other)
               && !proof.admitsPrepared(watched, url: URL(string: expired.url!)!, base: wanted),
               "retained picks are checked again against the actual installation and exact link")
        let dualNumber = stream(#"{"url":"https://fixture.invalid/e2.mkv","name":"Show S01E02 - 014 2160p English","behaviorHints":{"bingeGroup":"cut","filename":"[Fansub] Show - 014 [2160p].mkv"}}"#)
        let unconfirmed = stream(#"{"url":"https://fixture.invalid/e2.mkv","name":"Show S01E02 - 014 2160p English","behaviorHints":{"bingeGroup":"cut","filename":"Show S01E02 - 014.mkv"}}"#)
        let differentAbsolute = stream(#"{"url":"https://fixture.invalid/e2.mkv","name":"Show S01E02 - 015 2160p English","behaviorHints":{"bingeGroup":"cut","filename":"Show - 014.mkv"}}"#)
        let numericUrl = stream(#"{"url":"https://fixture.invalid/2.mkv","name":"Show S01E02 - 014 2160p English","description":"1.4 GB English","behaviorHints":{"bingeGroup":"cut","filename":"[Fansub] Show - 014 [2160p].mkv"}}"#)
        let adjacent = stream(#"{"url":"https://fixture.invalid/e2.mkv","name":"Show S01E02 - 03 2160p English","behaviorHints":{"bingeGroup":"cut","filename":"Show - 03.mkv"}}"#)
        expect(WatchedRelease.matchesEpisode(numericUrl, season: 1, episode: 2),
               "a URL handle and a decimal file size are not competing absolute episode numbers")
        expect(!WatchedRelease.matchesEpisode(adjacent, season: 1, episode: 2),
               "an adjacent end of a range is not independent absolute evidence")
        let misleadingYear = stream(#"{"url":"https://fixture.invalid/e2.mkv","name":"Show - 2024 / Show S01E02 - 03 2160p English","behaviorHints":{"bingeGroup":"cut","filename":"Show - 03.mkv"}}"#)
        expect(!WatchedRelease.matchesEpisode(misleadingYear, season: 1, episode: 2),
               "an earlier number cannot disguise an adjacent range in the episode suffix")
        expect(WatchedRelease.matchesEpisode(dualNumber, season: 1, episode: 2)
               && !WatchedRelease.matchesEpisode(unconfirmed, season: 1, episode: 2)
               && !WatchedRelease.matchesEpisode(differentAbsolute, season: 1, episode: 2),
               "an independent filename can confirm an absolute episode label but a range never confirms itself")
        func described(_ text: String, quality: String = "2160p", filename: String = "Show.S01E02.2160p.WEB-DL.mkv") -> CoreStream {
            let description = String(decoding: try! JSONEncoder().encode(text), as: UTF8.self)
            return stream(#"{"url":"https://fixture.invalid/e2.mkv","name":"\#(quality) Dolby Vision","description":\#(description),"behaviorHints":{"bingeGroup":"cut","filename":"\#(filename)"}}"#)
        }
        for label in ["Audio: ENG", "Audio: 🇬🇧", "Audio: 🇺🇸", "Audio: JPN / ENG", "Audio: Japanese / ENG", "Audio: English"] {
            for quality in ["2160p", "4K"] {
                let row = described(label, quality: quality)
                expect(proof.admits(row, directOnly: true) && WatchedRelease.matchesEpisode(row, season: 1, episode: 2),
                       "live \(quality) preserves \(label) before the filename's resolution")
                var retained = saved
                retained.fileEvidence = .init(height: 2160, sourceGrade: "webDL", releaseTeamKey: nil,
                                               declaredAudioLanguage: StreamRanking.declaredEpisodeAudio(row, language: "en"))
                retained.qualityText = StreamRanking.signature(row)
                let copy = try! JSONDecoder().decode(PreparedEpisodePick.self, from: JSONEncoder().encode(retained))
                expect(proof.admits(saved: copy),
                       "retained \(quality) preserves \(label) before the filename's resolution")
            }
        }
        for label in ["The English Patient", "ENG", "Subtitles: English", "Audio: JPN · Subs: 🇺🇸",
                      "Audio: ENG subtitles", "Audio: French / ENG subtitles", "Audio: Japanese / Englishman",
                      "Audio: JPN / Subs: ENG", "Audio: FRA / English CC", "Audio: JPN / ENGdub",
                      "Audio: JPN [ENG captions]", "Audio: {ENG}", "Audio: Japanese · English title"] {
            expect(!proof.admits(described(label)), "a missing or caption-only audio claim is rejected before the filename · \(label)")
        }
        for label in ["No Audio: ENG", "Without Audio: English", "Audio: Japanese | ENG Forced Subs",
                      "Audio: Japanese | ENG (forced subtitles)", "Audio: English Commentary", "Description audio: ENG"] {
            for quality in ["4K", "2160p"] {
                expect(!proof.admits(described(label, quality: quality)), "no implicit field · \(quality) \(label)")
            }
        }
        for quality in ["4K", "2160p"] {
            let split = described("Audio:", quality: quality, filename: "ENG.Show.S01E02.2160p.WEB-DL.mkv")
            expect(!proof.admits(split), "an empty declaration cannot consume a filename across fields · \(quality)")
            expect(StreamRanking.declaredEpisodeAudio(split, language: "en") == nil,
                   "the saved declaration cannot consume a filename across fields · \(quality)")
        }
        for label in ["Audio: ENG.mkv", "Audio: ENG\n(subtitles only)", "Audio: ENG\nSubtitles"] {
            let row = described(label, quality: "4K")
            expect(!proof.admits(row), "an extension or wrapped caption cannot become a track")
        }
        let captionList = described("Audio: ENG\nSubtitles: JPN", quality: "4K")
        expect(proof.admits(captionList), "a separate Japanese caption list preserves declared English audio")
        let member = "Show.S01E02.2160p.WEB-DL.mkv"
        for parent in ["Show S01E02", "Show.S01E01-E10"] {
            expect(WatchedRelease.matchesEpisode(described(parent + "\n" + member), season: 1, episode: 2),
                   "multiline description repeats the exact proven member after \(parent)")
        }
        for audio in ["Audio: ENG", "Audio: Japanese / ENG", "AUDIO：🇬🇧"] {
            for parent in ["Show S01E02", "Show.S01E01-E10"] {
                for lines in [[audio, parent, member], [parent, audio, member], [parent, member, audio]] {
                    let row = described(lines.joined(separator: "\n"))
                    expect(WatchedRelease.matchesEpisode(row, season: 1, episode: 2)
                           && proof.admits(row) && proof.admits(row, directOnly: true),
                           "a complete audio field can accompany the exact member · \(audio) · \(parent)")
                }
            }
        }
        let package = "Show.S01E01-E10\n" + member
        for extra in ["Audio: ENG / S01E03", "Audio: ENG.mkv", "Audio: ENG / 03", "Audio: ENG%2F03",
                      "Subtitles: ENG", "Audio: ENG\nAudio: JPN", "Audio: ENG\nS02E02"] {
            expect(!WatchedRelease.matchesEpisode(described(extra + "\n" + package), season: 1, episode: 2),
                   "unknown fields and episode conflicts remain visible · \(extra)")
        }
        for description in ["Show.S02E01-E10\n" + member, "Show.S01E03-E10\n" + member,
                            "Show.S01E02\nOther.S01E02.mkv", "Show.S01E02\nShow.S01E02-E03.mkv"] {
            expect(!WatchedRelease.matchesEpisode(described("Audio: ENG\n" + description), season: 1, episode: 2),
                   "a track list cannot prove an incompatible episode or pack")
        }
        expect(!WatchedRelease.matchesEpisode(described("Show S01E02\nAudio: JPN / ENG\nOther.S01E02.mkv"),
                                               season: 1, episode: 2),
               "a language separator cannot split different filenames into parent and member")
        expect(!proof.admits(described("Audio: JPN\n" + package)),
               "a correct episode with only foreign audio still fails the watched release")
        for description in ["Show S01E03\n" + member, "Show S02E01-E10\n" + member, "Show S01E03-E10\n" + member,
                            "Show S01E01\nShow S01E02\n" + member, "Show S01E02\nOther.S01E02.mkv",
                            "Show.S01E02.720p.x265-OTHER.mkv\n" + member,
                            "Show.S01E02.720p.x265-OTHER%2Emkv\n" + member,
                            "Show.S01E02/Other.S01E02.mkv\n" + member,
                            "Show S01E02\nShow.S01E02-E03.mkv", "Show S01E02\n" + member + "\nS01E03"] {
            expect(!WatchedRelease.matchesEpisode(described(description), season: 1, episode: 2),
                   "a conflicting or unproven multiline listing cannot auto-advance")
        }
        for label in ["Audio: ENG", "Audio ENG + JPN", "Audio: JPN / ENG"] {
            let row = stream(#"{"url":"https://fixture.invalid/a.mkv","name":"2160p \#(label)","behaviorHints":{"bingeGroup":"cut"}}"#)
            expect(proof.admits(row) && StreamRanking.advertisesAudio(in: StreamRanking.signature(row), language: "en"),
                   "explicit audio field \(label) works for live and retained picks")
        }
        for label in ["ENG", "Englishman", "Audio: JPN Subs: ENG", "Audio: ENG Subs", "Audio: ENGdub", "Audio: JPN [ENG subtitles]"] {
            expect(!StreamRanking.advertisesAudio(in: "2160p \(label)", language: "en"),
                   "no English audio inferred from \(label)")
        }
        let subtitleLabels: [(String, String)] = [
            ("hi", "English audio Hindi subs"), ("en", "French audio English.Subs"),
            ("en", "French audio CC: English"), ("it", "English audio Subtitles: Italian"),
            ("ko", "English audio Korean_CC"), ("pt", "English audio SDH: Português"),
            ("fr", "English audio Subtitles: French / Hindi / Italian"),
            ("hi", "English audio Subtitles: French / Hindi / Italian"),
            ("it", "English audio Subtitles: French / Hindi / Italian"),
            ("zh", "English audio 中字"), ("ja", "English audio Japanese-subs"),
            ("de", "English audio Subtitles.German"), ("es", "English audio CC=Spanish"),
            ("ar", "English audio Arabic(subs)"), ("ru", "English audio Russian [captions]")
        ]
        for (lang, label) in subtitleLabels {
            let tagged = stream(#"{"url":"https://fixture.invalid/subs.mkv","name":"2160p \#(label)","behaviorHints":{"bingeGroup":"cut"}}"#)
            let languageProof = WatchedRelease(installed: installed, profile: profile, installation: token, addon: "Same",
                                               release: "cut", language: lang, resolution: 2160, measured: 2160, instant: true)
            let savedText = StreamRanking.signature(tagged)
            expect(languageProof?.admits(tagged, directOnly: true) == false
                   && !StreamRanking.advertisesAudio(in: savedText, language: lang),
                   "neither current rows nor saved labels can count captions as \(lang) audio in \(label)")
            let actual = lang == "en" ? "fr" : "en"
            expect(StreamRanking.advertisesAudio(tagged, language: actual)
                   && StreamRanking.advertisesAudio(in: savedText, language: actual),
                   "the actual \(actual) audio remains available beside \(label)")
        }
        for owner in ["signed-out-device", "account-B", "unclaimed"] {
            defaults.set(owner, forKey: ownerKey)
            expect(anchor(token, installed) == nil && !proof.admitsPrepared(watched, url: URL(string: watched.url!)!, base: wanted),
                   "automatic proof expires across account adoption with a reused main profile and base, \(owner)")
        }
        defaults.set("account-A", forKey: ownerKey)
        let conflictingEpisode = stream(#"{"url":"https://fixture.invalid/ShowS01E03.mkv","name":"2160p English","behaviorHints":{"bingeGroup":"cut"}}"#)
        expect(!WatchedRelease.matchesEpisode(conflictingEpisode, season: 1, episode: 2)
               && WatchedRelease.matchesEpisode(conflictingEpisode, season: 1, episode: 3)
               && !WatchedRelease.matchesEpisode(watched, season: nil, episode: 2),
               "contradictory path or missing season cannot answer an episode request")
        expect(!WatchedRelease.admitsDirectURL(URL(string: "https://fixture.invalid/a.mkv?token=opaque")!)
               && WatchedRelease.admitsDirectURL(URL(string: "https://fixture.invalid/a.mkv?token=opaque&expires=1000")!,
                                                 now: Date(timeIntervalSince1970: 999))
               && !WatchedRelease.admitsDirectURL(URL(string: "https://fixture.invalid/a.mkv?token=opaque&expires=1000")!,
                                                  now: Date(timeIntervalSince1970: 1000)),
               "signed links cannot be reused at expiry or without a known lifetime")
        let contradiction = stream(#"{"url":"https://fixture.invalid/e2.mkv","name":"S01E03 720p English","behaviorHints":{"bingeGroup":"other"}}"#)
        let confirmed = stream(#"{"infoHash":"AbCdEf","fileIdx":4,"name":"S01E02 2160p English","behaviorHints":{"bingeGroup":"cut"}}"#)
        let wrongFile = stream(#"{"infoHash":"abcdef","fileIdx":4,"name":"S01E03 2160p English","behaviorHints":{"bingeGroup":"other"}}"#)
        let sibling = stream(#"{"infoHash":"abcdef","fileIdx":5,"name":"S01E03 2160p English","behaviorHints":{"bingeGroup":"other"}}"#)
        func fromChosen(_ rows: [CoreStream]) -> CoreStreamSourceGroup {
            CoreStreamSourceGroup(id: wanted, addon: "Same", streams: rows)
        }
        let wrongInstall = CoreStreamSourceGroup(id: other, addon: "Same", streams: [watched])
        let fixtureRows = [watched, contradiction, different, opaque, expired, smaller, foreign, unknownAudio, confirmed]
        var diagnostics = ""
        let declined = proof.groups([wrongInstall, fromChosen(fixtureRows)], directOnly: true, report: { diagnostics = $0 })
        expect(declined.isEmpty && diagnostics == "input=10 installation=9 eligible=0 duplicate=2 release=1 resolution=1 foreignAudio=1 unprovenAudio=1 torrent=1 link=2",
               "the selection log counts the first veto and contains only categories and totals")
        let cached = proof.groups([fromChosen([confirmed, different])], cachedHashes: ["abcdef"], report: { diagnostics = $0 })
        expect(cached.first?.streams == [confirmed] && diagnostics == "input=2 installation=2 eligible=1 release=1",
               "a positive cache record is admitted with diagnostics enabled")
        _ = proof.groups([fromChosen([confirmed, watched])], report: { diagnostics = $0 }, matchesTarget: { _ in false })
        expect(diagnostics == "input=2 installation=2 eligible=0 cache=1 episode=1",
               "unconfirmed cache and episode mismatch remain distinct")
        let alternatives = (0..<62).map { index in
            stream(#"{"url":"https://fixture.invalid/other\#(index).mkv","name":"2160p English","behaviorHints":{"bingeGroup":"other"}}"#)
        }
        let unavailable = proof.groups([fromChosen(alternatives)], report: { diagnostics = $0 })
        expect(unavailable.isEmpty && diagnostics == "input=62 installation=62 eligible=0 release=62",
               "a full add-on reply with no matching release produces a specific rejection count")
        let unnamed = stream(#"{"url":"https://fixture.invalid/q.mkv","name":"2160p BluRay English","behaviorHints":{"bingeGroup":"cut"}}"#)
        let wrongTeam = stream(#"{"url":"https://fixture.invalid/r.mkv","name":"2160p BluRay English","behaviorHints":{"bingeGroup":"cut","filename":"Show.S01E02.2160p.BluRay.x265-OTHER.mkv"}}"#)
        expect(fileProof.groups([fromChosen([unnamed, named])]).first?.streams == [named],
               "the proven team outranks an interchangeable label even when the anonymous row came first")
        expect(fileProof.groups([fromChosen([unnamed, wrongTeam])]).isEmpty,
               "a contradicted team cannot make an unnamed safe-looking row win")
        expect(fileProof.groups([fromChosen([unnamed])]).first?.streams == [unnamed],
               "a single sparse sibling can still continue the watched group")
        expect(fileProof.preparedRow(in: [fromChosen([unnamed, named])], url: URL(string: unnamed.url!)!,
                                     season: 1, episode: 2) == nil,
               "an older unlabelled URL cannot bypass a better identified sibling at handoff")
        expect(fileProof.groups([fromChosen([unnamed, named])], directOnly: true, matchesTarget: { $0 != named }).first?.streams == [unnamed],
               "an exhausted candidate cannot suppress the only available sibling on retry")
        let absoluteSource = namedFile("[Group-Raws] Show - 014v2 [2160p].mkv")
        let number = StreamRanking.episodeFile(absoluteSource).numberedFileKey
        let absoluteProof = WatchedRelease(installed: installed, profile: profile, installation: token, addon: "Same",
                                           release: "cut", language: "en", resolution: 2160, measured: 2160,
                                           instant: true, numberedFileKey: number)
        let repeated = namedFile("Folder/[Group-Raws] Show - 014v2 [2160p].mkv")
        expect(number != nil && absoluteProof?.admits(repeated) == false &&
               absoluteProof?.groups([fromChosen([repeated])], advancing: true).isEmpty == true &&
               absoluteProof?.groups([fromChosen([repeated])]).isEmpty == false &&
               absoluteProof?.admits(namedFile("[Group-Raws] Show - 015 [2160p].mkv")) == true &&
               StreamRanking.episodeFile(namedFile("video.mkv")).numberedFileKey == nil,
               "the current numbered file remains retryable but a new URL cannot make it a new episode")
        let freshCodec = namedFile("Series.S01E02.x265.2160p.BluRay.mkv")
        expect(fileProof.preparedRow(in: [fromChosen([freshCodec])], url: URL(string: freshCodec.url!)!,
                                     season: 1, episode: 2)?.streams == [freshCodec],
               "a refreshed x265 row remains usable by the exact prepared episode")
        // A manual E1 -> E2 advance owns a small, exact set. The full sources
        // panel for E2 can time out on that installation while others answer.
        let partial = CoreStreamSourceGroup(id: other, addon: "Same", streams: [different])
        let realURL = URL(string: watched.url!)!
        func panel(_ fresh: [CoreStreamSourceGroup], old: [CoreStreamSourceGroup]? = nil,
                   selected: String? = token, owner: String = profile) -> [CoreStreamSourceGroup] {
            let previous = old ?? [fromChosen([watched, smaller])]
            return WatchedRelease.refreshingPanel(fresh, previous: previous, stream: watched, url: realURL,
                resolvedHash: nil, profile: owner, installation: selected)
        }
        func anchored(_ groups: [CoreStreamSourceGroup]) -> Bool {
            WatchedRelease.mountedOrigin(stream: watched, url: realURL, resolvedHash: nil,
                                         groups: groups, profile: profile, selectedInstallation: token)?.installation == token
        }
        let issued = WatchedRelease.Panel(titleID: "show", videoID: "E2", groups: [fromChosen([watched])],
                                         evidence: [fromChosen([watched])])
        func refresh(_ prior: WatchedRelease.Panel?, title: String = "show", video: String = "E2") -> WatchedRelease.Panel {
            WatchedRelease.episodePanel(titleID: title, videoID: video, groups: [partial], previous: prior,
                stream: watched, url: realURL, resolvedHash: nil, profile: profile, installation: token)
        }
        func opening(_ rows: [CoreStreamSourceGroup], registry: [(base: String, name: String)]? = nil,
                     url: URL? = nil) -> WatchedRelease.Panel? {
            WatchedRelease.resumeEvidence(titleID: "show", videoID: "E2", scopedGroups: rows,
                stream: watched, url: url ?? realURL, resolvedHash: nil, profile: profile,
                installation: nil, installed: registry ?? installed)
        }
        let resume = opening([fromChosen([watched, smaller]), partial])
        let firstRefresh = WatchedRelease.episodePanel(titleID: "show", videoID: "E2",
            groups: [partial], previous: resume, stream: watched, url: realURL,
            resolvedHash: nil, profile: profile, installation: nil)
        expect(resume?.groups.isEmpty == true && resume?.evidence == [fromChosen([watched])]
               && firstRefresh.groups == [partial] && anchored(firstRefresh.evidence),
               "Continue Watching keeps only exact launch proof when the first isolated answer omits it")
        expect(WatchedRelease.mountedOrigin(stream: watched, url: realURL, resolvedHash: nil,
               groups: firstRefresh.evidence, profile: profile, selectedInstallation: nil)?.installation == token,
               "the decoder can identify the resumed installation before its first frame")
        let stillOpening = WatchedRelease.episodePanel(titleID: "show", videoID: "E2", groups: [partial],
            previous: firstRefresh, stream: watched, url: realURL, resolvedHash: nil, profile: profile, installation: nil)
        expect(anchored(stillOpening.evidence) && stillOpening.groups == [partial],
               "two quick isolated replies before the first frame cannot lose the same proven resume")
        expect(anchored(refresh(firstRefresh).evidence) && !anchored(refresh(resume, title: "other").evidence)
               && !anchored(refresh(resume, video: "E3").evidence),
               "later same-episode refreshes keep the resume proof without leaking to a neighbour")
        expect(opening([fromChosen([watched, watched])])?.resumeInstallation == token &&
               opening([fromChosen([watched, contradiction])]) == nil &&
               opening([fromChosen([watched]), CoreStreamSourceGroup(id: other, addon: "Same", streams: [watched])]) == nil &&
               opening([fromChosen([contradiction])]) == nil &&
               opening([fromChosen([watched])], url: URL(string: "https://fixture.invalid/e1.mkv")) == nil,
               "must prove one mounted file from one add-on before the first refresh")
        expect(opening([fromChosen([watched])], registry: []) == nil &&
               opening([fromChosen([watched])], registry: installed + installed) == nil,
               "an absent or duplicate installation cannot establish launch authority")
        func later(_ owner: String, selected: String?, reply: CoreStreamSourceGroup) -> WatchedRelease.Panel {
            WatchedRelease.episodePanel(titleID: "show", videoID: "E2", groups: [reply], previous: resume,
                stream: watched, url: realURL, resolvedHash: nil, profile: owner, installation: selected)
        }
        let collision = later(profile, selected: nil, reply: CoreStreamSourceGroup(id: other, addon: "Same", streams: [watched]))
        let afterCollision = WatchedRelease.episodePanel(titleID: "show", videoID: "E2", groups: [partial],
            previous: collision, stream: watched, url: realURL, resolvedHash: nil, profile: profile, installation: nil)
        expect(WatchedRelease.mountedOrigin(stream: watched, url: realURL, resolvedHash: nil,
               groups: collision.evidence, profile: profile, selectedInstallation: nil) == nil
               && !anchored(afterCollision.evidence),
               "a conflicting reply from another installation retires inferred ownership even on later refreshes")
        expect(!anchored(later("different", selected: nil, reply: partial).evidence) &&
               !anchored(later(profile, selected: PlaybackInstallation.token(for: other, profile: profile), reply: partial).evidence) &&
               !anchored(later(profile, selected: token, reply: fromChosen([contradiction])).evidence),
               "a new profile, another selected installation or a conflicting answer invalidates launch proof")
        let updated = refresh(issued)
        expect(updated.groups == [partial] && anchored(updated.evidence) && anchored(refresh(updated).evidence),
               "the omitted link can prove the playing release but cannot be selected again")
        expect(!anchored(refresh(nil).evidence) && !anchored(refresh(issued, title: "different").evidence)
            && !anchored(refresh(issued, video: "E3").evidence),
               "a retired owner or another title or episode never inherits the mount")
        let afterTimeout = panel([partial])
        expect(anchored(afterTimeout) && WatchedRelease.isSuccessor("E3", after: "E2",
                in: [("E1", 1, 1), ("E2", 1, 2), ("E3", 1, 3)]),
               "a partial E2 panel must preserve the watched release for E3")
        expect(afterTimeout.contains(partial) && afterTimeout.filter { $0.id == wanted }.flatMap(\.streams) == [watched],
               "keep fresh alternatives and only the exact mounted row from an omitted installation")
        let siblingPanel = panel([fromChosen([different]), partial])
        expect(anchored(siblingPanel) && siblingPanel.count == 2 &&
               siblingPanel.first?.streams.contains(different) == true && !siblingPanel.flatMap(\.streams).contains(smaller),
               "an incomplete same-origin answer retains the mount without reviving omitted alternatives")
        let full = [partial, fromChosen([different, watched])]
        expect(panel(full) == full && panel(afterTimeout) == afterTimeout,
               "complete and repeated panel refreshes do not duplicate the winner")
        expect(!anchored(panel([fromChosen([contradiction])])) &&
               !anchored(panel([fromChosen([watched, contradiction])])) &&
               anchored(panel([partial], old: [fromChosen([watched, watched])])) &&
               !anchored(panel([partial], old: [fromChosen([watched, contradiction])])) &&
               !anchored(panel([partial], old: [fromChosen([different])])) &&
               !anchored(panel([partial], selected: nil)) && !anchored(panel([partial], owner: "other")),
               "a panel cannot manufacture proof for a conflict, absent row, stale profile or missing installation")
        let indexed = WatchedRelease.refreshingPanel([fromChosen([sibling])], previous: [fromChosen([confirmed])],
            stream: confirmed, url: nil, resolvedHash: "abcdef", profile: profile, installation: token)
        expect(indexed.first?.streams == [confirmed, sibling] &&
               WatchedRelease.refreshingPanel([fromChosen([wrongFile])], previous: indexed, stream: confirmed,
                   url: nil, resolvedHash: "abcdef", profile: profile, installation: token).isEmpty,
               "an indexed file is identified by hash and index, including conflicting replies")
        expect(proof.groups([fromChosen([watched, contradiction])]).isEmpty
               && proof.groups([fromChosen([contradiction]), fromChosen([watched])]).isEmpty,
               "a conflicting URL on the same installation is rejected before release filtering")
        expect(proof.groups([fromChosen([confirmed, wrongFile])], cachedHashes: ["abcdef"]).isEmpty
               && proof.groups([fromChosen([confirmed, sibling])], cachedHashes: ["abcdef"]).first?.streams == [confirmed],
               "one confirmed hash/file cannot prove conflicting episodes while different file indices remain valid")
        var switched = 0, unsafe = 0
        for n in 0..<100 {
            SourcePreferences.stub.useAddonOrder = n.isMultiple(of: 2)
            let pivot = n % negatives.count
            var rows = Array(negatives[pivot...]) + negatives.prefix(pivot)
            rows.insert(watched, at: n % (negatives.count + 1))
            let ours = CoreStreamSourceGroup(id: wanted, addon: "Same", streams: rows)
            let theirs = CoreStreamSourceGroup(id: other, addon: "Same", streams: [watched, different])
            let groups = n.isMultiple(of: 3) ? [ours, theirs] : [theirs, ours]
            let mounted = URL(string: watched.url!)!
            let binding = WatchedRelease.engineBase(for: watched, groups: groups, profile: profile, selectedInstallation: token)
            if binding != wanted
                || WatchedRelease.engineBase(for: watched, groups: groups, profile: profile, selectedInstallation: nil) != nil
                || WatchedRelease.engineBase(for: watched, groups: [theirs], profile: profile, selectedInstallation: token) != nil
                || proof.preparedRow(in: groups, url: mounted, season: 1, episode: 2)?.id != wanted
                || proof.preparedRow(in: [theirs], url: mounted, season: 1, episode: 2) != nil
                || proof.preparedRow(in: [ours, ours], url: mounted, season: 1, episode: 2) != nil { unsafe += 1 }
            let eligible = proof.groups(groups, directOnly: true)
            let selected = automaticNext(eligible, anchor: ("Same", "cut"), floor: 720, keep: true)
            // Simulate the reduced quality cap on a metered route. It can empty the list,
            // but cannot put a cheaper rejected stream back into the automatic candidate set.
            SourcePreferences.stub.noFiltersActive = false
            SourcePreferences.stub.maxResolution = 720
            let limited = automaticNext(eligible, anchor: ("Same", "cut"), floor: 720, keep: true)
            if !limited.isEmpty && limited != [watched] { unsafe += 1 }
            SourcePreferences.stub.maxResolution = 0
            SourcePreferences.stub.noFiltersActive = true
            if selected != [watched] || eligible.map(\.id) != [wanted] { switched += 1 }
            if !proof.groups([theirs]).isEmpty { unsafe += 1 }
            let mount = URL(string: watched.url!)
            if WatchedRelease.mountedOrigin(stream: watched, url: mount, resolvedHash: nil, groups: groups, profile: profile) != nil
                || WatchedRelease.mountedOrigin(stream: watched, url: mount, resolvedHash: nil, groups: groups, profile: profile,
                                                selectedInstallation: token)?.installation != token { unsafe += 1 }
        }
        expect(switched == 0 && unsafe == 0 && !profile.isEmpty && installed.count == 2,
               "100 pre-dedup permutations keep the watched installation, release, language, decoded floor and instant transport: \(switched) switches, \(unsafe) ambiguous accepts")
        SourcePreferences.stub = StubPrefs()
    }

    private static func staleReleaseHintNeverOverridesTheAnchor() {
        let hint = "show s01e07 1080p web"
        let anchored = stream(#"{"url":"https://cdn.invalid/a-1080.mkv","name":"Show S01E08 1080p WEB"}"#)
        let left = stream(#"{"url":"https://cdn.invalid/b-1080.mkv","name":"Show S01E08 1080p WEB","behaviorHints":{"bingeGroup":"B|old"}}"#)
        let ownGroup = stream(#"{"url":"https://cdn.invalid/a-pack-1080.mkv","name":"Show S01E08 1080p WEB","behaviorHints":{"bingeGroup":"A|pack"}}"#)
        let ownRemux = stream(#"{"url":"https://cdn.invalid/a-remux-2160.mkv","name":"Show S01E08 2160p REMUX"}"#)
        let anchor = (addon: Optional("A"), bingeGroup: String?.none)
        for addonOrder in [false, true] {
            SourcePreferences.stub = StubPrefs()
            SourcePreferences.stub.useAddonOrder = addonOrder
            for groups in [[group("B", [left]), group("A", [anchored])], [group("A", [anchored]), group("B", [left])]] {
                expect(automaticNext(groups, anchor: anchor, floor: 1080, keep: true, hint: hint,
                                     binge: "B|old").first?.id == anchored.id,
                       "a stale release hint from an add-on the viewer left never outranks the anchored add-on, addonOrder=\(addonOrder)")
            }
            expect(automaticNext([group("A", [ownRemux, ownGroup])], anchor: anchor, floor: 1080, keep: true,
                                 binge: "A|pack").first?.id == ownGroup.id,
                   "a release hint the anchored add-on carries still names its release, addonOrder=\(addonOrder)")
        }
        SourcePreferences.stub = StubPrefs()
    }

    /// The owner's incident, through the automatic path: watching a cached debrid release at 1080p, the next
    /// episode is missing from it. The binge never takes a raw P2P torrent while a non-P2P source qualifies,
    /// never takes a lower resolution than the one watched, and shows the source list only when nothing
    /// qualifies. Mid-play failover follows the same rule and never opens a raw hash.
    private static func automaticFallbackKeepsClassAndFloor() {
        let debridHash = String(repeating: "d4", count: 20)
        let rawHash = String(repeating: "c3", count: 20)
        let debrid1080 = stream(#"{"url":"https://debrid.invalid/b-1080.mkv","infoHash":"\#(debridHash)","name":"[RD+] Show S01E05 1080p WEB"}"#)
        let debrid720 = stream(#"{"url":"https://debrid.invalid/b-720.mkv","infoHash":"\#(String(repeating: "f6", count: 20))","name":"[RD+] Show S01E05 720p WEB"}"#)
        let raw1080 = stream(#"{"infoHash":"\#(rawHash)","fileIdx":4,"name":"Show S01E05 1080p WEB"}"#)
        let raw2160 = stream(#"{"infoHash":"\#(String(repeating: "e5", count: 20))","fileIdx":4,"name":"Show S01E05 2160p WEB"}"#)
        let usenet1080 = stream(#"{"url":"https://nzb.invalid/get/5","name":"Usenet Show S01E05 1080p WEB"}"#)
        let direct1080 = stream(#"{"url":"https://cdn.invalid/s01e05-1080.mkv","name":"Show S01E05 1080p WEB"}"#)
        let direct480 = stream(#"{"url":"https://cdn.invalid/s01e05-480.mkv","name":"Show S01E05 480p WEB"}"#)
        expect(StreamRanking.isPeerToPeer(raw1080) && !StreamRanking.isPeerToPeer(debrid1080)
               && !StreamRanking.isPeerToPeer(usenet1080) && !StreamRanking.isPeerToPeer(direct480),
               "source class: only a raw torrent is peer to peer; debrid, usenet and direct HTTP are not")
        expect(!StreamRanking.isPeerToPeer(raw1080, debridCachedHashes: [rawHash]),
               "source class: a raw torrent the viewer's debrid service holds cached is not peer to peer")
        let anchor = (addon: Optional("A"), bingeGroup: Optional("pack-a"))
        for addonOrder in [false, true] {
            SourcePreferences.stub = StubPrefs()
            SourcePreferences.stub.useAddonOrder = addonOrder
            for incident in [[group("B", [debrid720, debrid1080]), group("C", [raw2160, raw1080])],
                             [group("C", [raw2160, raw1080]), group("B", [debrid720, debrid1080])]] {
                let next = automaticNext(incident, anchor: anchor, floor: 1080, keep: true)
                expect(next.first?.id == debrid1080.id,
                       "incident: the cached debrid row at the watched resolution wins over raw torrents, addonOrder=\(addonOrder)")
                expect(!next.contains { $0.id == debrid720.id },
                       "incident: a lower resolution is never an automatic candidate, addonOrder=\(addonOrder)")
                expect(next.count == 3 && next.dropFirst().allSatisfy(\.isTorrent),
                       "incident: raw torrents follow every non-P2P row, left to the resolver's debrid check, addonOrder=\(addonOrder)")
                expect(automaticNext(incident, anchor: anchor, floor: 1080, keep: true,
                                     pin: ResolvedPin(addon: "C")).first?.id == debrid1080.id,
                       "a pinned add-on's raw torrent still yields to a non-P2P row after a non-P2P episode, addonOrder=\(addonOrder)")
                let failover = StreamRanking.automaticEpisodeGroups(incident, qualityFloor: 1080, keepInstantSource: true,
                                                                    allowDebridResolution: false)
                expect(automaticNext(failover, anchor: anchor, floor: 1080, keep: true).map(\.id) == [debrid1080.id],
                       "mid-play failover crosses add-ons inside the class and floor and never opens a raw hash, addonOrder=\(addonOrder)")
            }
            expect(automaticNext([group("B", [debrid720]), group("H", [direct480])], anchor: anchor, floor: 1080,
                                 keep: true).isEmpty,
                   "nothing at or above the watched resolution: the viewer chooses from the source list, addonOrder=\(addonOrder)")
            expect(automaticNext([group("C", [raw1080]), group("U", [usenet1080])], anchor: anchor, floor: 1080,
                                 keep: true).first?.id == usenet1080.id,
                   "usenet counts as non-P2P, addonOrder=\(addonOrder)")
            expect(automaticNext([group("C", [raw1080]), group("H", [direct1080])], anchor: anchor, floor: 1080,
                                 keep: true).first?.id == direct1080.id,
                   "direct HTTP counts as non-P2P, addonOrder=\(addonOrder)")
            let torrentsOnly = automaticNext([group("C", [raw1080]), group("D", [raw2160])], anchor: anchor,
                                             floor: 1080, keep: true)
            expect(torrentsOnly.count == 2 && torrentsOnly.allSatisfy(\.isTorrent),
                   "with only torrents, they stay candidates for a debrid link the resolver must prove, addonOrder=\(addonOrder)")
            expect(automaticNext([group("C", [raw1080]), group("B", [debrid720])], anchor: anchor, floor: 1080,
                                 keep: false).map(\.id) == [raw1080.id],
                   "after a P2P episode the torrent at the watched resolution beats a lower debrid row, addonOrder=\(addonOrder)")
            expect(automaticNext([group("B", [debrid1080]), group("C", [raw1080])],
                                 anchor: (addon: Optional("C"), bingeGroup: nil), floor: 1080, keep: true,
                                 hint: "show s01e04 1080p web", cached: [rawHash]).first?.id == raw1080.id,
                   "a raw torrent the debrid service holds cached keeps the watched add-on in front, addonOrder=\(addonOrder)")
        }
        SourcePreferences.stub = StubPrefs()
    }

    private static func ranksOnlyTheRequestedOrder() {
        let first = stream(#"{"url":"https://cdn.invalid/a.mkv","name":"Show 1080p WEB","behaviorHints":{"bingeGroup":"pack"}}"#)
        let second = stream(#"{"url":"https://cdn.invalid/b.mkv","name":"Show 1080p WEB","behaviorHints":{"bingeGroup":"pack"}}"#)
        let duplicate = stream(#"{"url":"https://cdn.invalid/a.mkv","name":"Rival 1080p WEB"}"#)
        let groups = [group("B", [duplicate, direct720]), group("A", [first, second])]
        defer { SourcePreferences.stub = StubPrefs() }
        for addonOrder in [false, true] {
            SourcePreferences.stub = StubPrefs()
            SourcePreferences.stub.useAddonOrder = addonOrder
            for (strict, preserve) in [(true, true), (false, true), (false, false)] {
                var reads: [String] = []
                let rows = StreamRanking.rankedCandidates(groups, continuity: hint1080, binge: "pack",
                    pin: ResolvedPin(addon: "A"), sticky: (addon: "A", bingeGroup: "pack"),
                    stickyAuthoritative: false, preserveChosenRelease: preserve, desiredAudioLanguage: "en",
                    qualityFloor: 1080, keepInstantSource: true, strictEpisode: strict,
                    providerPenalty: { reads.append($0); return $0 == "B" })
                let expected = strict ? [first, second] :
                    (addonOrder && !preserve ? [first, direct720, second] : [first, second, direct720])
                let mode = "strict=\(strict) preserve=\(preserve) addonOrder=\(addonOrder)"
                expect(rows == expected, "ranking preserves stable ties, the pinned duplicate and floor admission, \(mode)")
                // One priority read in the chosen order and one score read when ranking is enabled.
                let perRow = (preserve ? 1 : 0) + (addonOrder ? 0 : 1)
                expect(reads.filter { $0 == "A" }.count == 2 * perRow
                       && reads.filter { $0 == "B" }.count == (strict ? 1 : 2) * perRow,
                       "ranking does not run a discarded order over admitted rows, \(mode)")
            }
        }
    }

    private static func automaticEpisodeAdmission() {
        let anchor = (addon: Optional("A"), bingeGroup: Optional("pack"))
        let best = stream(#"{"url":"https://cdn.invalid/ep5","name":"Show 1080p","behaviorHints":{"bingeGroup":"pack"}}"#)
        let alternate = stream(#"{"url":"https://cdn.invalid/alternate","name":"Show 1080p","behaviorHints":{"bingeGroup":"pack"}}"#)
        let smaller = stream(#"{"url":"https://cdn.invalid/lower","name":"Show 720p","behaviorHints":{"bingeGroup":"pack"}}"#)
        let other4K = stream(#"{"url":"https://cdn.invalid/other","name":"Show 4K","behaviorHints":{"bingeGroup":"other"}}"#)
        let unknown = stream(#"{"url":"https://cdn.invalid/unknown","name":"Show","behaviorHints":{"bingeGroup":"pack"}}"#)
        let raw = stream(#"{"infoHash":"\#(String(repeating: "c3", count: 20))","fileIdx":5,"name":"[RD+] Show 1080p","behaviorHints":{"bingeGroup":"pack"}}"#)
        expect(StreamRanking.isPeerToPeer(raw), "a cache marker alone never proves a hash resolved")
        for addonOrder in [true, false] {
            SourcePreferences.stub = StubPrefs()
            SourcePreferences.stub.useAddonOrder = addonOrder
            let rivals = [group("B", [best]), group("A", [other4K, smaller])]
            let fallback = automaticNext(rivals, anchor: anchor, floor: 1080, keep: true)
            expect(Set(fallback.map(\.id)) == Set([best.id, other4K.id]),
                   "release missing: another add-on's row and another release at or above the floor qualify, the lower label does not")
            let good = [group("a", [smaller, best, alternate, other4K, unknown])]
            let candidates = automaticNext(good, anchor: anchor, floor: 1080, keep: true)
            expect(candidates.map(\.id) == [best.id, alternate.id, unknown.id, other4K.id],
                   "the watched release leads, unlabelled rows included for the decoded check, then other releases, addonOrder=\(addonOrder)")
            let held = StreamRanking.episodeAlternatives(good, ranked: candidates, selected: best)
            expect(held.flatMap(\.streams).map(\.id) == [alternate.id, unknown.id, other4K.id],
                   "the first frame can retry a qualifying direct link before live rows arrive")
            let crossAddon = StreamRanking.episodeAlternatives(rivals, ranked: fallback, selected: other4K)
            expect(crossAddon.flatMap(\.streams).map(\.id) == [best.id] && crossAddon.first?.addon == "B",
                   "held alternatives keep qualifying rows from every add-on")
            let directOnly = StreamRanking.automaticEpisodeGroups([group("A", [raw, smaller, best])],
                qualityFloor: 1080, keepInstantSource: true, allowDebridResolution: false)
            expect(directOnly.flatMap(\.streams) == [best], "synchronous failover cannot open a raw hash")
        }
        SourcePreferences.stub = StubPrefs()
    }

    /// ADV-3: an add-on that publishes no release groups keeps the binge on the row whose quality signature
    /// matches the watched one, ahead of a better scoring row from the same or another add-on.
    private static func sameAddonSignatureStandsInForTheRelease() {
        let hint = "show s01e05 1080p web"
        let web1080 = stream(#"{"url":"https://cdn.invalid/a-web-1080.mkv","name":"Show S01E06 1080p WEB"}"#)
        let remux2160 = stream(#"{"url":"https://cdn.invalid/a-remux-2160.mkv","name":"Show S01E06 2160p REMUX"}"#)
        let cachedHash = String(repeating: "a7", count: 20)
        let cached2160 = stream(#"{"url":"https://debrid.invalid/b-2160.mkv","infoHash":"\#(cachedHash)","name":"[RD+] Show S01E06 2160p"}"#)
        let groups = [group("B", [cached2160]), group("A", [remux2160, web1080])]
        for addonOrder in [false, true] {
            SourcePreferences.stub = StubPrefs()
            SourcePreferences.stub.useAddonOrder = addonOrder
            let next = automaticNext(groups, anchor: (addon: Optional("A"), bingeGroup: nil), floor: 1080, keep: true,
                                     hint: hint, cached: [cachedHash])
            expect(next.first?.id == web1080.id && next.count == 3,
                   "an add-on with no release groups keeps the row matching the watched signature, addonOrder=\(addonOrder)")
            if !addonOrder {
                // Both 2160p rows outscore the 1080p WEB row, so the generic rank leads with the REMUX.
                expect(automaticNext(groups, anchor: (addon: Optional("A"), bingeGroup: Optional("pack")), floor: 1080,
                                     keep: true, hint: hint, cached: [cachedHash]).first?.id == remux2160.id,
                       "with a known release, a signature match alone is not the watched release")
                expect(automaticNext(groups, anchor: (addon: Optional("A"), bingeGroup: nil), floor: 1080, keep: true,
                                     cached: [cachedHash]).first?.id == remux2160.id,
                       "with no watched signature, nothing stands in for the release")
            }
        }
        SourcePreferences.stub = StubPrefs()
    }
}

/// The real automatic next-episode ranking every binge lane uses (prepare, preload, cold advance, episode panel,
/// Continue Watching successor and mid-play failover): strict admission plus the chosen-release order.
private func automaticNext(_ groups: [CoreStreamSourceGroup], anchor: (addon: String?, bingeGroup: String?),
                           floor: Int?, keep: Bool, hint: String? = nil, binge: String? = nil,
                           pin: ResolvedPin? = nil, cached: Set<String> = [],
                           unhealthy: Set<String> = []) -> [CoreStream] {
    StreamRanking.rankedCandidates(groups, continuity: hint, binge: binge, pin: pin, sticky: anchor,
        stickyAuthoritative: false, preserveChosenRelease: true, desiredAudioLanguage: "en",
        qualityFloor: floor, keepInstantSource: keep, strictEpisode: true,
        providerPenalty: { unhealthy.contains($0) }, debridCachedHashes: cached)
}

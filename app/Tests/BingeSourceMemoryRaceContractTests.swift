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

enum DebridService: String { case torBox }
struct DebridEpisode { let season: Int; let episode: Int }

enum LastStreamStore {
    struct Entry {
        let videoId: String
        let url: String
        let type: String
        let debridService: String?
        let infoHash: String?
        let linkSavedAt: Date?
        let debridTorrentId: Int?
        let debridFileId: Int?
        let fileIdx: Int?
        let season: Int?
        let episode: Int?
    }
}

actor DebridCoordinator {
    static let shared = DebridCoordinator()
    func reresolve(service: DebridService, infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                   episode: DebridEpisode? = nil, requiresSemanticSelection: Bool) async throws -> URL {
        throw StubError.unavailable
    }
}

enum StubError: Error { case unavailable }

enum VortXSyncManager { static let appliedAddonOrder: [String] = [] }
enum AddonTombstones { static func normalize(_ value: String) -> String { value } }

final class DebridKeys {
    static let shared = DebridKeys()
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
    static func matches(_ s: CoreStream, addon: String, pin: ResolvedPin) -> Bool { addon == pin.addon }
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
private let cometTorrent1080 = stream(#"{"infoHash":"deadbeefdeadbeef","name":"Comet 1080p WEB"}"#)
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
                    "prepare and advance have the same language-compatible winner")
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
            StreamRanking.rankedCandidates(groups, continuity: "naruto 720p web", binge: "debrid|720",
                sticky: chosen1080, stickyAuthoritative: false, preserveChosenRelease: true, qualityFloor: floor)
        }
        expect(nextEpisode(ratchet, floor: nil).first?.id == ep720.id,
               "fixture: without a floor the fallback's continuity hints keep the binge on 720p (the ratchet)")
        expect(nextEpisode(ratchet, floor: 1080).first?.id == ep1080.id,
               "the explicit pick's resolution floor returns the next episode to 1080p")
        expect(nextEpisode(ratchet, floor: 1080).map(\.id) == [ep1080.id, ep720.id, ep480.id],
               "below-floor releases stay in order as fallbacks, never removed")
        expect(StreamRanking.best(ratchet, continuity: "naruto 720p web", binge: "debrid|720", sticky: chosen1080,
                                  stickyAuthoritative: false, preserveChosenRelease: true, qualityFloor: 1080)?.id == ep1080.id,
               "prepare and advance agree on the floored winner")
        let rival1080 = stream(#"{"url":"https://cdn.invalid/rival-1080.mkv","name":"Naruto 1080p WEB Rival"}"#)
        expect(nextEpisode([group("Debrid", [ep720]), group("Rival", [rival1080])], floor: 1080).first?.id == ep720.id,
               "the floor never moves the binge off the chosen add-on")
        expect(nextEpisode([group("Debrid", [ep720, ep480])], floor: 1080).first?.id == ep720.id,
               "with nothing at the floor, the best remaining release in the chosen add-on plays")
        chosenAddonAnsweredKeepsTheBinge()
        floorStaysInsideTheChosenAddon()
        instantEpisodeNeverBingesOntoP2P()
        automaticEpisodeAdmission()
        for rung in [4000, 2160, 1440, 1080, 720, 576, 540, 480, 360, 0] {
            expect(EpisodicAssetSanityPolicy.qualityStep(rung) == StreamRanking.resolutionTierStep(rung),
                   "the first-frame quality floor and the failover quality cap share one ladder at \(rung)")
        }

        // Sanity on the fixtures themselves (proves the real CoreStream decode + classification we rely on).
        expect(cometDirect1080.playableURL != nil && !cometDirect1080.isTorrent && !cometDirect1080.isYouTubeTrailer,
               "fixture: the rival is a playable non-torrent, non-trailer stream")
        expect(cometDirect1080.isTorrent == false && cometTorrent1080.isTorrent,
               "fixture: the torrent variant classifies as a torrent, the direct one does not")
        expect(cometTorrent1080.playableURL != nil, "fixture: a movie torrent resolves a playable (file-0) URL")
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
        expect(callerSource.components(separatedBy: "EpisodeSourceCollection.collect(").count - 1 == 7
               && collector.contains("deadlineExpired: ProcessInfo.processInfo.systemUptime >= auxiliaryDeadline")
               && collector.contains("let auxiliaryDeadline = min(deadline,"),
               "caller clock: episode/CW/refind collection uses an owned absolute settlement deadline")
        expect(!callerSource.contains("secondsSinceFirstPlayable"),
               "caller clock: no production raw settle loop retains the first-playable reset")
        expect(callerSource.components(separatedBy: ".startedAt + NextEpisodePreparationBudget.sourceWindow(wantedAddon:").count - 1 == 5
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

    /// Owner rule: when the add-on the viewer is watching answered with a row for the next episode, a row
    /// from another add-on is never preferred, whatever its cache state, source type, resolution, opaque
    /// group, add-on order or continuity text. The documented exceptions are the viewer's own explicit pin
    /// and a known foreign-audio claim (binge language continuity, asserted above).
    private static func chosenAddonAnsweredKeepsTheBinge() {
        let chosen = (addon: Optional("AIOStreams"), bingeGroup: Optional("rel-A"))
        let otherRelease = stream(#"{"infoHash":"\#(String(repeating: "a1", count: 20))","fileIdx":1,"name":"Show S02E16 480p","behaviorHints":{"bingeGroup":"rel-Z"}}"#)
        let sameRelease = stream(#"{"url":"https://cdn.invalid/rel-a-720.mkv","name":"Show S02E16 720p WEB","behaviorHints":{"bingeGroup":"rel-A"}}"#)
        let cachedHash = String(repeating: "b2", count: 20)
        let cached2160 = stream(#"{"url":"https://debrid.invalid/rival-2160.mkv","infoHash":"\#(cachedHash)","name":"[RD+] Show S02E16 2160p","behaviorHints":{"bingeGroup":"rel-A"}}"#)
        let usenet1080 = stream(#"{"url":"https://nzb.invalid/get/16","name":"Usenet Show S02E16 1080p WEB"}"#)
        let hinted1080 = stream(#"{"url":"https://cdn.invalid/hinted-1080.mkv","name":"Show S02E16 1080p WEB","behaviorHints":{"bingeGroup":"debrid|1080"}}"#)
        let rivals = [group("Debridio", [cached2160]), group("Usenet", [usenet1080]), group("Comet", [hinted1080])]
        for addonOrder in [false, true] {
            SourcePreferences.stub = StubPrefs()
            SourcePreferences.stub.useAddonOrder = addonOrder
            for chosenRow in [otherRelease, sameRelease] {
                for groups in [rivals + [group("AIOStreams", [chosenRow])], [group("AIOStreams", [chosenRow])] + rivals] {
                    let ranked = StreamRanking.rankedCandidates(groups, continuity: "show 1080p web", binge: "debrid|1080",
                        pin: nil, sticky: chosen, stickyAuthoritative: false, preserveChosenRelease: true,
                        desiredAudioLanguage: "en", qualityFloor: 1080, providerPenalty: { (_: String) -> Bool in false },
                        debridCachedHashes: [cachedHash])
                    expect(ranked.first?.id == chosenRow.id,
                           "owner rule: the chosen add-on's \(chosenRow.id == sameRelease.id ? "same" : "other") release leads every other add-on, addonOrder=\(addonOrder)")
                    expect(StreamRanking.best(groups, continuity: "show 1080p web", binge: "debrid|1080", sticky: chosen,
                                              stickyAuthoritative: false, preserveChosenRelease: true,
                                              desiredAudioLanguage: "en", qualityFloor: 1080,
                                              debridCachedHashes: [cachedHash])?.id == chosenRow.id,
                           "owner rule: the advance picks the same chosen add-on row, addonOrder=\(addonOrder)")
                }
            }
            let both = StreamRanking.rankedCandidates(rivals + [group("AIOStreams", [otherRelease, sameRelease])],
                continuity: nil, sticky: chosen, stickyAuthoritative: false, preserveChosenRelease: true,
                desiredAudioLanguage: "en", qualityFloor: 1080, debridCachedHashes: [cachedHash])
            expect(both.prefix(2).map(\.id) == [sameRelease.id, otherRelease.id],
                   "owner rule: inside the chosen add-on the chosen release leads, then its other releases, addonOrder=\(addonOrder)")
            let absent = StreamRanking.rankedCandidates(rivals, continuity: nil, sticky: chosen, stickyAuthoritative: false,
                preserveChosenRelease: true, desiredAudioLanguage: "en", qualityFloor: 1080, debridCachedHashes: [cachedHash])
            expect(absent.count == 3, "owner rule: with the chosen add-on silent, every other add-on stays available")
        }
        SourcePreferences.stub = StubPrefs()
    }

    /// T9 (RC4 latent risk): the label floor reorders rows only inside the chosen add-on. With the chosen add-on
    /// silent, a raw "1080p" torrent must not climb over a cached debrid 720p row on its label alone; the
    /// source-type tier and cache order decide.
    private static func floorStaysInsideTheChosenAddon() {
        let debridHash = String(repeating: "d4", count: 20)
        let debrid720 = stream(#"{"url":"https://debrid.invalid/b-720.mkv","infoHash":"\#(debridHash)","name":"[RD+] Show S01E05 720p WEB"}"#)
        let raw1080 = stream(#"{"infoHash":"\#(String(repeating: "c3", count: 20))","fileIdx":4,"name":"Show S01E05 1080p WEB"}"#)
        for addonOrder in [false, true] {
            SourcePreferences.stub = StubPrefs()
            SourcePreferences.stub.useAddonOrder = addonOrder
            for groups in [[group("B", [debrid720]), group("C", [raw1080])], [group("C", [raw1080]), group("B", [debrid720])]] {
                let absent = StreamRanking.rankedCandidates(groups, continuity: nil,
                    sticky: (addon: Optional("A"), bingeGroup: nil), stickyAuthoritative: false,
                    preserveChosenRelease: true, qualityFloor: 1080)
                if !addonOrder {
                    expect(absent.first?.id == debrid720.id,
                           "T9: chosen add-on absent, a cached debrid 720p row beats a raw 1080p torrent despite the 1080 floor")
                }
                expect(absent.count == 2, "T9: the floor is a preference, both rows stay available, addonOrder=\(addonOrder)")
                let chosenC = StreamRanking.rankedCandidates(groups, continuity: nil,
                    sticky: (addon: Optional("C"), bingeGroup: nil), stickyAuthoritative: false,
                    preserveChosenRelease: true, qualityFloor: 1080)
                expect(chosenC.first?.id == raw1080.id,
                       "T9: when C is the chosen add-on its row still leads, addonOrder=\(addonOrder)")
            }
        }
        SourcePreferences.stub = StubPrefs()
    }

    private static func automaticEpisodeAdmission() {
        let preferred = (addon: Optional("A"), bingeGroup: Optional("pack"))
        let best = stream(#"{"url":"https://cdn.invalid/ep5","name":"Show 1080p","behaviorHints":{"bingeGroup":"pack"}}"#)
        let alternate = stream(#"{"url":"https://cdn.invalid/alternate","name":"Show 1080p","behaviorHints":{"bingeGroup":"pack"}}"#)
        let smaller = stream(#"{"url":"https://cdn.invalid/lower","name":"Show 720p","behaviorHints":{"bingeGroup":"pack"}}"#)
        let wrong = stream(#"{"url":"https://cdn.invalid/other","name":"Show 4K","behaviorHints":{"bingeGroup":"other"}}"#)
        let unknown = stream(#"{"url":"https://cdn.invalid/unknown","name":"Show","behaviorHints":{"bingeGroup":"pack"}}"#)
        let raw = stream(#"{"infoHash":"\#(String(repeating: "c3", count: 20))","fileIdx":5,"name":"[RD+] Show 1080p","behaviorHints":{"bingeGroup":"pack"}}"#)
        expect(StreamRanking.isPeerToPeer(raw), "a cache marker alone never proves a hash resolved")
        for addonOrder in [true, false] {
            SourcePreferences.stub = StubPrefs()
            SourcePreferences.stub.useAddonOrder = addonOrder
            func strict(_ groups: [CoreStreamSourceGroup]) -> [CoreStream] {
                StreamRanking.rankedCandidates(groups, continuity: nil, pin: ResolvedPin(addon: "B"),
                    sticky: preferred, preserveChosenRelease: true, desiredAudioLanguage: "en",
                    qualityFloor: 1080, keepInstantSource: true, strictEpisode: true,
                    providerPenalty: { $0 == "A" })
            }
            let rivals = [group("B", [best]), group("A", [wrong, smaller])]
            expect(strict(rivals).isEmpty, "absent supplier/release or lower label leaves a manual choice")
            let good = [group("a", [smaller, best, alternate, wrong, unknown])]
            let candidates = strict(good)
            expect(Set(candidates.map(\.id)) == Set([best.id, alternate.id, unknown.id]),
                   "only the chosen release at or above the floor or unlabelled remains")
            let held = StreamRanking.episodeAlternatives(good, ranked: candidates, selected: best, chosenAddon: "A")
            expect(Set(held.flatMap(\.streams).map(\.id)) == Set([alternate.id, unknown.id]),
                   "the first frame can retry an eligible direct link before live rows arrive")
            let directOnly = StreamRanking.automaticEpisodeGroups([group("A", [raw, smaller, best])],
                sticky: preferred, qualityFloor: 1080, keepInstantSource: true, allowDebridResolution: false)
            expect(directOnly.flatMap(\.streams) == [best], "synchronous failover cannot open a raw hash")
        }
        SourcePreferences.stub = StubPrefs()
    }

    /// Generic ranking orders candidates for callers that do not request episode admission.
    /// Only the resolver can tell whether the debrid service supplied a playable URL.
    private static func instantEpisodeNeverBingesOntoP2P() {
        let debridHash = String(repeating: "d4", count: 20)
        let rawHash = String(repeating: "c3", count: 20)
        let debrid720 = stream(#"{"url":"https://debrid.invalid/b-720.mkv","infoHash":"\#(debridHash)","name":"[RD+] Show S01E05 720p WEB"}"#)
        let raw1080 = stream(#"{"infoHash":"\#(rawHash)","fileIdx":4,"name":"Show S01E05 1080p WEB"}"#)
        let raw720 = stream(#"{"infoHash":"\#(String(repeating: "e5", count: 20))","fileIdx":4,"name":"Show S01E05 720p WEB"}"#)
        let usenet720 = stream(#"{"url":"https://nzb.invalid/get/5","name":"Usenet Show S01E05 720p WEB"}"#)
        let direct480 = stream(#"{"url":"https://cdn.invalid/s01e05-480.mkv","name":"Show S01E05 480p WEB"}"#)
        expect(StreamRanking.isPeerToPeer(raw1080) && !StreamRanking.isPeerToPeer(debrid720)
               && !StreamRanking.isPeerToPeer(usenet720) && !StreamRanking.isPeerToPeer(direct480),
               "source class: only a raw torrent is peer to peer; debrid, usenet and direct HTTP are not")
        expect(!StreamRanking.isPeerToPeer(raw1080, debridCachedHashes: [rawHash]),
               "source class: a raw torrent the viewer's debrid service holds cached is not peer to peer")
        func rank(_ groups: [CoreStreamSourceGroup], chosen: String?, keep: Bool,
                  cached: Set<String> = []) -> [CoreStream] {
            StreamRanking.rankedCandidates(groups, continuity: "show 1080p web",
                sticky: (addon: chosen, bingeGroup: nil), stickyAuthoritative: false, preserveChosenRelease: true,
                qualityFloor: 1080, keepInstantSource: keep, debridCachedHashes: cached)
        }
        func pick(_ groups: [CoreStreamSourceGroup], chosen: String?, keep: Bool,
                  cached: Set<String> = []) -> CoreStream? {
            StreamRanking.best(groups, continuity: "show 1080p web", sticky: (addon: chosen, bingeGroup: nil),
                stickyAuthoritative: false, preserveChosenRelease: true, qualityFloor: 1080,
                keepInstantSource: keep, debridCachedHashes: cached)
        }
        for addonOrder in [false, true] {
            SourcePreferences.stub = StubPrefs()
            SourcePreferences.stub.useAddonOrder = addonOrder
            for incident in [[group("B", [debrid720]), group("C", [raw1080])], [group("C", [raw1080]), group("B", [debrid720])]] {
                expect(rank(incident, chosen: "A", keep: true).first?.id == debrid720.id,
                       "incident shape: chosen add-on absent, watched debrid, the debrid 720p row wins over a raw 1080p torrent, addonOrder=\(addonOrder)")
                expect(pick(incident, chosen: "A", keep: true)?.id == debrid720.id,
                       "incident shape: the advance picks the same debrid row, addonOrder=\(addonOrder)")
                expect(rank(incident, chosen: "C", keep: true).first?.id == debrid720.id,
                       "source class beats the chosen add-on: its raw torrent yields to another add-on's debrid row, addonOrder=\(addonOrder)")
                expect(rank(incident, chosen: "C", keep: false).first?.id == raw1080.id,
                       "watched P2P (or no class): the chosen add-on's raw torrent still leads, addonOrder=\(addonOrder)")
                expect(rank(incident, chosen: "C", keep: true).last?.id == raw1080.id,
                       "the raw torrent stays reachable for the failure ladder, addonOrder=\(addonOrder)")
                let pinned = StreamRanking.rankedCandidates(incident, continuity: nil, pin: ResolvedPin(addon: "C"),
                    sticky: (addon: Optional("C"), bingeGroup: nil), stickyAuthoritative: false,
                    preserveChosenRelease: true, qualityFloor: 1080, keepInstantSource: true)
                expect(pinned.first?.id == debrid720.id,
                       "a pinned add-on's raw torrent still yields to a non-P2P row after a non-P2P episode, addonOrder=\(addonOrder)")
            }
            let torrentsOnly = [group("C", [raw1080]), group("D", [raw720])]
            expect(rank(torrentsOnly, chosen: "A", keep: true).count == 2
                   && pick(torrentsOnly, chosen: "A", keep: true).map { $0.isTorrent } == true,
                   "with only torrents available a torrent may still be picked, addonOrder=\(addonOrder)")
            expect(rank([group("C", [raw1080]), group("U", [usenet720])], chosen: "C", keep: true).first?.id == usenet720.id,
                   "usenet counts as non-P2P, addonOrder=\(addonOrder)")
            expect(rank([group("C", [raw1080]), group("H", [direct480])], chosen: "C", keep: true).first?.id == direct480.id,
                   "direct HTTP counts as non-P2P, addonOrder=\(addonOrder)")
            expect(rank([group("C", [raw1080]), group("B", [debrid720])], chosen: "C", keep: true, cached: [rawHash]).first?.id == raw1080.id,
                   "a raw torrent the debrid service holds cached keeps the chosen add-on in front, addonOrder=\(addonOrder)")
        }
        SourcePreferences.stub = StubPrefs()
    }
}

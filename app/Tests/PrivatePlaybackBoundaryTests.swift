import Foundation

// The runner inserts the actual player write sites. The holder always supplies valid metadata,
// matching callback owners and settled positions, even though private presentations omit title IDs.
private typealias PlayerLoadToken = Int
private struct Meta {
    let type = "series", videoId = "episode", libraryId = "series", usesSeriesLifecycle = true
    let season = 1, episode = 2, name = "Fixture", poster: String? = nil
}
private struct Stream {
    var mediaServerResumeID: UUID?
    let isUsenet = true, usenetURLs = ["https://video.example/item"], fileIdx = 1, infoHash: String? = nil
}
private struct Reference {
    let service = (rawValue: "service", known: true)
    var installedServiceID: UUID?, infoHash: String?, fileId: Int?, torrentId: Int?, fileIdx: Int?
}
private struct InstalledDebridAccess {
    static let shared = Self()
    func playbackSlot(for id: UUID?) -> Int? { nil }
}
private struct ProfileStore { static let shared = Self(); let activeID = UUID() }
private struct LastStreamStore {
    struct Entry {
        let videoId: String, url: String, title: String, season: Int, episode: Int, name: String
        let poster: String?, type: String, qualityText: String?, bingeGroup: String?, torrent: Bool
        let savedAt: Date, headers: [String: String]?, debridService: String?, debridOrigin: Int?
        let infoHash: String?, debridFileId: Int?, debridTorrentId: Int?, fileIdx: Int?, linkSavedAt: Date?
    }
    @MainActor static func recordPresented(libraryId: String, entry: Entry, profileID: UUID, source: Stream?,
                                           installation: String?, resuming: Bool, groups: @autoclosure () -> [Int]) {
        writes.append("last source")
    }
}
@MainActor private struct UsenetReleaseMemory {
    static let shared = Self()
    let releaseOutcomes = false
    func recordFirstFrame(playbackURL: String, nzbURLs: [String], fileIdx: Int?) { writes.append("release") }
    func recordPlayed(nzbURLs: [String], postHash: String?) { writes.append("release") }
}
@MainActor private struct PlaybackTitleQueue {
    static let shared = Self()
    func acceptStarted(_ token: Int?, meta: Meta) -> Bool { writes.append("queue"); return true }
}
@MainActor private struct ScrobbleCoordinator {
    static let shared = Self()
    func playbackStarted(_ m: Meta, position: Double, duration: Double, sessionToken: UUID) {
        writes.append("scrobble")
    }
}
private final class Cover {
    private(set) var revealedMedia: Int?
    func acceptStart(callbackOwner: Int, activeOwner: Int?, mountGeneration: Int, media: Int,
                     accepted: Bool, contextCurrent: Bool) -> Bool {
        guard callbackOwner == activeOwner, accepted, contextCurrent else { return false }
        revealedMedia = media
        return true
    }
    func reset() {}
}
private enum PlaybackProblemViewer {
    static func inPlayer(_ player: Player?) -> Bool { player != nil }
}
private final class AdvisorySpy {
    private(set) var starts = 0
    func start(_ meta: Meta?, target: Target) { starts += 1 }
}
private struct Target { func stillOwnsCurrentContext(core: Core) -> Bool { true } }
private class Player { var activeLoadToken: Int? = 1 }
private final class AVPlayerEngineController: Player {
    let currentItemGeneration = 1
    let playbackStartEvidence = (renderedVideoFrame: true, known: true)
}
private final class Coordinator { var player: Player? = AVPlayerEngineController() }
private struct Accepted {
    func isAccepted(owner: Int?) -> Bool { true }
    func observedDuration(owner: Int?, mountGeneration: Int) -> Double? { 2000 }
    func permitsHistory(at: Double, duration: Double, pending: Bool) -> Bool { true }
    var permitsExitProgressFlush: Bool { true }
}
private enum ShortTitlePlaybackPolicy {
    static func allowsAutomaticHistory(durationSeconds: Double?, expectedRuntimeSeconds: Double?, isOnlineTitle: Bool) -> Bool { true }
}
private enum EpisodePlaybackIdentity {
    // ENGINE WRITES
}
private enum BingeAudioContinuityPolicy { static func canonical(_ s: String) -> String? { s } }
private enum VXProbeRedaction { static func identityToken(_ s: String) -> String { s } }
private enum DiagnosticsLog { static func log(_ topic: String, _ message: String) {} }

@MainActor private enum SeriesSourceSticky {
    struct Snapshot: Equatable { var addon: String?, bingeGroup: String?, audioLanguage: String? }
    static func currentSnapshot(for key: String) -> Snapshot { .init() }
    static func recordAudio(seriesKey: String, language: String) { writes.append("audio") }
}
@MainActor private var writes = [String]()
@MainActor private final class Core {
    func reportProgress(timeSeconds: Double, durationSeconds: Double, target: Target) { writes.append("engine") }
    func syncLibraryNow() { writes.append("sync") }
    func saveProgress(for: Meta, positionSeconds: Double, durationSeconds: Double, target: Target, edition: Int) async {
        writes.append("account")
    }
}
@MainActor private enum ServerEditionPlayback {
    static let shared = ServerEditionPlaybackPort()
    @MainActor struct ServerEditionPlaybackPort {
        func progress(_ stream: Stream?, route: URL, meta: Meta, target: Target, position: Double, duration: Double) -> Int {
            writes.append("edition")
            return 0
        }
    }
}

@MainActor private final class PlaybackDepth {
    private var playerActiveDepth = 0, playerActive = false, playerProgressFlushPending = false
    private struct Snapshot {
        func withLock(_ work: (inout Bool) -> Void) { var value = false; work(&value) }
    }
    private let playerActiveSnapshotState = Snapshot()
    func flushNativeProgress() { writes.append("exit flush") }
    // PLAYER DEPTH
    func active(_ value: Bool, privateSession isPrivate: Bool) {
        applyPlayerActiveOnOwner(value, flushProgressOnExit: !isPrivate)
    }
    func exercise() -> Bool {
        active(true, privateSession: true)
        active(false, privateSession: true)
        let isolated = writes.isEmpty
        writes = []
        active(true, privateSession: false)
        active(true, privateSession: true)
        active(false, privateSession: false)
        active(false, privateSession: true)
        active(true, privateSession: false)
        active(false, privateSession: false)
        return isolated && writes == ["exit flush", "exit flush"] && !playerActive
    }
}

@MainActor private class State {
    let privatePlayback: Bool?
    init(_ isPrivate: Bool) { privatePlayback = isPrivate ? true : nil }
    var curMeta: Meta? = Meta(), meta: Meta? = Meta()
    enum PendingSelection { case label }
    var pendingSubtitleReapply: PendingSelection?
    var appliedAutoTracks = false, hasStartedPlaying = true
    var episodeStart = EpisodeStartPosition()
    func autoSelectTracks(applyAutomaticSelections: Bool) { writes.append("selection") }
    let core = Core(), account = Core(), coordinator = Coordinator(), playbackMutationTarget = Target()
    var duration = 2000.0, currentTime = 20.0
    var isTrailer = false, isLive = false, isCurrentLiveStream = false, isEpisodePlaybackContext = true
    var downloadedPlayback: Int?, curURL: URL?, curSourceStream: Stream?, suppressedResumeFloor: Double?
    var url = URL(string: "https://video.example/movie.mp4")!
    var completionEvidence = Accepted(), assetSanityAttempt = Accepted(), skipTimeline = Accepted(), terminalRewindGate = Accepted()
    var skipTimingPending = false, hasUncommittedIssuedMedia = false, persistenceBlockedForExit = false
    var leftPlayback = false, playbackExited = false, isAetherEngineActive = false
    var exitAcceptedLoadToken: Int?, exitAcceptedHistoryDuration: Double?, pendingAetherSeekProgressOwner: Int?
    var completedEpisodeLoad: PlayerLoadToken?, markedWatched = false
    var lastReported = 0.0, enginePlayerVideoId: String? = "episode"
    let playbackSessionID = UUID(), playbackQueueToken: Int? = 1
    let firstFrameCover = Cover(), localTrickplayCaptureBreaker = Cover(), firstFrameCoverMedia = 1
    enum Phase { case active, background }
    var watchPartyScenePhase = Phase.active, castOwnsPlayback = false
    let advisories = AdvisorySpy()
    var pendingAdvance: Int?, assetSanityDeferredStartToken: Int? = 1, assetSanityStartEffectsToken: Int?
    var historyStartEffectsToken: Int?, curDebridRef: Reference?
    var effectivelyLive = false, curIsTorrent = false, curTitle = "Fixture"
    var curHint: String?, recordQualityText: String?, curBingeState: String?, recordBingeGroup: String?, curBinge: String?
    let mountedInstallation: String? = nil, mountedSourceEvidence: [Int] = []
    let currentPlaybackIsResume = false
    var currentStream: Stream? { curSourceStream }
    var curHeaders: [String: String]?
    func audioAllowsEffects(_ load: Int) -> Bool { true }
    func onPlaybackIdentityCommitted(_ meta: Meta) { writes.append("identity") }
    var onSeriesMixStarted: (@MainActor (Meta) -> Void)? = { _ in writes.append("mix") }
    func attachDownloadSubtitle(load: Int) {}
    func restoreSeasonSubtitle(explicit: Bool = false) -> Bool { false }
    func applyTrackerResume(owner: Int, duration: Double) { writes.append("tracker") }
    func rememberAcceptedSeriesChoice() { writes.append("choice") }
    func rememberMissingOrigin(_ load: PlayerLoadToken) {}
    func publishAcceptedDurationSideEffectsIfNeeded(loadToken: Int, durationSeconds: Double) { writes.append("duration") }
    var observedAudioLanguage: String?, incomingEpisodeChoice: SeriesSourceSticky.Snapshot?
    var copyAudio: (videoID: String?, language: String)?
    func holdsSeekProgress(_ owner: Int?) -> Bool { false }
    func admittedProgressPosition(_ requested: Double, owner: Int?) -> Double? { requested }
    func assetSanityExpectedRuntimeSeconds(for meta: Meta? = nil) -> Double? { duration }
    func onProgress(_ position: Double, _ seconds: Double, _ target: Target) { writes.append("progress") }
    func onSeek(_ position: Double, _ seconds: Double, _ target: Target) { writes.append("seek") }
    func invalidatePreparedEpisode(reason: String) { writes.append("prepared") }
    func invalidateNextEpisodePreparation(reason: String) { writes.append("prepared") }
    func restartEpisodeResolutionForAudioChoice(_ choice: SeriesSourceSticky.Snapshot) { writes.append("next") }
}

@MainActor private final class Touch: State {
    func issueSeek(to: Double, reason: String) {}
    func viewerPlay() {}
    func scheduleHide() {}
    // TOUCH METHODS
    func exercise() {
        curURL = url
        curSourceStream = Stream()
        publishAssetSanityStartEffectsIfNeeded(loadToken: 1, position: 250)
        reportProgress(300)
        reportSeek(333)
        restartFromBeginning()
        saveAccountProgress(444)
        rememberSeriesAudio("en", explicit: true)
        coordinator.player = Player() // a replacement decoder acquires the same private launch
        coordinator.player?.activeLoadToken = 2
        assetSanityDeferredStartToken = 2
        publishAssetSanityStartEffectsIfNeeded(loadToken: 2, position: 450)
        recordLastStream(loadToken: 2)
        reportProgress(500, castDurationSeconds: 2000)
        rememberSeriesAudio("fr", explicit: false)
        curMeta = nil
        enginePlayerVideoId = nil
        isEpisodePlaybackContext = false
        let before = writes
        reportProgress(600)
        reportSeek(700)
        precondition(writes == before, "an untracked play sent progress or a seek to a prior player")
    }
}
@MainActor private final class Television: State {
    // TV METHODS
    func exercise() {
        curURL = url
        curSourceStream = Stream()
        publishAssetSanityStartEffectsIfNeeded(loadToken: 1, position: 250)
        saveProgress(at: 300)
        rememberSeriesAudio("en", explicit: true)
        coordinator.player = Player() // a replacement decoder acquires the same private launch
        coordinator.player?.activeLoadToken = 2
        assetSanityDeferredStartToken = 2
        publishAssetSanityStartEffectsIfNeeded(loadToken: 2, position: 450)
        saveProgress(at: 400)
        coordinator.player?.activeLoadToken = 1
        exitAcceptedLoadToken = 1
        exitAcceptedHistoryDuration = 2000
        flushExitProgress(integrityOwner: 1, assetSanityAccepted: true)
        // A direct launch with no title ID and nil engine binding must not pass nil == nil.
        curMeta = nil
        enginePlayerVideoId = nil
        let before = writes
        flushExitProgress(integrityOwner: 1, assetSanityAccepted: true)
        precondition(writes == before, "an untracked play sent final progress to a prior player")
    }
}

@main private enum Test {
    @MainActor static func main() async {
        var failed = !PlaybackDepth().exercise()
        print(failed ? "FAIL" : "PASS", "private close, overlapping ordinary close, next ordinary close")
        for privacy in [true, false] {
            writes = []
            let touch = Touch(privacy), television = Television(privacy)
            touch.exercise()
            television.exercise()
            let expected = privacy ? 0 : 1
            for player in [touch as State, television as State] {
                precondition(player.episodeStart.resumesOnNext("episode") == !privacy)
            }
            let admitted = touch.advisories.starts == expected && television.advisories.starts == expected
            print(admitted ? "PASS" : "FAIL", "advisory start calls after decoder replacement", expected)
            if !admitted { failed = true }
            for _ in 0..<100 { await Task.yield() }
            let passed = privacy ? writes.isEmpty
                : Set(writes) == ["edition", "account", "engine", "sync", "audio", "progress", "seek", "identity",
                                  "tracker", "queue", "last source", "release", "choice", "scrobble", "duration"]
            print(passed ? "PASS" : "FAIL", privacy ? "private callbacks" : "normal next session", writes.sorted())
            if !passed { failed = true }
        }
        for mode in ["live", "trailer", "background", "stale"] {
            let touch = Touch(false), television = Television(false)
            for player in [touch as State, television as State] {
                switch mode {
                case "live": player.isCurrentLiveStream = true; player.effectivelyLive = true
                case "trailer": player.isTrailer = true
                case "background": player.watchPartyScenePhase = .background
                default: player.leftPlayback = true; player.playbackExited = true
                }
            }
            touch.exercise()
            television.exercise()
            let quiet = touch.advisories.starts == 0 && television.advisories.starts == 0
            print(quiet ? "PASS" : "FAIL", mode, "skips advisory lookup")
            if !quiet { failed = true }
        }
        if failed { exit(1) }
    }
}

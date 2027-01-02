import Foundation

// The functions under test come from both players. Only the engine, the add-on's answer and the copies are made up.
struct PlayerLoadToken: Equatable { let id = UUID() }
@MainActor enum DiagnosticsLog { static func log(_ c: String, _ m: String) {} }
enum BadSourceAutoRetrySetting { @MainActor static var on = true; @MainActor static func isEnabled() -> Bool { on } }
enum DVPlaybackPolicy { static func isSourceCapabilityMismatch(_ m: String) -> Bool { false } }
enum MediaServerResolve { static func playbackFailure(selected: URL?, active: URL?) -> String? { selected == nil ? nil : "This server file didn't load." } }
enum WatchedRelease {
    struct Panel {}
    static func admitsDirectURL(_ url: URL) -> Bool { url.query == nil }
}
struct CoreStreamSourceGroup: Equatable {
    var streams: [CoreStream]
    var id: String
    init(streams: [String], id: String) {
        self.streams = streams.map { CoreStream(url: $0) }; self.id = id
    }
}
struct CoreStream: Equatable { var url: String?; var mediaServerPlaybackURL: URL? = nil }
struct PlaybackMeta: Equatable {
    var usesSeriesLifecycle = true
    var videoId = "running", season: Int? = 1, episode: Int? = 1
}
final class Core {
    var film: [CoreStreamSourceGroup] = []
    func streamGroups(forStreamId: String) -> [CoreStreamSourceGroup] { film }
}
struct NextVideo {
    var refused = Set<URL>()
    func rejectedSources(episode: String?) -> Set<URL> { refused }
}
@MainActor struct EpisodeSourceOwner {
    var isCurrent: Bool { true }; var installed: [(base: String, name: String)] { [] }
    init(core: Core, legacySources: [Int], legacyIsCurrent: () -> Bool) {}
}
extension AppleDirectSourceRefresh {
    struct Replacement { let stream: CoreStream; let url: URL; let base = ""; func bindEpisode(_ core: Core, to meta: PlaybackMeta) -> String? { nil } }
    struct MountedSource { let episode: Int, source: Int; let stream: CoreStream; let url: URL }
    @MainActor func resolve(owner: EpisodeSourceOwner, pin: Int?, excluding: Set<URL>) async -> Replacement? { await answer() }
    func episodeEvidence(for: CoreStream, url: URL, base: String, installed: [(base: String, name: String)]) -> WatchedRelease.Panel? { nil }
}
struct Audio { func renewed(from: CoreStream, at: URL, to: CoreStream, url: URL, evidence: WatchedRelease.Panel?) -> Audio { self } }
struct Receipt { var directNext: Int? }
struct Pending { var issued = false; var debridRef: Ref?; var selectionReceipt: Receipt?; var url: URL?; var meta = Meta(); struct Meta { var videoId = "" } }
struct Ref { var nativeUsenetLease: Lease? }; struct Lease { var isClosed = false }
struct Target: Equatable { @MainActor func stillOwnsCurrentContext(core: Core) -> Bool { true } }
final class Clock { var isPaused = false; func setPaused(_ paused: Bool, now: TimeInterval) { isPaused = paused } }
/// The height that the name of a row carries.
enum StreamRanking { static func signature(_ row: CoreStream) -> String { row.url ?? "" }
    static func knownResolution(_ name: String) -> Int? { [2160, 1080, 720, 480].first { name.contains("\($0)p") } } }
struct Starts { func restore(_ id: String, resume: Bool) {} }; struct Join { func withdraw() -> Bool { true } }
struct Sanity { var owner: PlayerLoadToken?, rejected: PlayerLoadToken?; func isRejected(owner: PlayerLoadToken) -> Bool { rejected == owner } }
typealias CoreBridge = Core
typealias PlaybackMutationTarget = Target
@MainActor protocol PlayerEngine: AnyObject {
    var activeLoadToken: PlayerLoadToken? { get }
    func setAudioDelay(_ seconds: Double)
}
@MainActor class Engine: PlayerEngine {
    var activeLoadToken: PlayerLoadToken?, stopped = false, audioDelay = 0.0
    func pause() { stopped = true }
    var sought: [Double] = []
    var diagnosticLane: String { "libmpv" }
    func seekForResume(to target: Double) { sought.append(target) }
    func seek(to target: Double) { sought.append(target) }
    func ownsEditionResumeOrigin(seconds: Double) -> Bool { false }
    func setAudioDelay(_ seconds: Double) { audioDelay = seconds }
}
@MainActor final class MPVMetalViewController: Engine {
    func audioDelayReading(for load: PlayerLoadToken) -> (entry: Int64, track: Int, seconds: Double)? {
        activeLoadToken == load ? (1, 1, audioDelay) : nil
    }
    var parked: PlayerLoadToken?, requestedPauseIntent: Bool? = false
    func seekForTrailerResume(to target: Double) { fatalError("unexpected trailer") }
    func durationForPausedRecovery(owner: PlayerLoadToken) -> Double? { nil }
    func seekForPausedRecovery(to target: Double, owner: PlayerLoadToken) -> Bool { false }
    func parkAfterTerminalFailure(owner: PlayerLoadToken) { stopped = true; parked = owner }
    func parkAfterExhaustedSeekEOF(_ exhaustion: SeekEOFRecoveryExhaustion) { stopped = true; parked = activeLoadToken }
}
// The TV ladder uses a direct libmpv link. Other resume lanes must stay idle.
@MainActor final class AVPlayerEngineController: Engine {
    var remuxStartupSignal: (pendingOrMounted: Bool, id: Int) { (false, 0) }
    var achievedRemuxTimelineOriginSeconds: Double? { nil }
}
struct ResumeAttempt {
    var targetSeconds: Double?
    mutating func invalidate() { targetSeconds = nil }
    func begin(owner: PlayerLoadToken?) {}
}
enum TVLocalNNTPShortResumePolicy {
    static func admits(target: Double, duration: Double, ownedTarget: Double?, ownerMatches: Bool) -> Bool { false }
}
enum RemuxResumePolicy {
    enum Action { case satisfied, hidePreroll, unreachable }
    static func preStartSeek(target: Double, origin: Double) -> Action { fatalError("unexpected remux") }
}
enum DeferredResumeSeekReconciliationPolicy {
    static func floorAfterAutomaticResume(currentFloor: Double?, abandonment: Int?, currentOwner: PlayerLoadToken?,
        proposedFloor: Double?, retirement: Int?, currentMedia: Int?) -> Double? { fatalError("unexpected remux") }
}
@MainActor struct Coordinator { var player: Engine? = MPVMetalViewController() }
struct SeekEOFRecoveryExhaustion { var target = 1200.0, duration = 2400.0 }
enum TerminalAction { case handleCommitted, ignored }; enum TerminalKind { case error }
enum EpisodicAssetSanityPolicy { static func decodedFloor(width: Int, height: Int) -> Int? { height > 0 ? height : nil } }
@MainActor func withAnimation(_ body: () -> Void) { body() }

@MainActor class PlayerBase {
    let audioDelay = PlayerAudioDelaySession()
    var openedWith: [Double?] = []
    // The world: which addresses still deliver, what the add-on answers, which copies are in the list.
    var alive: Set<String> = [], answers: [String?] = [], copies: [String] = [], looser: [String] = [], looked = 0, asked = 0, opened: [String] = [], openedAt: [Double] = [], ended: String?
    var aether = false
    let core = Core(), playbackMutationTarget = Target(), playbackDeadlineClock = Clock()
    var coordinator = Coordinator(), mayRefreshMountedSource = true, hasLookup = true
    var curMeta: PlaybackMeta? = PlaybackMeta(), curURL: URL?, url = URL(string: "https://a.example.org/none")!, curSourceStream: CoreStream?
    var directSourceRefresh = AppleDirectSourceRefresh.Budget(), firstFrameRenderedAt: TimeInterval?
    var episodeSwitchGeneration = 0, sourceSwitchGeneration = 0, resumeRetryGeneration = 0, sourcePin: Int?, mountedInstallation: String?
    var resumeSeconds: Double?, resumeIsMidPlayRecovery = false, midPlayFailureResume: Double?, currentTime = 0.0
    var videoWidth = 0, videoHeight = 0, deadLinkSearch: AppleDirectSourceRefresh.Search?, watchedFile: (row: CoreStream, height: Int, lines: Int, measured: CoreStream?)?
    /// What the chooser was given to measure a copy by, and the language each copy was asked to go on in.
    var measured: [String] = [], heard: [Int?] = []
    var inFlightSeekTarget: Double?, sourceResolutionTask: Task<Void, Never>?, recoveryDeadline: Task<Void, Never>?, trailerStopsEarly = false
    var isPaused = false, scrubbing = false, switchingEpisode = false, lastSaved = 0.0, lastReported = 0.0, suppressedResumeFloor: Double?
    var failedResumeSeekRetry: (PlayerLoadToken, Double)?, abandonedResumeRecovery: Int?
    var pendingAudioReapply: Int?, pendingSubtitleReapply: Int?, userPickedSubtitle = false
    var loadTimeout: Task<Void, Never>?, avStartWatchdog: Task<Void, Never>?, avPostReplacementFirstFrameDeadline: Task<Void, Never>?
    var autoRetryTask: Task<Void, Never>?, directAVNoFrameRecovery: Int?
    var hasStartedPlaying = false, buffering = false, reconnecting = false, loadFailed = false, loadErrorMsg = "", reconnectMsg = ""
    var refreshedMount: (source: AppleDirectSourceRefresh.MountedSource, panel: WatchedRelease.Panel, owner: EpisodeSourceOwner)?, committedEpisodeAudio: Audio?
    var enginePlayerVideoId: String?, subtitleLoadingURL: URL?, exhaustedURLs: Set<URL> = []
    var appliedResume = false, appliedVolume = false, pendingLibmpvResumeSeek: Double?, appliedAutoTracks = false, appliedSize = false
    var bufferedTime = 0.0, bufferGraceUsed = 0, maxBufferGraceExtensions = 2, lastBufferedAtWatchdog = -1.0, isSeekable = true
    var midPlayRecoveryCount = 0, midPlayFailureOwner: PlayerLoadToken?, autoRetryCount = 0, sourceHops = 0
    let maxMidPlayRecoveries = 3, maxAutoRetries = 2, maxSourceHops = 4, autoRetryBackoff = 0.005
    var pendingAdvance: Pending?, currentPickWasExplicit = false, currentPlaybackIsResume = false
    var downloadedPlayback: Int?, awaitedFreshSources = true
    var origin = "addon", arriving: [CoreStreamSourceGroup] = []
    var hideSourcesOnce = false
    var currentSourceGroups: [CoreStreamSourceGroup] {
        if hideSourcesOnce { hideSourcesOnce = false; return [] }
        return [.init(streams: copies + looser, id: origin)] + arriving
    }
    var afterRanking: (() -> Void)?, rankingDelay = 5
    var nextVideo = NextVideo(), privatePlayback: Int?
    var isEpisodePlaybackContext: Bool { curMeta?.usesSeriesLifecycle == true }
    func permitsCopy(_ row: CoreStream, refused: Set<URL>) -> Bool {
        row.url.flatMap { URL(string: $0) }.map { !refused.contains($0) } == true
    }
    var leftPlayback = false, playbackExited = false, isTrailer = false, curIsTorrent = false, isLive = false, curDebridRef: Ref?
    var isTorrentPlayback: Bool { false }; var isCurrentLiveStream: Bool { isLive }; var recordMeta: PlaybackMeta? { curMeta }
    // What an episode pick, a clip in place of the film and a jump change.
    var hasUncommittedIssuedMedia = false, showOptions = false, panel: Int?
    var committedLoadToken: PlayerLoadToken? { coordinator.player?.activeLoadToken }
    var nextSourceJoin: Join?, failedEpisodeResolutionTarget: String?, failedEpisodeResolutionID: String?, incomingEpisodeChoice: Int?, episodeViewerRetry: Int?
    var endedEpisodeLoad: PlayerLoadToken?
    var episodeStart = Starts(), completedEpisodeLoad: PlayerLoadToken?, episodeResolveGeneration: Int?, currentSkip: Range<Double>?, duration = 2400.0
    var assetSanityAttempt = Sanity(), assetSanityRequestedResume = 0.0, assetSanityDeferredStartToken: PlayerLoadToken?
    var canReplaceRejectedAsset: Bool { copies.contains { !exhaustedURLs.contains(URL(string: $0)!) && $0 != curURL?.absoluteString } }
    func clearPendingManualEpisodeNavigation(reason: String) {}; func invalidateEpisodeResolution() {}; func invalidateLocalTrickplayCapture() {}
    func cancelAssetSanityObservationDeadline() {}
    // An account that still looks the start up, and a saved spot that this file could not reach.
    var abandonedAt: Double?, inFlightSeekIssuedAt = 0.0
    var initialResumeLookup: (id: UUID, step: Double, route: URL?, interruptedAt: Double?)?
    var playbackSessionID = UUID(), appliedInitialResume = false
    let isAetherEngineActive = false
    var postFrameResumeSeekWatchdogOwner: PlayerLoadToken?, postFrameResumeSeekWatchdogTarget: Double?
    var deferredResumeAttempt = ResumeAttempt(), pendingMPVPreview = ResumeAttempt()
    var holdOpening = false
    var sought: [Double] { coordinator.player?.sought ?? [] }
    var startedTimeout = 0, recoveryPauseTarget = 0.0, recoveryPauseIntent = false
    var recoveryPauseOwner: PlayerLoadToken?, localNNTPShortResume: (owner: PlayerLoadToken, target: Double)?
    var retiredResumePersistenceFloor: Int?, permitsDecoderResumeSeek = true
    func issueSeek(to target: Double, reason: String) { coordinator.player?.seek(to: target) }
    func armPostFrameResumeSeekWatchdog(target: Double, owner: PlayerLoadToken) {}
    func armPostFrameResumeSeekWatchdog(target: Double) {}
    var libmpvResumeWatchdog: Task<Void, Never>?
    var checkedSpeaker = false
    func refreshOutputDelay() { checkedSpeaker = pendingAdvance == nil && !switchingEpisode }
    var earlySeekOwner: PlayerLoadToken?
    var coldCopyTarget: Double?
    func untriedResume(on link: URL) -> Double? { link == curURL ? nil : coldCopyTarget }
    var resumeTimers = 0
    func startLibmpvResumeWatchdog(target: Double) { resumeTimers += 1 }
    func resumeMediaIdentity(for owner: PlayerLoadToken?) -> Int? { nil }
    func confirmedRawPosition(owner: PlayerLoadToken) -> Double { currentTime }
    func reconcileUnavailableResume(target: Double, actualPosition: Double, owner: PlayerLoadToken) { fatalError("unexpected unavailable resume") }
    func showEngineNote(_ message: String) {}
    func maybeRouteToDefaultExternalPlayer() {}
    func retireAbandonedResumeForUserSeek() { abandonedAt = nil }
    /// A picked source or a live channel whose openings hang, `hangs` times.
    var hangs = 0
    let decodedQualityGateApplies = true, effectivelyLive = false, isCurrentLiveStreamNow = false

    func mountedSourceRequest() -> (installation: String, request: AppleDirectSourceRefresh)? {
        guard hasLookup, BadSourceAutoRetrySetting.isEnabled() else { return nil }
        return ("addon", AppleDirectSourceRefresh { @MainActor [self] in
            asked += 1
            let next = asked <= answers.count ? answers[asked - 1] : nil
            // The same address again is no fresh link. The real request leaves it out.
            guard let next, next != curURL?.absoluteString else { return nil }
            return .init(stream: .init(url: next), url: URL(string: next)!)
        })
    }
    func recoveryResumeTarget(confirmedPositionOverride: Double? = nil) -> Double { abandonedAt ?? confirmedPositionOverride ?? (hasStartedPlaying ? currentTime : resumeSeconds ?? 0) }
    func retryResumeTarget(confirmedPositionOverride: Double? = nil) -> Double { abandonedAt ?? confirmedPositionOverride ?? (hasStartedPlaying ? currentTime : midPlayFailureResume ?? 0) }
    /// The tracks go away together with the file.
    func captureSelectedAudioChoice() -> Int? { pendingAudioReapply ?? (hasStartedPlaying ? 7 : nil) }; func captureSubtitleChoice() -> Int? { nil }
    func terminalAction(for: PlayerLoadToken, kind: TerminalKind) -> TerminalAction { .handleCommitted }; func finishUnplayableTrailer() {}
    func clearPostFrameResumeSeekWatchdog() {}; func cancelPostFrameResumeSeekWatchdog() {}; func stopTrailerResume(target: Double, owner: PlayerLoadToken) {}
    func armLocalNNTPShortResume(target: Double) {}; func nudgeResume(to: Double, allowShortResume: Bool) {}
    func queueIncomingTransportIntent(paused: Bool) {}; func invalidateSubtitlePresentationForReplacement() {}; func startLoadTimeout() { startedTimeout += 1 }
    func hydratePendingEpisodeAfterFailure(terminal: Bool) {}; func startDeferredEpisodeSourceHydration(for: String?) {}; func srcProbe(_ s: String) {}
    func recoverTrailer(at: Double) {}; func warmUpTorrent() {}; func scheduleLiveStreamReconnect(reason: String) {}
    func recoverCurrentNativeDebridLink(reason: String) -> Bool { false }; func safeFailureClass(_ s: String) -> String { s }
    func presentTerminalLoadFailure() { loadFailed = true; ended = loadErrorMsg }
    var noAetherInputAtDeadline = false
    func demoteAetherToMPV(reason: String) -> Bool {
        guard aether else { return false }
        aether = false; _ = open(curURL!); return true
    }
    func loadIntoPlayer(_ u: URL, headers: Int?, live: Bool, resumeOrigin: Double, preservingAbandonedResume: Bool, recoveryOwner: PlayerLoadToken?,
                        audioRecoveryOwner: PlayerLoadToken?) -> PlayerLoadToken? { openedAt.append(resumeOrigin); return open(u) }
    func loadRetryIntoPlayer(_ u: URL, headers: Int?, live: Bool, resumeTarget: Double, recoveryOwner: PlayerLoadToken?,
                             audioRecoveryOwner: PlayerLoadToken?) -> PlayerLoadToken? { openedAt.append(resumeTarget); return open(u) }
    /// Every opening gets its own token and reports back a moment later, as the engines do.
    func open(_ u: URL) -> PlayerLoadToken? {
        (self as? Player)?.bindInitialResume(to: u, live: isLive, continuing: true)
        openedWith.append(audioDelay.opening(-0.2, session: playbackSessionID.uuidString))
        let token = PlayerLoadToken()
        opened.append(u.lastPathComponent); coordinator.player?.activeLoadToken = token
        if holdOpening {
            assetSanityAttempt.owner = token
            assetSanityRequestedResume = openedAt.last ?? 0
            return token
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(3))
            guard coordinator.player?.activeLoadToken == token, !loadFailed else { return }
            if hangs > 0 { hangs -= 1; timeout(); return }
            if alive.contains(u.absoluteString) { firstFrame() } else { fail("HTTP error 404 Not Found") }
        }
        return token
    }
    func timeout() { fatalError("overridden") }; func noteLeft(_ left: CoreStream?) { fatalError("overridden") }
    func rearmAVStallWatchdogItemGenerationIfOwned(by token: PlayerLoadToken) {
        precondition(coordinator.player is MPVMetalViewController && token == coordinator.player?.activeLoadToken)
    }
    func firstFrame() {
        (coordinator.player as? MPVMetalViewController)?.parked = nil; bufferGraceUsed = 0
        hasStartedPlaying = true; directSourceRefresh.started(); deadLinkSearch = nil; pendingAudioReapply = nil; firstFrameRenderedAt = ProcessInfo.processInfo.systemUptime
        autoRetryCount = 0; midPlayFailureResume = nil; reconnecting = false
    }
    /// The chooser has its own tests. Here it only answers a little later, as it does in the app.
    func closestCopy(in groups: [CoreStreamSourceGroup]) async -> (row: CoreStream, base: String)? {
        looked += 1; measured.append((watchedFile?.row.url).flatMap { URL(string: $0)?.lastPathComponent } ?? "-")
        try? await Task.sleep(for: .milliseconds(rankingDelay))
        let change = afterRanking; afterRanking = nil; change?()
        for group in groups where group.id == (curMeta?.episode == nil ? "movie" : "addon") {
            for row in group.streams {
                if let link = row.url, let url = URL(string: link), !exhaustedURLs.contains(url), url != curURL {
                    return (row, group.id)
                }
            }
        }
        return nil
    }
    func hopToNextSource(reason: String, resumeOverride: Double? = nil, allowBeyondFailureBudget: Bool = false, recordFailure: Bool = true,
                         closest: (row: CoreStream, base: String)? = nil) -> Bool {
        guard sourceHops < maxSourceHops, let next = closest?.row.url ?? copies.first(where: { !exhaustedURLs.contains(URL(string: $0)!) && $0 != curURL?.absoluteString }) else { return false }
        let at = recoveryResumeTarget(confirmedPositionOverride: resumeOverride ?? (midPlayFailureResume ?? resumeSeconds))
        if let curURL { exhaustedURLs.insert(curURL) }
        heard.append(captureSelectedAudioChoice()); noteLeft(pendingAdvance == nil ? curSourceStream : nil)
        sourceHops += 1; midPlayRecoveryCount = 0; autoRetryCount = 0; currentPickWasExplicit = false; sourceSwitchGeneration += 1
        curURL = URL(string: next)!; curSourceStream = .init(url: next); hasStartedPlaying = false; firstFrameRenderedAt = nil
        if initialResumeLookup == nil { resumeSeconds = at; midPlayFailureResume = at }
        _ = open(curURL!)
        return true
    }
    func reload() { openedAt.append(midPlayFailureResume ?? resumeSeconds ?? -1); hasStartedPlaying = false; firstFrameRenderedAt = nil; _ = open(curURL!) }
    func fail(_ reason: String) { fatalError("overridden") }
}

@main enum DeadLinkLadderTests {
    @MainActor static var failures = 0, checks = 0
    @MainActor static func check(_ ok: Bool, _ label: String) { checks += 1; if !ok { failures += 1; print("FAIL \(HOST) \(label)") } }
    static let a = "https://a.example.org/A.mkv", fresh = "https://a.example.org/Fresh.mkv", second = "https://a.example.org/Second.mkv"
    static let b = "https://a.example.org/B.mkv", c = "https://a.example.org/C.mkv"

    /// An episode that plays `link` at 600 s, `minutes` after its first picture.
    @MainActor static func playing(_ link: String = a, minutes: Double = 5, answers: [String?] = [], copies: [String] = [], looser: [String] = [], alive: Set<String> = []) -> Player {
        let p = Player()
        p.curURL = URL(string: link)!; p.curSourceStream = .init(url: link); p.coordinator.player?.activeLoadToken = PlayerLoadToken()
        p.videoWidth = 1920; p.videoHeight = 1080
        p.firstFrame(); p.tick(); p.firstFrameRenderedAt = ProcessInfo.processInfo.systemUptime - minutes * 60; p.currentTime = 600
        p.answers = answers; p.copies = copies; p.looser = looser; p.alive = alive
        return p
    }
    @MainActor static func settle(_ p: Player) async {
        var last = -1, quiet = 0
        for _ in 0..<1200 {
            try? await Task.sleep(for: .milliseconds(5))
            let now = p.opened.count &+ p.asked &* 100 &+ p.autoRetryCount &* 10_000
            quiet = now == last && (p.hasStartedPlaying || p.loadFailed) ? quiet + 1 : 0
            last = now
            if quiet > 6 { return }
        }
    }
    @MainActor static func at(_ p: Player) -> Double { p.midPlayFailureResume ?? p.resumeSeconds ?? -1 }

    @MainActor static func main() async {
        let dead = "HTTP error 404 Not Found", refused = "HTTP error 403 Forbidden"
        // A reply can replace a list in place, including while it is being ranked.
        do {
            let p = playing(looser: [a], alive: [b]); p.awaitedFreshSources = false
            p.afterRanking = { p.looser = [b] }
            _ = p.awaitCopy(); await settle(p)
            check(p.opened == ["B.mkv"] && p.looked == 2, "the new singleton is read even at unchanged count")
            let q = playing(looser: [b], alive: [b, c]); q.awaitedFreshSources = false
            q.afterRanking = { q.looser = [c] }
            _ = q.awaitCopy(); await settle(q)
            check(q.opened == ["C.mkv"], "a withdrawn copy never opens")
            let back = playing(looser: [b], alive: [b])
            back.afterRanking = { back.hideSourcesOnce = true }
            _ = back.awaitCopy(remainingPolls: 2); await settle(back)
            check(back.opened == ["B.mkv"] && back.looked == 2, "an identical copy can return after withdrawal during ranking")
            for first in [a, b] {
                let last = playing(looser: [first], alive: [c])
                last.afterRanking = { last.looser = [c] }
                _ = last.awaitCopy(remainingPolls: 1); await settle(last)
                check(last.opened == ["C.mkv"] && last.looked == 2, "the last poll reranks a changed list without sleeping")
            }
            let changing = playing(looser: [b], alive: [b, c])
            changing.afterRanking = {
                changing.looser = [c]
                changing.afterRanking = { changing.looser = [b] }
            }
            _ = changing.awaitCopy(remainingPolls: 0); await settle(changing)
            check(changing.loadFailed && changing.opened.isEmpty && changing.looked == 2, "reranking is bounded even on the last poll")
            let r = playing(looser: [b], alive: [b])
            r.afterRanking = { BadSourceAutoRetrySetting.on = false }
            _ = r.awaitCopy(); await settle(r)
            check(r.opened.isEmpty && r.loadFailed, "retry can be switched off during ranking")
            BadSourceAutoRetrySetting.on = true
            let busy = playing(looser: [b], alive: [b])
            busy.afterRanking = { busy.arriving.append(.init(streams: [c], id: "another")) }
            _ = busy.awaitCopy(); await settle(busy)
            check(busy.opened == ["B.mkv"] && busy.looked == 1, "another add-on cannot invalidate the chosen copy")
            let moved = playing(looser: [b], alive: [b])
            moved.afterRanking = { moved.origin = "other" }
            _ = moved.awaitCopy(); await settle(moved)
            check(moved.opened.isEmpty && moved.loadFailed, "the same URL from another add-on is not the admitted copy")
            let slow = playing(looser: [a], alive: [c])
            slow.rankingDelay = 510
            slow.afterRanking = { slow.rankingDelay = 5; slow.looser = [c] }
            _ = slow.awaitCopy(remainingPolls: 2); await settle(slow)
            check(slow.opened == ["C.mkv"] && slow.looked == 2, "ranking time cannot spend the remaining network wait")
            let film = playing(looser: [a], alive: [b]); film.awaitedFreshSources = false
            film.curMeta = PlaybackMeta(usesSeriesLifecycle: false, season: nil, episode: nil)
            _ = film.awaitCopy()
            try? await Task.sleep(for: .milliseconds(350))
            film.core.film = [.init(streams: [b], id: "movie")]
            await settle(film)
            check(film.opened == ["B.mkv"] && film.looked == 1, "a count on the page behind a film cannot mask its listing")
            let veto = playing(looser: [b], alive: [b])
            veto.afterRanking = { veto.nextVideo.refused.insert(URL(string: b)!) }
            _ = veto.awaitCopy(); await settle(veto)
            check(veto.opened.isEmpty && veto.loadFailed, "a rejected copy never opens")
        }
        for ended in [false, true] {
            let p = playing()
            p.pendingAdvance = Pending()
            p.switchingEpisode = true
            p.completedEpisodeLoad = p.committedLoadToken
            p.endedEpisodeLoad = ended ? p.committedLoadToken : nil
            let before = p.openedAt.count
            check(p.keepMountedEpisode("running") && p.pendingAdvance == nil, "choosing this episode cancels Next")
            check(p.openedAt.count - before == (ended ? 1 : 0), "only a real EOF reloads the file, ended=\(ended)")
        }
        for paused in [true, false] {
            let p = playing()
            p.isPaused = paused
            (p.coordinator.player as? MPVMetalViewController)?.requestedPauseIntent = paused
            p.playbackDeadlineClock.isPaused = paused
            p.beginEpisodeSearchClock()
            p.pendingAdvance = Pending()
            p.switchingEpisode = true
            check(p.keepMountedEpisode("running") && p.playbackDeadlineClock.isPaused == paused,
                  "withdrawing a normal episode search restores the mounted clock, paused=\(paused)")
            // libmpv parks the file to repair a seek. The user's pause is still authoritative.
            check(p.checkedSpeaker, "recheck the active speaker when the viewer cancels Next")
            let repair = playing()
            repair.isPaused = !paused
            (repair.coordinator.player as? MPVMetalViewController)?.requestedPauseIntent = paused
            repair.beginEpisodeSearchClock()
            repair.pendingAdvance = Pending()
            check(repair.keepMountedEpisode("running") && repair.playbackDeadlineClock.isPaused == paused,
                  "cancel Next during a parked seek, actual pause intent=\(paused)")
        }
        do {
            let p = playing(alive: [b]); p.awaitedFreshSources = false
            p.playbackDeadlineClock.isPaused = true
            _ = p.awaitCopy()
            p.beginEpisodeSearchClock()
            check(!p.playbackDeadlineClock.isPaused, "the search itself can time out")
            try? await Task.sleep(for: .milliseconds(300))
            p.pendingAdvance = Pending(); p.episodeSwitchGeneration += 1; p.autoRetryTask?.cancel()
            check(p.keepMountedEpisode("running"), "the mounted episode stays")
            check(p.playbackDeadlineClock.isPaused, "withdrawing a pick restores Pause")
            try? await Task.sleep(for: .milliseconds(500)); p.looser = [b]
            await settle(p)
            check(p.opened == ["B.mkv"], "withdrawing Next preserves time for the listing to arrive")
        }

        for (answer, exact, closest, destination) in [(a, [], [], a), (fresh, [], [], fresh),
                (nil, [b], [], b), (nil, [], [c], c)] as [(String?, [String], [String], String)] {
            let p = playing(answers: [answer], copies: exact, looser: closest, alive: [destination])
            p.audioDelay.observeOutput("speaker")
            p.audioDelay.adjusted(0.3, session: p.playbackSessionID.uuidString, load: p.coordinator.player?.activeLoadToken, overSaved: false)
            p.fail(answer == nil ? refused : dead)
            await settle(p)
            check(p.hasStartedPlaying && p.curURL?.absoluteString == destination &&
                  !p.openedWith.isEmpty && p.openedWith.allSatisfy { $0 == 0.3 },
                  "a replacement retains the viewer's current correction: \(p.opened) \(p.openedWith)")
        }

        for reason in [dead, refused] {
            let p = playing(answers: [fresh], copies: [b], alive: [fresh, b]); p.fail(reason); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["Fresh.mkv"] && p.asked == 1, "fresh link plays: \(reason) \(p.opened)")
        }
        for (label, answer) in [("no answer", nil), ("the same address", a)] as [(String, String?)] {
            let p = playing(answers: [answer], copies: [b], alive: [b]); p.fail(dead); await settle(p)
            check(p.hasStartedPlaying && p.opened.last == "B.mkv" && p.ended == nil, "\(label), a copy plays: \(p.opened) \(p.ended ?? "")")
            check(at(p) == 600, "\(label), the copy starts at the same second: \(at(p))")
        }
        do {
            let p = playing(answers: [a], alive: [a]); p.fail(dead); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["A.mkv"], "a short drop on a lasting link opens the same link again: \(p.opened)")
        }
        do {
            let p = playing(answers: [nil], copies: [b], alive: [a, b]); p.fail(refused); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["B.mkv"], "a refused link is not opened again: \(p.opened)")
        }
        do {
            let p = playing(answers: [nil]); p.fail(refused); await settle(p)
            check(p.ended == "This source denied access. Choose another source." && p.opened.isEmpty, "refused and nothing else: \(p.ended ?? "-")")
            let q = playing(answers: [nil]); q.fail(dead); await settle(q)
            check(q.loadFailed && q.opened == ["A.mkv", "A.mkv"] && q.asked == 1, "dead and nothing else ends after two reloads and one question: \(q.opened) \(q.asked)")
        }
        do {
            let p = playing(copies: [b], alive: [b]); p.hasLookup = false; p.fail(refused); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["B.mkv"], "refused without a lookup: \(p.opened)")
            let q = playing(copies: [b], alive: [b]); q.hasLookup = false; q.fail(dead); await settle(q)
            check(q.hasStartedPlaying && q.opened.last == "B.mkv", "dead without a lookup: \(q.opened)")
        }
        // The fresh link dies as well: after some minutes it is asked again, straight away it is not.
        do {
            let p = playing(answers: [fresh, second], copies: [b], alive: [fresh, second, b]); p.fail(dead); await settle(p)
            p.firstFrameRenderedAt = ProcessInfo.processInfo.systemUptime - 1800; p.currentTime = 2400; p.fail(refused); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["Fresh.mkv", "Second.mkv"] && p.asked == 2, "half an hour later a new question: \(p.opened)")
            let q = playing(answers: [fresh, second], copies: [b], alive: [fresh, second, b]); q.fail(dead); await settle(q)
            q.currentTime = 601; q.fail(refused); await settle(q)
            check(q.hasStartedPlaying && q.opened == ["Fresh.mkv", "B.mkv"] && q.asked == 1, "straight away no second question, a copy: \(q.opened)")
        }
        // A picked source: an opening that fails ends with the message, after it has played a copy follows.
        do {
            let p = playing(answers: [nil], copies: [b], alive: [b]); p.currentPickWasExplicit = true; p.fail(dead); await settle(p)
            check(p.hasStartedPlaying && p.opened.last == "B.mkv", "picked source dies while playing: \(p.opened) \(p.ended ?? "")")
            let q = playing(answers: [nil], copies: [b], alive: [b]); q.currentPickWasExplicit = true; q.currentTime = 0
            q.hasStartedPlaying = false; q.firstFrameRenderedAt = nil; q.watchedFile = nil; q.fail(dead); await settle(q)
            check(q.loadFailed && !q.opened.contains("B.mkv"), "picked source that never opened stays the viewer's choice: \(q.opened)")
        }
        // Continue Watching with a stored link that is dead.
        for reason in [dead, refused] {
            let p = playing(answers: [nil], copies: [b], alive: [b]); p.currentPlaybackIsResume = true; p.currentPickWasExplicit = true
            p.hasStartedPlaying = false; p.firstFrameRenderedAt = nil; p.watchedFile = nil; p.resumeSeconds = 600; p.midPlayFailureResume = 600
            p.fail(reason); await settle(p)
            check(p.hasStartedPlaying && p.opened.last == "B.mkv" && at(p) == 600, "stored link, \(reason): \(p.opened)")
        }
        // An address that may be used once is not opened again, its copy is.
        do {
            let p = playing("https://a.example.org/Once.mkv?h=1", answers: [nil], copies: [b], alive: [b]); p.fail(dead); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["B.mkv"], "one-use link: \(p.opened) \(p.ended ?? "")")
        }
        // A link that never showed a picture already had its time.
        do {
            let p = playing(answers: [nil], copies: [b], alive: [b]); p.hasStartedPlaying = false; p.firstFrameRenderedAt = nil; p.watchedFile = nil
            p.handleStartTimeout(); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["B.mkv"], "no picture, a copy follows at once: \(p.opened)")
            let q = playing(answers: [nil]); q.hasStartedPlaying = false; q.firstFrameRenderedAt = nil; q.watchedFile = nil; q.handleStartTimeout(); await settle(q)
            check(q.ended == "Timed out, the source never started.", "no picture and no copy: \(q.ended ?? "-")")
            let r = playing(answers: [nil], alive: [a]); r.hasStartedPlaying = false; r.firstFrameRenderedAt = nil; r.watchedFile = nil; r.aether = true
            r.handleStartTimeout(); await settle(r)
            check(r.hasStartedPlaying && r.opened == ["A.mkv"], "the other engine still gets its turn: \(r.opened) \(r.ended ?? "")")
        }
        // At a real timeout Auto already used its chance to get bytes.
        do {
            let p = playing(answers: [nil], copies: [b], alive: [a, b])
            p.hasStartedPlaying = false; p.firstFrameRenderedAt = nil; p.watchedFile = nil
            p.aether = true; p.noAetherInputAtDeadline = true
            p.handleStartTimeout(); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["B.mkv"], "skip the silent URL after refresh: \(p.opened)")
        }
        // A picked source that only starts slowly gets its extra time, also after the question.
        do {
            let p = playing(answers: [nil], copies: [b], alive: [a, b]); p.currentPickWasExplicit = true; p.hasStartedPlaying = false
            p.firstFrameRenderedAt = nil; p.watchedFile = nil; p.handleStartTimeout(); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["A.mkv"], "a slow picked source is opened once more: \(p.opened) \(p.ended ?? "")")
            let q = playing("https://a.example.org/Once.mkv?h=1", answers: [nil], looser: [b], alive: [b]); q.fail(dead); await settle(q)
            check(q.hasStartedPlaying && q.opened == ["B.mkv"], "one-use link, closest copy: \(q.opened) \(q.ended ?? "")")
        }
        // A picked source that has played goes on like any other, also when its reload shows no picture.
        for (label, hangs) in [("fails", false), ("hangs", true)] {
            let p = playing(answers: [nil], copies: [b], alive: [b]); p.currentPickWasExplicit = true
            p.hasStartedPlaying = false; p.firstFrameRenderedAt = nil; p.midPlayFailureResume = 600; p.resumeSeconds = 600
            if hangs { p.handleStartTimeout() } else { p.handleLoadFailure(dead) }
            await settle(p)
            check(p.hasStartedPlaying && p.opened.last == "B.mkv" && at(p) == 600, "a picked source whose reload \(label): \(p.opened) \(p.ended ?? "")")
        }
        // A refused link that has no lookup of its own is not opened again either.
        do {
            let p = playing(copies: [b], alive: [b]); p.mayRefreshMountedSource = false; p.fail(refused); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["B.mkv"], "refused, and nobody may be asked: \(p.opened)")
        }
        // While a copy is looked for, the old file changes nothing any more.
        do {
            let p = playing(looser: [b], alive: [b]); p.hasLookup = false; p.loadErrorMsg = "stalled"
            check(p.awaitCopy() && p.coordinator.player?.stopped == true, "a stalling file is stopped for the search")
            p.tick(); p.handleLoadFailure(dead); _ = p.refreshMountedSource(refused)
            check(!p.hasStartedPlaying && p.reconnecting, "a late picture or error of it does not end the search")
            await settle(p)
            check(p.hasStartedPlaying && p.opened == ["B.mkv"] && p.looked == 1 && at(p) == 600, "and the copy plays: \(p.opened) looked \(p.looked)")
        }
        // Every further copy is measured by the file that was watched, and goes on in the language that was heard.
        do {
            let p = playing(answers: [nil, nil, nil], looser: [b, c], alive: [c]); p.fail(dead); await settle(p)
            check(p.hasStartedPlaying && p.opened.last == "C.mkv" && p.measured == ["A.mkv", "A.mkv"], "measured by the watched file: \(p.measured)")
            check(p.heard.allSatisfy { $0 == 7 } && !p.heard.isEmpty, "the heard language goes along: \(p.heard)")
            p.videoHeight = 720; p.tick()
            check(p.watchedFile?.height == 1080, "a copy does not lower the watched height: \(p.watchedFile?.height ?? -1)")
            let q = playing(); q.videoWidth = 0; q.videoHeight = 0; q.tick()
            check(q.watchedFile?.height == 1080, "an empty track list does not lower it either")
        }
        // A jump on an expired link. The engine has tried it twice, so the add-on is asked, then a copy goes on there.
        do {
            let jump = SeekEOFRecoveryExhaustion()
            func jumped(_ p: Player) async { check(p.handleExhaustedSeekEOFRecovery(jump, loadToken: p.coordinator.player?.activeLoadToken), "handled"); await settle(p) }
            let p = playing(answers: [fresh], copies: [b], alive: [fresh, b]); await jumped(p)
            check(p.hasStartedPlaying && p.opened == ["Fresh.mkv"] && p.resumeSeconds ?? p.midPlayFailureResume == 1200 || HOST == "Touch" && p.opened == ["Fresh.mkv"], "a jump gets a fresh link: \(p.opened)")
            let q = playing(answers: [nil], looser: [b], alive: [b]); q.inFlightSeekTarget = 1200; await jumped(q)
            check(q.hasStartedPlaying && q.opened == ["B.mkv"] && at(q) == 1200 && q.inFlightSeekTarget == nil || HOST == "Touch" && at(q) == 1200, "a jump goes on in a copy: \(q.opened) at \(at(q))")
            let r = playing(answers: [nil], copies: [b], alive: [b]); r.currentPickWasExplicit = true; await jumped(r)
            check(r.hasStartedPlaying && r.opened == ["B.mkv"], "also in a picked source: \(r.opened) \(r.ended ?? "")")
            let s = playing(answers: [nil], copies: [b], alive: [b]); s.currentPickWasExplicit = true; s.hasStartedPlaying = false; s.watchedFile = nil
            await jumped(s)
            check(s.ended?.hasPrefix("This source stopped near the seek position") == true && s.opened.isEmpty, "a pick without a picture stays: \(s.opened)")
            let t = playing(answers: [nil]); await jumped(t)
            check(t.ended?.hasPrefix("This source stopped near the seek position") == true && t.opened.isEmpty, "nothing left says why: \(t.ended ?? "-")")
        }
        // A start at the saved spot that never lands.
        do {
            let p = playing(looser: [b], alive: [b]); p.hasLookup = false; p.currentTime = 3
            p.recoverFromUnsettledResume(target: 900, owner: p.coordinator.player!.activeLoadToken!); p.tick(); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["B.mkv"] && at(p) == 900, "the closest copy starts at the saved spot: \(p.opened) at \(at(p))")
            let q = playing(); q.hasLookup = false
            q.recoverFromUnsettledResume(target: 900, owner: q.coordinator.player!.activeLoadToken!); await settle(q)
            check(q.ended?.hasPrefix("This source could not reach") == true && q.coordinator.player?.stopped == true, "without one the message: \(q.ended ?? "-")")
        }
        // A pick stops the search. When it opens nothing, or the viewer takes it back, the search goes on.
        for (label, answers) in [("question", [nil, nil]), ("copy", []), ("pause before a reload", [nil])] as [(String, [String?])] {
            func start(_ p: Player) async {
                p.hasLookup = label == "question"
                if label == "question" { p.fail(refused) } else if label == "copy" { _ = p.awaitCopy() } else { p.fail(dead) }
            }
            let p = playing(answers: answers, looser: [b], alive: [b]); await start(p)
            p.sourceSwitchGeneration += 1; p.resumeRetryGeneration += 1; p.sourceResolutionTask = Task {}; p.episodeResolveGeneration = 1
            p.autoRetryTask?.cancel()
            try? await Task.sleep(for: .milliseconds(400))
            check(p.opened.isEmpty && !p.loadFailed, "\(label): a pick stops the search: \(p.opened)")
            p.sourceResolutionTask = nil; p.episodeResolveGeneration = nil; p.resumeDeadLinkSearch(); await settle(p)
            check(p.hasStartedPlaying && p.opened.last == "B.mkv" && at(p) == 600, "\(label): and a pick that opens nothing lets it go on: \(p.opened) \(p.ended ?? "")")
            // Another episode, and then the one that was running again.
            let q = playing(answers: answers, looser: [b], alive: [b]); await start(q)
            q.episodeSwitchGeneration += 1; q.resumeRetryGeneration += 1; q.sourceSwitchGeneration += 1; q.autoRetryTask?.cancel()
            q.pendingAdvance = Pending(); q.episodeResolveGeneration = 1; q.switchingEpisode = true
            try? await Task.sleep(for: .milliseconds(50))
            check(q.keepMountedEpisode("running"), "\(label): the running episode is kept")
            await settle(q)
            check(q.hasStartedPlaying && q.opened.last == "B.mkv" && at(q) == 600, "\(label): taken back, it goes on: \(q.opened) \(q.ended ?? "")")
        }
        // The pause before a reload starts again where it was, so the same link still gets both of its openings.
        do {
            let p = playing(); p.hasLookup = false; p.fail(dead); p.autoRetryTask?.cancel()
            try? await Task.sleep(for: .milliseconds(30)); p.resumeDeadLinkSearch(); await settle(p)
            check(p.opened == ["A.mkv", "A.mkv"] && p.loadFailed, "a pick does not use up an opening: \(p.opened)")
        }
        // A late picture of a file that was stopped after a jump does not end the search.
        for (label, answers) in [("question", [nil]), ("copy", [])] as [(String, [String?])] {
            let p = playing(answers: answers, looser: [b], alive: [b]); p.hasLookup = label == "question"
            _ = p.handleExhaustedSeekEOFRecovery(.init(), loadToken: p.coordinator.player?.activeLoadToken); p.tick()
            check(!p.hasStartedPlaying, "\(label): a jump that lands too late is no picture"); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["B.mkv"] && at(p) == 1200, "\(label): the copy starts where the jump went: \(p.opened) at \(at(p))")
        }
        // A jump during the search moves the spot where the next link starts.
        for (label, intent, target) in [("ten seconds on", .relative(10), 610), ("another place", .absolute(1500), 1500), ("the start", .absolute(0), 0), ("past the end", .absolute(9000), 2399)] as [(String, DeferredResumeUserSeekPolicy.Intent, Double)] {
            let p = playing(answers: [nil], looser: [b], alive: [b]); p.fail(refused)
            check(p.jump(intent) && p.currentTime == target, "\(label): the jump is kept: \(p.currentTime)"); await settle(p)
            check(p.opened == ["B.mkv"] && at(p) == target, "\(label): a copy starts there: \(at(p))")
            let q = playing(answers: [fresh], alive: [fresh]); q.fail(dead); _ = q.jump(intent); await settle(q)
            check(q.opened == ["Fresh.mkv"] && q.openedAt.last == target, "\(label): a fresh link starts there: \(q.openedAt)")
            let r = playing(answers: [nil], alive: [a]); r.fail(dead); try? await Task.sleep(for: .milliseconds(1)); _ = r.jump(intent); await settle(r)
            check(r.hasStartedPlaying && r.openedAt.last == target, "\(label): the same link starts there: \(r.openedAt)")
        }
        do {
            let p = playing()
            p.appliedInitialResume = true
            check(!p.jump(.relative(10)), "a playing file is sought as ever")
        }
        do {   // The file had not reached its saved spot, so it goes back to the last one that was seen.
            let p = playing(answers: [nil], looser: [b], alive: [b]); p.hasLookup = false; p.autoRetryCount = 2; p.fail(dead); p.abandonedAt = 600
            _ = p.jump(.absolute(1500)); await settle(p); check(at(p) == 1500, "a jump beats the spot that was given up: \(at(p))")
        }
        // Hold the replacement between the new load and its first picture. A seek sent
        // to libmpv now would be lost. Supply length before or after the scrub.
        for saved in [0.0, 1200] {
            for elapsed in [3.0, 8] {
                for gotLength in [false, true] {
                    for target in [900.0, 0] {
                        let p = playing(minutes: elapsed / 60, answers: [fresh], alive: [fresh])
                        p.curMeta = PlaybackMeta(usesSeriesLifecycle: false, season: nil, episode: nil)
                        p.holdOpening = true
                        p.resumeSeconds = saved
                        p.currentTime = saved + elapsed
                        p.fail(dead)
                        for _ in 0..<100 where p.opened.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
                        let label = "resume \(saved), failed at +\(elapsed), length \(gotLength), scrub to \(target)"
                        check(p.opened == ["Fresh.mkv"] && !p.hasStartedPlaying && !p.isReplacingDeadLink,
                              "the new link is opening: \(label)")
                        p.duration = gotLength ? 2400 : 0
                        if gotLength { p.maybeResume() }
                        let held = p.jump(.absolute(target))
                        check(held && p.sought.isEmpty && p.assetSanityRequestedResume == target,
                              "hold until the first picture: \(label)")
                        p.duration = 2400
                        p.maybeResume()
                        p.tick(); p.tick()
                        check(p.sought == (target == 0 ? [] : [target]) && p.currentTime == target,
                              "honour just the new target: \(label), got \(p.sought) at \(p.currentTime)")
                    }
                }
            }
        }
        if HOST == "TV" {
            for played in [0.0, 1300] {
                let p = playing(answers: [fresh], alive: [fresh])
                p.coldCopyTarget = 1200
                p.currentTime = played
                p.fail(dead)
                await settle(p)
                check(p.openedAt == [max(played, 1200)], "fresh address can try the original target or a later playhead")
            }
            // A key press while libmpv opens must not be lost on the first clock tick.
            for known in [false, true] {
                for taps in [[10.0], [10, 10], [10, -10], [-10]] {
                    let p = playing(minutes: 3.0 / 60, answers: [fresh], alive: [fresh])
                    p.curMeta = PlaybackMeta(usesSeriesLifecycle: false, season: nil, episode: nil)
                    p.holdOpening = true
                    p.resumeSeconds = 0
                    p.currentTime = 3
                    p.fail(dead)
                    for _ in 0..<100 where p.opened.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
                    p.duration = known ? 2400 : 0
                    p.maybeResume()
                    let target = taps.reduce(3.0) { max(0, $0 + $1) }
                    let held = taps.map { p.jump(.relative($0)) }
                    check(p.opened == ["Fresh.mkv"] && !held.contains(false) && p.sought.isEmpty,
                          "hold the skips while the replacement opens")
                    p.duration = 2400
                    p.maybeResume()
                    p.tick(); p.tick()
                    check(p.sought == (target == 0 ? [] : [target]), "apply \(taps) once, got \(p.sought)")
                }
            }
            // Keep the local clock if an empty answer follows a link switch.
            for opening in [false, true] {
                for delta in [0.0, 10, -10] {
                    for answer in [0.0, 1200] {
                        let key = UUID(), p = playing(minutes: 20.0 / 60, answers: [fresh], alive: [fresh])
                        p.holdOpening = opening
                        p.currentTime = 20
                        p.initialResumeLookup = (key, delta, p.curURL, nil)
                        p.fail(dead)
                        if opening {
                            for _ in 0..<100 where p.opened.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
                            p.duration = 0
                        } else { await settle(p) }
                        p.currentTime = opening ? 0 : 1
                        p.answer(answer, lookup: key)
                        if opening {
                            p.duration = 2400
                            p.maybeResume()
                            p.tick(); p.tick()
                        }
                        check(p.opened == ["Fresh.mkv"] && p.sought == [(answer == 0 ? 20 : answer) + delta],
                              "one seek on the new file after reply \(answer), step \(delta), got \(p.sought)")
                    }
                }
            }
        }
        if HOST == "TV" {   // The bar notes its target after the jump. No tick of a dead file would clear it.
            let p = playing(answers: [nil], looser: [b], alive: [b]); p.fail(refused); _ = p.jump(.absolute(1500)); p.holdIssuedSeek(at: 1500)
            check(p.inFlightSeekTarget == nil, "the search has the jump already"); await settle(p); check(at(p) == 1500, "and the copy starts there")
            let q = playing(); q.holdIssuedSeek(at: 900); check(q.inFlightSeekTarget == 900, "a playing file still waits for its jump")
            let r = playing(answers: [nil]); r.hasStartedPlaying = false; r.resumeSeconds = nil; r.initialResumeLookup = (UUID(), 0, r.curURL, nil); r.hasLookup = false; r.handleLoadFailure(dead)
            check(r.jump(.relative(10)) && r.initialResumeLookup?.step == 10 && r.resumeSeconds == nil, "ten seconds on wait for the account's answer")
            check(r.jump(.absolute(900)) && r.resumeSeconds == 900 && r.initialResumeLookup == nil, "another place does not"); r.autoRetryTask?.cancel()
            // The slow original can still deliver duration, then a first picture, while either search is running.
            for lookup in [false, true] {
                let slow = Player(), token = PlayerLoadToken()
                slow.curURL = URL(string: a); slow.curSourceStream = .init(url: a); slow.coordinator.player?.activeLoadToken = token
                slow.duration = 0; slow.resumeSeconds = 600; slow.hasLookup = lookup
                let timer = Task { @MainActor in }
                slow.libmpvResumeWatchdog = timer
                slow.handleStartTimeout()
                check(timer.isCancelled, "the search owns the deadline instead of the old resume timer")
                check(slow.isReplacingDeadLink && (slow.deadLinkSearch?.copyPolls == nil) == lookup, "the search started, lookup=\(lookup)")
                slow.duration = 2400; slow.maybeResume()
                check(slow.resumeTimers == 0, "a late duration does not start a competing resume timer")
                check(slow.pendingLibmpvResumeSeek == 600 && slow.sought.isEmpty, "duration defers the saved spot until a picture")
                slow.tick(); slow.tick()
                check(slow.appliedResume && slow.pendingLibmpvResumeSeek == nil && slow.sought == [600] &&
                      slow.coordinator.player?.activeLoadToken == token && slow.opened.isEmpty,
                      "the slow original resumes exactly once, lookup=\(lookup): \(slow.sought)")
                slow.autoRetryTask?.cancel()
            }
            for scrub in [false, true] {
                let key = UUID(), waiting = playing(answers: [fresh], alive: [fresh])
                waiting.currentTime = 0; waiting.hasStartedPlaying = false; waiting.firstFrameRenderedAt = nil; waiting.watchedFile = nil
                waiting.assetSanityAttempt.owner = waiting.coordinator.player?.activeLoadToken
                waiting.initialResumeLookup = (key, 0, waiting.curURL, nil)
                if scrub { _ = waiting.jump(.absolute(1200)) }
                else { waiting.answer(1200, lookup: key) }
                check(waiting.assetSanityRequestedResume == 1200, "save the requested spot on the active load before a 404, scrub=\(scrub)")
                waiting.handleLoadFailure(dead)
                await settle(waiting)
                check(waiting.opened == ["Fresh.mkv"] && at(waiting) == 1200, "retry at the requested spot after an early answer, scrub=\(scrub)")
            }
            do {
                let key = UUID(), early = playing(minutes: 4.0 / 60, answers: [fresh], alive: [fresh])
                early.currentTime = 4; early.initialResumeLookup = (key, 0, early.curURL, nil)
                early.fail(dead)
                check(early.midPlayRecoveryCount == 1 && early.resumeSeconds == nil, "a 404 four seconds in keeps the pending account lookup")
                check(early.jump(.relative(10)) && early.initialResumeLookup?.step == 10, "the step still belongs to the account answer")
                await settle(early)
                early.answer(1800, lookup: key)
                check(early.opened == ["Fresh.mkv"] && early.sought == [1810], "the replacement receives the saved spot plus the step: \(early.sought)")
            }
            for elapsed in [61.0, 300, 900] {
                let key = UUID(), p = playing(minutes: elapsed / 60, answers: [fresh], alive: [fresh])
                p.currentTime = elapsed
                p.initialResumeLookup = (key, 0, p.curURL, nil)
                p.fail(dead)
                await settle(p)
                p.answer(0, lookup: key)
                check(p.opened == ["Fresh.mkv"] && p.resumeSeconds == elapsed && p.sought.isEmpty,
                      "a late empty reply cannot restart \(elapsed) seconds of playback")
            }
            for step in [0.0, 10.0, -10.0] {
                let key = UUID(), late = playing(minutes: 20.0 / 60, answers: [fresh], alive: [fresh])
                late.currentTime = 20; late.initialResumeLookup = (key, step, late.curURL, nil)
                late.fail(dead)
                late.answer(0, lookup: key)
                check(late.sought.isEmpty && late.resumeSeconds == 20 + step, "an empty account answer keeps the picture at 20 s plus the step \(step)")
                await settle(late)
                check(late.opened == ["Fresh.mkv"] && at(late) == 20 + step, "the replacement after an empty answer opens at \(20 + step), got \(at(late))")
            }
            for freshAddress in [false, true] {
                for late in [false, true] {
                    let key = UUID(), z = playing(answers: [freshAddress ? fresh : nil], looser: [b], alive: [b, fresh])
                    z.currentTime = 0; z.hasStartedPlaying = false; z.firstFrameRenderedAt = nil; z.watchedFile = nil
                    z.initialResumeLookup = (key, 0, z.curURL, nil)
                    z.handleLoadFailure(refused)
                    check(z.jump(.relative(10)), "the step waits for the account")
                    if late { await settle(z) }
                    let prior = z.startedTimeout
                    z.answer(1700, lookup: UUID())
                    check(z.resumeSeconds == nil, "a retired request cannot move the episode")
                    z.answer(1800, lookup: key)
                    if late {
                        check(z.sought == [1810], "the answer reached the replacement: \(z.sought)")
                    } else {
                        check(z.sought.isEmpty && z.startedTimeout == prior, "no seek or timer for the failed file")
                        await settle(z)
                    }
                    check(z.curURL?.absoluteString == (freshAddress ? fresh : b) && at(z) == 1810,
                          "the saved place follows the episode: fresh=\(freshAddress) late=\(late) \(z.opened) \(at(z))")
                }
            }
        }
        // The file that is stopped for a search is no pause of the viewer, and a pause of the viewer stays one.
        for viewerPaused in [false, true] {
            let p = playing(looser: [b], alive: [b]); p.hasLookup = false; p.playbackDeadlineClock.isPaused = viewerPaused
            (p.coordinator.player as? MPVMetalViewController)?.requestedPauseIntent = viewerPaused
            _ = p.awaitCopy(); p.isPaused = true; check(p.keepMountedEpisode("running"), "the running episode is kept")
            check(p.playbackDeadlineClock.isPaused == viewerPaused, "the clock goes by the viewer, paused \(viewerPaused)"); await settle(p)
        }
        for paused in [false, true] {
            let p = playing()
            let player = AVPlayerEngineController()
            player.activeLoadToken = p.coordinator.player?.activeLoadToken
            p.coordinator.player = player
            p.isPaused = paused
            check(p.keepMountedEpisode("running") && p.playbackDeadlineClock.isPaused == paused,
                  "the mounted native player retains its pause state")
        }
        // The next episode is held to what was watched, and a wide picture has fewer lines than its name says.
        do {
            let p = playing(); p.videoWidth = 1920; p.videoHeight = 800; p.watchedFile = nil; p.tick(); p.curSourceStream = .init(url: b)
            check(p.caps().height == 800 && p.caps().lines == 800, "its own lines: \(p.caps())")
            p.watchedFile?.height = 1080; check(p.caps().height == 1080 && p.caps().lines == 800, "the name's height and its own lines: \(p.caps())")
            p.watchedFile = (.init(url: "https://a.example.org/A.1080p.mkv"), 0, 0, nil); check(p.caps().height == 1080 && p.caps().lines == 1080, "a file that never opened goes by its name")
            p.currentPickWasExplicit = true; check(p.caps().height == nil && p.caps().lines == nil, "a picked source is the new measure")
        }
        // Openings that hang. A picked source keeps its further openings, also after it has played. So does a channel.
        do {
            let p = playing(alive: [a]); p.currentPickWasExplicit = true; p.hasLookup = false; p.hangs = 1; p.maxBufferGraceExtensions = 3
            p.hasStartedPlaying = false; p.firstFrameRenderedAt = nil; p.reload(); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["A.mkv", "A.mkv"], "a picked source that played opens again after it hung: \(p.opened) \(p.ended ?? "")")
            let q = playing(); q.currentPickWasExplicit = true; q.hasLookup = false; q.hangs = 20; q.maxBufferGraceExtensions = 3
            q.hasStartedPlaying = false; q.firstFrameRenderedAt = nil; q.reload(); await settle(q)
            check(q.loadFailed && q.opened.count == 4, "and ends after three more: \(q.opened)")
            let r = playing(looser: [b], alive: [a, b]); r.currentPickWasExplicit = true; r.hasLookup = false; r.hangs = 1
            r.hasStartedPlaying = false; r.firstFrameRenderedAt = nil; r.reload(); await settle(r)
            check(r.hasStartedPlaying && r.opened == ["A.mkv", "B.mkv"], "a copy goes first: \(r.opened)")
            let s = playing(alive: [a]); s.hasLookup = false; s.hangs = 1; s.hasStartedPlaying = false; s.firstFrameRenderedAt = nil; s.reload(); await settle(s)
            check(s.loadFailed && s.opened == ["A.mkv"], "a source nobody picked has no further openings: \(s.opened)")
            let t = Player(); t.isLive = true; t.currentPickWasExplicit = true; t.hasLookup = false; t.mayRefreshMountedSource = false; t.maxBufferGraceExtensions = 3
            t.curURL = URL(string: a)!; t.curSourceStream = .init(url: a); t.alive = [a]; t.coordinator.player?.activeLoadToken = PlayerLoadToken()
            t.firstFrame(); t.tick(); check(t.watchedFile == nil, "a channel is no file that has copies")
            t.hangs = 2; t.reload(); await settle(t)
            check(t.hasStartedPlaying && t.opened == ["A.mkv", "A.mkv", "A.mkv"], "a channel opens again: \(t.opened) \(t.ended ?? "")")
        }
        // A file of the viewer's own server has no copies, so its own message follows at once.
        do {
            let p = playing(looser: [b], alive: [b]); p.currentPickWasExplicit = true; p.hasLookup = false; p.curSourceStream?.mediaServerPlaybackURL = URL(string: a)
            p.fail(dead); await settle(p)
            check(p.ended == "This server file didn't load." && p.looked == 0, "a server file says so: \(p.ended ?? "-") \(p.opened)")
        }
        // The first file never opened. It still is what every copy is measured by.
        do {
            let p = playing(looser: [b, c], alive: [c]); p.hasLookup = false; p.hasStartedPlaying = false; p.firstFrameRenderedAt = nil; p.watchedFile = nil
            p.autoRetryCount = 2; p.handleLoadFailure(dead); await settle(p)
            check(p.opened == ["B.mkv", "B.mkv", "B.mkv", "C.mkv"] && p.measured == ["-", "A.mkv"], "measured by the file it started with: \(p.measured) \(p.opened)")
            p.videoHeight = 360; p.tick()
            check(p.watchedFile?.row.url == a && p.watchedFile?.height == 360, "a name without a height: the copy on screen says how high it was: \(p.watchedFile?.height ?? -1)")
            p.videoHeight = 1080; p.tick()
            check(p.watchedFile?.height == 1080 && p.watchedFile?.lines == 1080, "the first adaptive copy may improve")
            p.curSourceStream = .init(url: b); p.videoHeight = 2160; p.tick()
            check(p.watchedFile?.height == 1080 && p.watchedFile?.lines == 1080, "a different copy cannot change the measurement")
            let named = "https://a.example.org/A.1080p.mkv", q = Player(); q.sourceHops = 1; q.curURL = URL(string: b)!; q.curSourceStream = .init(url: b)
            q.watchedFile = (.init(url: named), 0, 0, nil); q.videoHeight = 2160; q.firstFrame(); q.tick()
            check(q.watchedFile?.height == 0, "a name with a height needs no copy to measure it")
        }
        // The watched file came by a failed opening. It is measured all the same.
        do {
            let p = Player(); p.sourceHops = 1; p.curURL = URL(string: a)!; p.curSourceStream = .init(url: a); p.videoHeight = 1080; p.firstFrame(); p.tick()
            check(p.watchedFile?.height == 1080, "measured after a failed opening: \(p.watchedFile?.height ?? -1)")
        }
        // A short clip in place of the film. Another copy can still be the film.
        for picked in [false, true] {
            let p = playing(looser: [b], alive: [b]); p.currentPickWasExplicit = picked; p.hasLookup = false; p.assetSanityRequestedResume = 600
            p.hasStartedPlaying = false; p.currentTime = 4; p.assetSanityAttempt.rejected = p.coordinator.player?.activeLoadToken
            p.handleRejectedEpisodicAsset(loadToken: p.coordinator.player!.activeLoadToken!)
            check(p.coordinator.player?.stopped == true && !p.loadFailed, "the clip is stopped"); p.tick(); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["B.mkv"] && at(p) == 600, "a copy instead of the clip: \(p.opened) at \(at(p)) \(p.ended ?? "")")
            let q = playing(looser: [b], alive: [b]); q.currentPickWasExplicit = true; q.watchedFile = nil; q.hasStartedPlaying = false
            q.assetSanityAttempt.rejected = q.coordinator.player?.activeLoadToken; q.handleRejectedEpisodicAsset(loadToken: q.coordinator.player!.activeLoadToken!)
            check(q.ended?.hasPrefix("This source returned a stream") == true && q.opened.isEmpty, "a pick that only was a clip says so")
        }
        // Every copy dead, a viewer who left, retries switched off: it ends, and never goes round in circles.
        do {
            let p = playing(answers: [nil, nil, nil, nil, nil, nil, nil, nil], copies: [b, c]); p.fail(dead); await settle(p)
            check(p.loadFailed && p.opened.count <= 8 && p.asked <= 3, "everything dead ends: \(p.opened) asked \(p.asked)")
            let q = playing(answers: [nil], copies: [b], alive: [b]); BadSourceAutoRetrySetting.on = false; q.fail(dead); await settle(q)
            check(q.asked == 0, "retries switched off, nobody is asked"); BadSourceAutoRetrySetting.on = true
            let r = playing(answers: [fresh], copies: [b], alive: [b, fresh]); r.fail(dead); r.episodeSwitchGeneration += 1; await settle(r)
            check(r.opened.isEmpty, "another episode meanwhile, nothing opens: \(r.opened)")
            let s = playing(answers: [nil], copies: [b], alive: [b]); s.fail(dead); s.fail(dead); await settle(s)
            check(s.hasStartedPlaying && s.opened.last == "B.mkv" && s.asked == 1, "two reports of one failure: \(s.opened)")
        }
        // No copy is proven to be the watched release. The closest one of the same add-on goes on.
        do {
            let p = playing(answers: [nil], looser: [b], alive: [b]); p.fail(dead); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["A.mkv", "A.mkv", "B.mkv"] && at(p) == 600, "closest copy after the reloads: \(p.opened) at \(at(p))")
            let q = playing(answers: [nil], looser: [b], alive: [b]); q.fail(refused); await settle(q)
            check(q.hasStartedPlaying && q.opened == ["B.mkv"], "closest copy for a refused link: \(q.opened)")
            let r = playing(answers: [nil], copies: [c], looser: [b], alive: [b, c]); r.fail(refused); await settle(r)
            check(r.opened == ["C.mkv"] && r.looked == 0, "a proven copy goes first: \(r.opened)")
            let s = playing(answers: [nil, nil, nil], looser: [b, c], alive: [c]); s.fail(refused); await settle(s)
            check(s.hasStartedPlaying && s.opened.last == "C.mkv", "a dead closest copy makes room for the next: \(s.opened)")
            let t = playing(answers: [nil], looser: [b], alive: [b]); t.fail(refused); await Task.yield(); t.leftPlayback = true; t.playbackExited = true
            try? await Task.sleep(for: .milliseconds(400))
            check(t.opened.isEmpty, "a viewer who left sees nothing start: \(t.opened)")
            let u = playing(answers: [nil], looser: [b], alive: [b]); u.hasStartedPlaying = false; u.firstFrameRenderedAt = nil; u.watchedFile = nil; u.handleStartTimeout(); await settle(u)
            check(u.hasStartedPlaying && u.opened == ["B.mkv"], "no picture, the closest copy: \(u.opened)")
            let v = playing(answers: [nil], looser: [b], alive: [b]); v.pendingAdvance = Pending(); v.mayRefreshMountedSource = false
            v.hasStartedPlaying = false; v.firstFrameRenderedAt = nil; v.watchedFile = nil; v.awaitedFreshSources = true; v.autoRetryCount = 2; v.handleLoadFailure(dead); await settle(v)
            check(v.ended != nil && v.looked == 0, "the next episode has its own search: \(v.opened)")
        }
        // Continue Watching: the list arrives while the stored link fails.
        do {
            let p = playing(answers: [nil], alive: [b]); p.currentPlaybackIsResume = true; p.awaitedFreshSources = false; p.hasStartedPlaying = false
            p.firstFrameRenderedAt = nil; p.watchedFile = nil; p.resumeSeconds = 600; p.midPlayFailureResume = 600; p.autoRetryCount = 2; p.fail(dead)
            try? await Task.sleep(for: .milliseconds(600)); p.copies = [b]; await settle(p)
            check(p.hasStartedPlaying && p.opened == ["B.mkv"], "a list that arrives later: \(p.opened) \(p.ended ?? "")")
        }
        print("\(HOST): \(checks - failures) of \(checks) dead link checks passed")
        if failures > 0 { exit(1) }
    }
}

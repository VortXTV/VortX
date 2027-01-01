import Foundation

// The functions under test come from both players. Only the engine, the add-on's answer and the copies are made up.
struct PlayerLoadToken: Equatable { let id = UUID() }
@MainActor enum DiagnosticsLog { static func log(_ c: String, _ m: String) {} }
enum BadSourceAutoRetrySetting { @MainActor static var on = true; @MainActor static func isEnabled() -> Bool { on } }
enum DVPlaybackPolicy { static func isSourceCapabilityMismatch(_ m: String) -> Bool { false } }
enum MediaServerResolve { static func playbackFailure(selected: URL?, active: URL?) -> String? { nil } }
enum WatchedRelease {
    struct Panel {}
    static func admitsDirectURL(_ url: URL) -> Bool { url.query == nil }
}
struct CoreStream: Equatable { var url: String?; var mediaServerPlaybackURL: URL? { nil } }
struct PlaybackMeta: Equatable { var usesSeriesLifecycle = true }
struct Core {}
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
struct Target { @MainActor func stillOwnsCurrentContext(core: Core) -> Bool { true } }
struct Clock { var isPaused = false }
@MainActor final class Engine { var activeLoadToken: PlayerLoadToken? }
@MainActor struct Coordinator { var player: Engine? = Engine() }
@MainActor func withAnimation(_ body: () -> Void) { body() }

@MainActor class PlayerBase {
    // The world: which addresses still deliver, what the add-on answers, which copies are in the list.
    var alive: Set<String> = [], answers: [String?] = [], copies: [String] = [], looser: [String] = [], looked = 0, asked = 0, opened: [String] = [], ended: String?
    var aether = false
    let core = Core(), playbackMutationTarget = Target(), playbackDeadlineClock = Clock()
    var coordinator = Coordinator(), mayRefreshMountedSource = true, hasLookup = true
    var curMeta: PlaybackMeta? = PlaybackMeta(), curURL: URL?, url = URL(string: "https://a.example.org/none")!, curSourceStream: CoreStream?
    var directSourceRefresh = AppleDirectSourceRefresh.Budget(), firstFrameRenderedAt: TimeInterval?
    var episodeSwitchGeneration = 0, sourceSwitchGeneration = 0, resumeRetryGeneration = 0, sourcePin: Int?, mountedInstallation: String?
    var resumeSeconds: Double?, resumeIsMidPlayRecovery = false, midPlayFailureResume: Double?, currentTime = 0.0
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
    var currentSourceGroups: [(streams: [String], id: Int)] { [(copies + looser, 0)] }
    var leftPlayback = false, playbackExited = false, isTrailer = false, curIsTorrent = false, isLive = false, curDebridRef: Ref?
    var isTorrentPlayback: Bool { false }; var isCurrentLiveStream: Bool { false }; var recordMeta: PlaybackMeta? { curMeta }
    let decodedQualityGateApplies = true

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
    func recoveryResumeTarget(confirmedPositionOverride: Double? = nil) -> Double { confirmedPositionOverride ?? (hasStartedPlaying ? currentTime : resumeSeconds ?? 0) }
    func retryResumeTarget(confirmedPositionOverride: Double? = nil) -> Double { confirmedPositionOverride ?? (hasStartedPlaying ? currentTime : midPlayFailureResume ?? 0) }
    func captureSelectedAudioChoice() -> Int? { nil }; func captureSubtitleChoice() -> Int? { nil }
    func queueIncomingTransportIntent(paused: Bool) {}; func invalidateSubtitlePresentationForReplacement() {}; func startLoadTimeout() {}
    func hydratePendingEpisodeAfterFailure(terminal: Bool) {}; func startDeferredEpisodeSourceHydration(for: String?) {}; func srcProbe(_ s: String) {}
    func recoverTrailer(at: Double) {}; func warmUpTorrent() {}; func scheduleLiveStreamReconnect(reason: String) {}
    func recoverCurrentNativeDebridLink(reason: String) -> Bool { false }; func safeFailureClass(_ s: String) -> String { s }
    func presentTerminalLoadFailure() { loadFailed = true; ended = loadErrorMsg }
    func demoteAetherToMPV(reason: String) -> Bool {
        guard aether else { return false }
        aether = false; _ = open(curURL!); return true
    }
    func loadIntoPlayer(_ u: URL, headers: Int?, live: Bool, resumeOrigin: Double, preservingAbandonedResume: Bool, recoveryOwner: PlayerLoadToken?,
                        audioRecoveryOwner: PlayerLoadToken?) -> PlayerLoadToken? { open(u) }
    func loadRetryIntoPlayer(_ u: URL, headers: Int?, live: Bool, resumeTarget: Double, recoveryOwner: PlayerLoadToken?,
                             audioRecoveryOwner: PlayerLoadToken?) -> PlayerLoadToken? { open(u) }
    /// Every opening gets its own token and reports back a moment later, as the engines do.
    func open(_ u: URL) -> PlayerLoadToken? {
        let token = PlayerLoadToken()
        opened.append(u.lastPathComponent); coordinator.player?.activeLoadToken = token
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(3))
            guard coordinator.player?.activeLoadToken == token, !loadFailed else { return }
            if alive.contains(u.absoluteString) { firstFrame() } else { fail("HTTP error 404 Not Found") }
        }
        return token
    }
    func firstFrame() {
        hasStartedPlaying = true; directSourceRefresh.started(); firstFrameRenderedAt = ProcessInfo.processInfo.systemUptime
        autoRetryCount = 0; midPlayFailureResume = nil; reconnecting = false
    }
    /// The chooser has its own tests. Here it only answers a little later, as it does in the app.
    func closestCopy() async -> (row: CoreStream, base: String)? {
        looked += 1
        try? await Task.sleep(for: .milliseconds(5))
        return looser.first { !exhaustedURLs.contains(URL(string: $0)!) && $0 != curURL?.absoluteString }.map { (.init(url: $0), "addon") }
    }
    func hopToNextSource(reason: String, resumeOverride: Double? = nil, recordFailure: Bool = true,
                         closest: (row: CoreStream, base: String)? = nil) -> Bool {
        guard sourceHops < maxSourceHops, let next = closest?.row.url ?? copies.first(where: { !exhaustedURLs.contains(URL(string: $0)!) && $0 != curURL?.absoluteString }) else { return false }
        let at = recoveryResumeTarget(confirmedPositionOverride: resumeOverride ?? (midPlayFailureResume ?? resumeSeconds))
        if let curURL { exhaustedURLs.insert(curURL) }
        sourceHops += 1; midPlayRecoveryCount = 0; autoRetryCount = 0; currentPickWasExplicit = false; sourceSwitchGeneration += 1
        curURL = URL(string: next)!; curSourceStream = .init(url: next); hasStartedPlaying = false
        resumeSeconds = at; midPlayFailureResume = at
        _ = open(curURL!)
        return true
    }
    func reload() { curSourceStream = .init(url: curURL!.absoluteString); _ = open(curURL!) }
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
        p.firstFrame(); p.firstFrameRenderedAt = ProcessInfo.processInfo.systemUptime - minutes * 60; p.currentTime = 600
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
            q.hasStartedPlaying = false; q.firstFrameRenderedAt = nil; q.fail(dead); await settle(q)
            check(q.loadFailed && !q.opened.contains("B.mkv"), "picked source that never opened stays the viewer's choice: \(q.opened)")
        }
        // Continue Watching with a stored link that is dead.
        for reason in [dead, refused] {
            let p = playing(answers: [nil], copies: [b], alive: [b]); p.currentPlaybackIsResume = true; p.currentPickWasExplicit = true
            p.hasStartedPlaying = false; p.firstFrameRenderedAt = nil; p.resumeSeconds = 600; p.midPlayFailureResume = 600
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
            let p = playing(answers: [nil], copies: [b], alive: [b]); p.hasStartedPlaying = false; p.firstFrameRenderedAt = nil
            p.handleStartTimeout(); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["B.mkv"], "no picture, a copy follows at once: \(p.opened)")
            let q = playing(answers: [nil]); q.hasStartedPlaying = false; q.firstFrameRenderedAt = nil; q.handleStartTimeout(); await settle(q)
            check(q.ended == "Timed out, the source never started.", "no picture and no copy: \(q.ended ?? "-")")
            let r = playing(answers: [nil], alive: [a]); r.hasStartedPlaying = false; r.firstFrameRenderedAt = nil; r.aether = true
            r.handleStartTimeout(); await settle(r)
            check(r.hasStartedPlaying && r.opened == ["A.mkv"], "the other engine still gets its turn: \(r.opened) \(r.ended ?? "")")
        }
        // A picked source that only starts slowly gets its extra time, also after the question.
        do {
            let p = playing(answers: [nil], copies: [b], alive: [a, b]); p.currentPickWasExplicit = true; p.hasStartedPlaying = false
            p.firstFrameRenderedAt = nil; p.handleStartTimeout(); await settle(p)
            check(p.hasStartedPlaying && p.opened == ["A.mkv"], "a slow picked source is opened once more: \(p.opened) \(p.ended ?? "")")
            let q = playing("https://a.example.org/Once.mkv?h=1", answers: [nil], looser: [b], alive: [b]); q.fail(dead); await settle(q)
            check(q.hasStartedPlaying && q.opened == ["B.mkv"], "one-use link, closest copy: \(q.opened) \(q.ended ?? "")")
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
            let u = playing(answers: [nil], looser: [b], alive: [b]); u.hasStartedPlaying = false; u.firstFrameRenderedAt = nil; u.handleStartTimeout(); await settle(u)
            check(u.hasStartedPlaying && u.opened == ["B.mkv"], "no picture, the closest copy: \(u.opened)")
            let v = playing(answers: [nil], looser: [b], alive: [b]); v.pendingAdvance = Pending(); v.mayRefreshMountedSource = false
            v.hasStartedPlaying = false; v.firstFrameRenderedAt = nil; v.awaitedFreshSources = true; v.autoRetryCount = 2; v.handleLoadFailure(dead); await settle(v)
            check(v.ended != nil && v.looked == 0, "the next episode has its own search: \(v.opened)")
        }
        // Continue Watching: the list arrives while the stored link fails.
        do {
            let p = playing(answers: [nil], alive: [b]); p.currentPlaybackIsResume = true; p.awaitedFreshSources = false; p.hasStartedPlaying = false
            p.firstFrameRenderedAt = nil; p.resumeSeconds = 600; p.midPlayFailureResume = 600; p.autoRetryCount = 2; p.fail(dead)
            try? await Task.sleep(for: .milliseconds(600)); p.copies = [b]; await settle(p)
            check(p.hasStartedPlaying && p.opened == ["B.mkv"], "a list that arrives later: \(p.opened) \(p.ended ?? "")")
        }
        print("\(HOST): \(checks - failures) of \(checks) dead link checks passed")
        if failures > 0 { exit(1) }
    }
}

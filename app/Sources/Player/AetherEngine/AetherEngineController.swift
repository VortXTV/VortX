#if VORTX_AETHER_ENGINE
import Foundation
#if os(iOS) || os(tvOS)
import UIKit
import AVKit
#endif

/// The AetherEngine lane behind the shared `PlayerEngine` contract. Property changes reach the chrome with
/// the same keys the libmpv controller emits, so `handleProperty()` runs unchanged against this engine.
/// AetherEngine itself lives in VortXAetherKit, loaded at runtime; this file only sees `VortXAetherBridging`.
@MainActor
final class AetherEngineController: NSObject, PlayerEngine {
    /// Nil when the engine could not start on this device; the first load then reports `startError`, which the
    /// chrome answers by handing the source to libmpv.
    let player: (any VortXAetherBridging)?
    private let startError: String?
    #if os(iOS) || os(tvOS)
    let pictureInPicture = AetherPictureInPicture()
    var continuityGeneration: UInt64 { mount }
    var permitsContinuity: Bool { ownsMount(mount) && terminalMount != mount && player != nil }
    private(set) var continuityOrigin: URL?
    #endif
    #if os(tvOS)
    func reconcileTVPictureInPicture() {
        guard ownsMount(mount), !pictureInPicture.state.isSupported else { return }
        player?.refreshPictureInPicture?()
    }
    #endif
    weak var playDelegate: MPVPlayerDelegate?
    /// Styled primary text cues. AetherKit owns authored bitmap and independent secondary presentation.
    let subtitleOverlay = SubtitleOverlayView()

    private(set) var activeLoadToken: PlayerLoadToken? {
        didSet {
            if activeLoadToken == nil {
                cancelStepSeek()
                retireRefill()
                issuedAudioDelay = nil
                nextAudioRecoveryOwner = nil
                nextAudioLanguages = nil
                nextCacheHint = nil
            }
        }
    }
    private var resumeOriginSeconds = 0.0
    private var loadedResumeOriginSeconds: Double?
    private var settledProgressPosition: Double?
    /// A rebuild that comes back paused keeps the SDK clock at zero until it plays again.
    private var rebuiltFrom: Double?
    // A logical playback token may survive a retry. Callbacks belong to one physical load.
    private var mount: UInt64 = 0
    private var terminalMount: UInt64?
    private var seekRevision: UInt64 = 0
    private var stepSeekTask: Task<Void, Never>?
    private(set) var stepPreviewTarget: Double?

    private func cancelStepSeek() {
        stepSeekTask?.cancel()
        stepSeekTask = nil
        stepPreviewTarget = nil
    }
    private var trace: AetherPlaybackTrace?
    private var pendingInput: AetherPlaybackTrace.Input?

    func noteSeekInput(_ reason: String, since start: UInt64) {
        pendingInput = .init(start: start, reason: reason)
    }
    // This is a transport hold, not a viewer pause. Only a remote VOD mount can opt in.
    var ownsRefillSurface: (@MainActor () -> Bool)?
    var permitsRefill: (@MainActor () -> Bool)?
    private var refillVOD = false
    private var viewerPaused = false
    private var engineWaiting = false
    private var observedStop = false
    private var needsMotionAfterRefill = false
    private var preSeekRange: ClosedRange<Double>?
    private final class Refill {
        let deadline = DispatchTime.now() + .seconds(4)
        let mount: UInt64
        let seek: UInt64
        var loading: Bool
        var held = false
        init(_ mount: UInt64, _ seek: UInt64, loading: Bool) {
            self.mount = mount
            self.seek = seek
            self.loading = loading
        }
    }
    private var refill: Refill?

    private var canRefill: Bool {
        guard refillVOD, hasFirstFrame, lastPaused == false, !viewerPaused,
              terminalMount != mount, ownsRefillSurface?() == true, permitsRefill?() == true else { return false }
        #if os(iOS) || os(tvOS)
        guard UIApplication.shared.applicationState == .active,
              !pictureInPicture.state.isActive, !pictureInPicture.state.isTransitioning else { return false }
        #endif
        #if os(tvOS)
        guard !displayHold.isHolding, pendingDisplayPause != true else { return false }
        #endif
        return true
    }

    /// A decoded-frame frontier or cached byte count does not prove a continuous playable range.
    private func refillReading() -> (range: ClosedRange<Double>, ahead: Double)? {
        guard canRefill, let player, !player.isSeeking, player.positionIsSettled, player.canSeek,
              let sample = player.playbackReadings, let start = sample["bufferStart"] as? Double,
              let end = sample["bufferEnd"] as? Double, let ahead = sample["contiguousBuffer"] as? Double else { return nil }
        let now = player.currentTime, duration = player.duration
        guard now.isFinite, duration.isFinite, duration - now > 8, start.isFinite, start >= 0,
              start <= now, end.isFinite, now < end, ahead.isFinite, ahead > 0 else { return nil }
        return (start...end, min(ahead, end - now))
    }

    @discardableResult
    private func retireRefill(clear: Bool = false) -> Bool {
        preSeekRange = nil
        observedStop = false
        guard let wait = refill else { return false }
        refill = nil
        if clear && wait.loading && !engineWaiting { publishBuffering(false) }
        return wait.held
    }

    /// A sound change rebuilds in the transport it finds, so our own wait ends before one is asked for.
    private func endRefillBeforeRebuild() {
        if retireRefill(clear: true), !viewerPaused, lastPaused == false { player?.play() }
    }

    private func refillIntent(paused: Bool) {
        viewerPaused = paused
        // If the SDK is already paused it need not echo the user's command.
        if retireRefill(clear: true), paused { emitPause(true) }
    }

    private func observeBuffering(_ waiting: Bool) {
        let recovered = observedStop
        engineWaiting = waiting
        observedStop = waiting && refill == nil && !awaitingSeekCompletion && !needsMotionAfterRefill
            && settledProgressPosition != nil && canRefill
        if let wait = refill {
            if waiting && !wait.loading {
                wait.loading = true
                publishBuffering(true)
            }
            return
        }
        if !waiting, recovered, canRefill, !awaitingSeekCompletion {
            queueRefill(loading: true)
        } else {
            publishBuffering(waiting)
        }
    }

    private func queueRefill(loading: Bool) {
        let wait = Refill(mount, seekRevision, loading: loading)
        refill = wait
        // Buffer notifications originate in the SDK's willSet. Never control transport from that stack.
        scheduleRefill(wait, at: .now())
    }

    private func scheduleRefill(_ wait: Refill, at time: DispatchTime) {
        DispatchQueue.main.asyncAfter(deadline: time) { [weak self, weak wait] in
            guard let self, let wait, self.refill === wait else { return }
            self.pollRefill(wait)
        }
    }

    private func pollRefill(_ wait: Refill) {
        guard ownsMount(wait.mount), terminalMount != wait.mount, ownsRefillSurface?() == true else {
            retireRefill()
            return
        }
        guard wait.seek == seekRevision, !awaitingSeekCompletion, !engineWaiting, DispatchTime.now() < wait.deadline,
              let sample = refillReading(), sample.ahead < 6 else {
            let resume = retireRefill(clear: true)
            if resume, ownsMount(wait.mount), terminalMount != wait.mount, ownsRefillSurface?() == true,
               !viewerPaused, lastPaused == false {
                player?.play()
            }
            return
        }
        if !wait.held {
            if !wait.loading {
                wait.loading = true
                publishBuffering(true)
            }
            guard refill === wait else { return }
            guard ownsMount(wait.mount), wait.seek == seekRevision, canRefill else {
                retireRefill(clear: ownsMount(wait.mount))
                return
            }
            wait.held = true
            needsMotionAfterRefill = true
            player?.pause()
        }
        if refill === wait { scheduleRefill(wait, at: min(wait.deadline, .now() + .milliseconds(100))) }
    }

    private var awaitingSeekCompletion = false
    private var speed = 1.0
    private var subtitleDelay = 0.0
    private var userVolume = 100.0
    private var isMuted = false
    private var lastPaused: Bool?
    #if os(tvOS)
    private let displayHold = TVDisplayPlaybackHold()
    private var displayOnDemand = false
    private var displayPlayDeferred = false
    // An explicit command can predate its bridge acknowledgement.
    private var pendingDisplayPause: Bool?
    #endif
    // The engine publishes changes only. A fast load can stay at false from
    // before the bridge was attached, while the player chrome starts at true.
    private var awaitingPlaybackMotion = true
    private var motionOrigin: Double?
    /// Position ticks count as settled only once this load has shown a frame and no seek is running. The
    /// engine's clock can sit on a resume or seek target before any frame, and the chrome treats a settled
    /// position above zero as "playback started", which retires its no-frame watchdogs.
    private var hasFirstFrame = false
    private var openingRemoteVOD = false

    /// Only consulted at the full start deadline. A probe can be blocked
    /// before the SDK has a route or even a byte counter. A known track,
    /// buffer or completed load still deserves the normal decoder fallback.
    var waitingForInitialMedia: Bool {
        guard openingRemoteVOD, !hasFirstFrame, ownsMount(mount), terminalMount != mount,
              let player, player.videoRoute == "none", !player.canSeek,
              player.duration == 0, player.bufferedPosition == 0,
              let readings = player.playbackReadings else { return false }
        for key in ["inputBytes", "sourceBytes", "cachedBytes", "contiguousBuffer"] {
            if let value = readings[key] as? NSNumber, value.doubleValue > 0 { return false }
        }
        // rangeConfirmed also describes the reset SDR state before the first byte.
        return readings["container"] == nil && readings["videoCodec"] == nil && readings["pixels"] == nil &&
            readings["audioID"] == nil
    }

    private var lastSeekable: Bool?
    /// One-shot: the next load mounts paused (the surface was asked to start paused).
    var holdsNextLoadPaused = false
    var nextAudioLanguages: [String]?
    var nextCacheHint: VortXAetherCacheHint?
    /// The local copy of the selected add-on subtitle, and the request allowed to replace it.
    private var sidecarFile: URL?
    private var sidecarFiles: Set<URL> = []
    private var sidecarRevision: UInt64 = 0
    private var localSubtitleTask: Task<Void, Never>?
    private var contributionLoad: SubtitlePoolClient.ContributionLoad?
    private var subtitlePublications: [Bool: AetherSubtitlePublication] = [:]
    private struct ExternalRecord {
        let source: PlayerLocalSubtitleSource
        let title: String
        let lang: String
        let owner: PlayerSubtitleAlignmentOwner?
        let credential: CredentialScopeRegistry.Capture
        let epoch: UUID
        let lifetime: SubtitlePoolClient.ContributionLoad
    }
    private var externalRecords: [Int: ExternalRecord] = [:]
    var contentIsDolbyVision = false
    var isFullPlayerPresentation = false
    private(set) var videoSizeMode = "fit"

    override init() {
        do {
            player = try AetherEngineLoader.makePlayer()
            startError = nil
        } catch {
            player = nil
            startError = error.localizedDescription
        }
        super.init()
        player?.installEngineLog? { @Sendable event in
            if VXProbe.enabled { VXProbe.log("aether", "stage=engine event=" + event) }
        }
    }

    private func emit(_ name: String, _ data: Any?) {
        guard let token = activeLoadToken else { return }
        playDelegate?.propertyChange(propertyName: name, data: data, loadToken: token)
    }

    // State arrives in the SDK's willSet. A synchronous fallback can stop the player
    // before the old setter finishes, overwriting its idle state. A failed load can
    // also report through both the state callback and its completion.
    private func scheduleTerminal(error: String? = nil) {
        let generation = mount
        guard terminalMount != generation else { return }
        terminalMount = generation
        cancelStepSeek()
        retireRefill()
        Task { @MainActor [weak self] in
            guard let self, ownsMount(generation) else { return }
            emit(error == nil ? MPVProperty.endFileEof : MPVProperty.endFileError, error)
        }
    }

    private func ownsMount(_ generation: UInt64) -> Bool {
        generation == mount && activeLoadToken != nil && nativeMediaAdmission?() != false
    }

    private func wire(generation: UInt64, input: URL) {
        guard let player else { return }
        #if os(tvOS)
        let supportsPictureInPicture = TVPictureInPictureInput.supports(input)
        #endif
        #if os(iOS) || os(tvOS)
        player.observePictureInPicture? { [weak self] opaque in
            guard let self, generation == mount else { return }
            #if os(tvOS)
            guard supportsPictureInPicture else { pictureInPicture.invalidate(); return }
            #endif
            guard ownsMount(generation), let controller = opaque as? AVPictureInPictureController else {
                pictureInPicture.invalidate()
                return
            }
            pictureInPicture.attach(controller) { [weak self] controller, active in
                guard let self, !active || ownsMount(generation) else { return false }
                return self.player?.setPictureInPictureActive?(active, controller: controller) == true
            }
        }
        #endif
        player.onState = { [weak self] (state: VortXAetherBridgeState, message: String?) in
            guard let self, ownsMount(generation) else { return }
            switch state {
            case .playing, .paused:
                if state == .paused, refill?.held == true { return }
                if audioCaptions?.phase == .loading { audioCaptions?.phase = .settled }
                restoreAudioCaptions()
                #if os(tvOS)
                if interceptDisplayTransport(paused: state == .paused, generation: generation) { return }
                #endif
                emitPause(state == .paused)
            case .ended: audioCaptions = nil; trace?.retire("ended"); scheduleTerminal()
            case .failed: audioCaptions = nil; trace?.retire("failed"); scheduleTerminal(error: message ?? "AetherEngine stopped")
            case .loading:
                motionOrigin = nil
                needsMotionAfterRefill = true // the first filling after a rebuild is no stall
                if !awaitingSeekCompletion, let last = settledProgressPosition, last > 1 { rebuiltFrom = last }
                // A same-mount audio rebuild can inherit our pause. Keep its
                // bounded poll alive to restore play outside this callback.
                if refill?.held != true { retireRefill() }
                audioCaptions?.phase = .loading; trace?.retire("reload")
            case .idle, .seeking: motionOrigin = nil
            }
        }
        player.onFirstFrame = { [weak self] in
            guard let self, ownsMount(generation) else { return }
            hasFirstFrame = true
            trace?.firstFrame(route: self.player?.videoRoute ?? "")
            if terminalMount != generation, let current = self.player {
                trace?.samplePicture(current)
                trace?.sampleCache(current)
            }
        }
        player.onTime = { [weak self] (seconds: Double) in
            guard let self, ownsMount(generation) else { return }
            if let trace, terminalMount != generation, !awaitingSeekCompletion, let current = self.player {
                trace.samplePicture(current)
                trace.sampleCache(current)
            }
            publishTime(seconds)
        }
        player.onDuration = { [weak self] (seconds: Double) in
            guard let self, ownsMount(generation), seconds.isFinite, seconds > 0 else { return }
            emit(MPVProperty.duration, seconds)
            if ownsMount(generation) { emitSeekability() }
        }
        player.onBuffering = { [weak self] (buffering: Bool) in
            guard let self, ownsMount(generation) else { return }
            observeBuffering(buffering)
        }
        player.onBufferedPosition = { [weak self] (seconds: Double) in
            guard let self, ownsMount(generation), seconds.isFinite else { return }
            emit(MPVProperty.demuxerCacheTime, seconds)
        }
        player.onTracksChanged = { [weak self] in
            guard let self, ownsMount(generation) else { return }
            restoreAudioCaptions()
            emit(MPVProperty.trackList, nil)
        }
        player.onSubtitleText = { [weak self] (text: String?) in
            guard let self, ownsMount(generation), subtitlePublications[false]?.isRevoked != true else { return }
            subtitleOverlay.setText(text)
        }
    }

    private func publishBuffering(_ waiting: Bool) {
        if !waiting { engineWaiting = false; observedStop = false }
        motionOrigin = nil
        awaitingPlaybackMotion = waiting
        trace?.buffering(waiting)
        if let player { trace?.sampleCache(player, waiting: waiting) }
        VXProbeState.shared.setPlayer(engine: "aether", buffering: waiting)
        emit(MPVProperty.pausedForCache, waiting)
    }

    private func publishTime(_ seconds: Double) {
        if let wait = refill, wait.held, wait.seek == seekRevision { return }
        guard let token = activeLoadToken, seconds.isFinite, seconds >= 0 else { return }
        if rebuiltFrom != nil {
            if seconds < 0.05 { return }
            if player?.positionIsSettled == true { rebuiltFrom = nil }
        }
        let generation = mount
        emitSeekability()
        guard generation == mount else { return }
        let settled = hasFirstFrame && !awaitingSeekCompletion && player?.positionIsSettled == true
        if awaitingPlaybackMotion && refill == nil {
            if settled, lastPaused == false, terminalMount != generation {
                if let origin = motionOrigin, seconds >= origin, seconds - origin <= 3 {
                    // Accumulate small clock ticks. A single resume/seek position
                    // or an unmoving clock must never dismiss a real wait.
                    if seconds - origin >= 0.08 {
                        VXProbe.log("aether", "stage=buffer-cleared reason=settled-motion")
                        publishBuffering(false)
                        guard ownsMount(generation) else { return }
                    }
                } else {
                    motionOrigin = seconds
                }
            } else {
                motionOrigin = nil
            }
        }
        if settled {
            stepPreviewTarget = nil
            if needsMotionAfterRefill, let last = settledProgressPosition, seconds > last, seconds - last <= 3 {
                needsMotionAfterRefill = false
            }
            settledProgressPosition = seconds
            if let range = preSeekRange {
                preSeekRange = nil
                if !range.contains(seconds), canRefill, refill == nil {
                    if engineWaiting { observedStop = true }
                    else { queueRefill(loading: false) }
                }
            }
            if lastPaused == false { trace?.advancing(seconds) }
            if seconds < Double(Int.max) {
                let duration = player?.duration ?? 0
                let length = duration.isFinite && duration > 0 && duration < Double(Int.max) ? Int(duration) : nil
                VXProbeState.shared.setPlayer(pos: Int(seconds), dur: length, engine: "aether")
            }
        }
        playDelegate?.propertyChange(propertyName: MPVProperty.timePos,
            data: PlayerTimePositionEvent(seconds: seconds, loadToken: token, positionSettled: settled),
            loadToken: token)
    }

    private func emitSeekability() {
        guard activeLoadToken != nil else { return }
        let seekable = player?.canSeek ?? false
        guard seekable != lastSeekable else { return }
        lastSeekable = seekable
        emit(MPVProperty.seekable, seekable)
    }

    private func emitPause(_ paused: Bool) {
        guard paused != lastPaused else { return }
        lastPaused = paused
        VXProbeState.shared.setPlayer(state: paused ? "paused" : "playing", engine: "aether")
        motionOrigin = nil
        emit(MPVProperty.pause, paused)
    }

    // MARK: Loading and transport

    var nextNativeMediaAdmission: (@Sendable () -> Bool)?
    private var nativeMediaAdmission: (@Sendable () -> Bool)?

    @discardableResult
    func loadFile(_ url: URL, headers: [String: String]?, live: Bool, audioSidecar: URL?,
                  reusing loadToken: PlayerLoadToken?) -> PlayerLoadToken {
        let admission = nextNativeMediaAdmission
        nextNativeMediaAdmission = nil
        let languages = nextAudioLanguages ?? []
        let cache = nextCacheHint
        nextAudioLanguages = nil
        nextCacheHint = nil
        let audioOwner = nextAudioRecoveryOwner
        nextAudioRecoveryOwner = nil
        guard admission?() != false else { return PlayerLoadToken() }
        #if os(iOS)
        setPictureZoom(1)
        #endif
        let token = loadToken ?? PlayerLoadToken()
        let recoversAudio = activeLoadToken.map { $0 == token || $0 == audioOwner } ?? false
        let retryDelay = recoversAudio ? issuedAudioDelay : nil
        // Configuration belongs to this issue, including an issue that cannot start.
        let start = !live && resumeOriginSeconds > 0 ? NSNumber(value: resumeOriginSeconds) : nil
        resumeOriginSeconds = 0
        let autoplay = !holdsNextLoadPaused
        holdsNextLoadPaused = false
        #if os(tvOS)
        displayHold.invalidate()
        displayOnDemand = !live
        displayPlayDeferred = false
        pendingDisplayPause = autoplay ? nil : true
        #endif
        mount &+= 1
        #if os(iOS) || os(tvOS)
        pictureInPicture.invalidate()
        #endif
        trace?.retire("retired"); trace = nil; pendingInput = nil
        let generation = mount
        // A retry may retain its logical token, but never an older subtitle request.
        retireAllSubtitlePublications()
        contributionLoad?.retire(); contributionLoad = nil
        localSubtitleTask?.cancel(); localSubtitleTask = nil
        activeLoadToken = nil
        sidecarRevision &+= 1
        player?.cancelLoad()
        replaceSidecarFile(with: nil); externalRecords.removeAll()
        activeLoadToken = token
        openingRemoteVOD = false
        refillVOD = !live && cache != nil
        viewerPaused = !autoplay
        needsMotionAfterRefill = false
        engineWaiting = false
        #if os(iOS) || os(tvOS)
        continuityOrigin = nil
        if url.scheme == "http", url.host == "127.0.0.1", let port = url.port {
            continuityOrigin = URL(string: "http://127.0.0.1:\(port)")
        }
        #endif
        nativeMediaAdmission = admission
        loadedResumeOriginSeconds = nil
        settledProgressPosition = nil
        rebuiltFrom = nil
        seekRevision &+= 1
        awaitingSeekCompletion = false
        contributionLoad = .init(token: token)
        lastPaused = nil
        awaitingPlaybackMotion = true
        motionOrigin = nil
        hasFirstFrame = false
        lastSeekable = nil
        subtitleOverlay.setText(nil)
        guard let player else {
            scheduleTerminal(error: startError ?? "AetherEngine could not start")
            return token
        }
        guard audioSidecar == nil else {
            // A separate audio URL needs libmpv; report it so the chrome's failure handling can move on.
            scheduleTerminal(error: String(localized: "AetherEngine can't play a source with separate audio. Choose VortX Player for this source."))
            return token
        }
        if VXProbe.enabled { trace = AetherPlaybackTrace(atLoad: true) }
        wire(generation: generation, input: url)
        loadedResumeOriginSeconds = start?.doubleValue ?? 0
        player.keepsPlayingInBackground = Self.keepsPlayingInBackground
        if let admission {
            guard let authorise = player.authoriseNextLoad else {
                scheduleTerminal(error: String(localized: "This source needs a fresh player."))
                return token
            }
            authorise(admission)
        }
        // A fresh load resets the options. Supply the offset at opening so a retry needs no extra seek.
        if !live, audioDelayAtOpen != nil, let prepare = player.prepareAudioDelayForNextLoad {
            prepare { [weak self] in
                guard let self, activeLoadToken == token, let seconds = audioDelayAtOpen?(),
                      seconds.isFinite, (-2...2).contains(seconds) else { return 0 }
                return seconds
            }
        } else if let request = retryDelay, let current = request.current, current(),
           let prepare = player.prepareAudioDelayForNextLoad {
            issuedAudioDelay = request
            prepare { [weak self] in
                guard self?.activeLoadToken == token, current() else { return 0 }
                return request.seconds
            }
        }
        player.prepareAudioLanguagesForNextLoad?(languages)
        if let cache {
            player.prepareVODForNextLoad?(cache.bytes.map { NSNumber(value: $0) }, seconds: cache.seconds.map { NSNumber(value: $0) },
                                         disc: cache.disc, dolbyVision: cache.dolbyVision, dualDisk: cache.dualDisk)
        }
        VXProbeState.shared.setPlayer(state: "buffering", pos: 0, dur: 0, source: "-", engine: "aether", buffering: false)
        openingRemoteVOD = !live && (url.scheme == "https" || url.scheme == "http")
        player.load(url: url, headers: headers, live: live, startPosition: start, autoplay: autoplay) { [weak self] (error: NSError?) in
            guard let self, ownsMount(generation), terminalMount != generation else { return }
            openingRemoteVOD = false
            guard let error else {
                emitSeekability()
                if ownsMount(generation) { self.player?.setRate(speed) }
                return
            }
            if error.domain == VortXAetherBridgeErrorDomain, error.code == VortXAetherBridgeErrorCode.cancelled.rawValue {
                return
            }
            scheduleTerminal(error: error.localizedDescription)
        }
        return token
    }

    /// What AetherEngine may do once the app leaves the foreground. The engine's own default is on, and since
    /// 7.69.1 that also keeps a native iOS video's sound going (AE#1080). iOS follows the viewer's "Keep playing
    /// in background" choice instead, as the libmpv and AVPlayer lanes do. The choice exists only on iOS and
    /// syncs to every device, so tvOS and macOS keep the engine default, as before.
    static var keepsPlayingInBackground: Bool {
        #if os(iOS)
        return PlaybackSettings.keepPlayingInBackground
        #else
        return true
        #endif
    }

    func invalidateLoadToken() {
        #if os(tvOS)
        displayHold.invalidate()
        #endif
        mount &+= 1
        #if os(iOS) || os(tvOS)
        pictureInPicture.invalidate()
        #endif
        trace?.retire("retired"); trace = nil; pendingInput = nil
        retireAllSubtitlePublications()
        contributionLoad?.retire(); contributionLoad = nil
        localSubtitleTask?.cancel(); localSubtitleTask = nil
        activeLoadToken = nil
        nativeMediaAdmission = nil
        loadedResumeOriginSeconds = nil
        settledProgressPosition = nil
        rebuiltFrom = nil
        seekRevision &+= 1
        awaitingSeekCompletion = false
        sidecarRevision &+= 1
        player?.cancelLoad()
        replaceSidecarFile(with: nil); externalRecords.removeAll()
        subtitleOverlay.setText(nil)
    }

    func configureResumeOrigin(seconds: Double) {
        resumeOriginSeconds = seconds.isFinite ? max(0, seconds) : 0
    }

    func ownsLoadResumeOrigin(seconds: Double) -> Bool {
        guard activeLoadToken != nil, seconds.isFinite, seconds >= 0 else { return false }
        return loadedResumeOriginSeconds == seconds
    }

    func admittedProgressPosition(_ requested: Double, owner: PlayerLoadToken?) -> Double? {
        guard let owner, owner == activeLoadToken else { return nil }
        return settledProgressPosition
    }

    func play() {
        refillIntent(paused: false)
        #if os(tvOS)
        pendingDisplayPause = false
        if displayHold.updateIntent(paused: false) {
            displayPlayDeferred = true
            emitPause(false)
            return
        }
        #endif
        player?.play()
    }
    func pause() {
        refillIntent(paused: true)
        #if os(tvOS)
        pendingDisplayPause = true
        if displayHold.updateIntent(paused: true) { emitPause(true) }
        #endif
        player?.pause()
    }
    func togglePause() {
        #if os(tvOS)
        if let paused = displayHold.requestedPause ?? pendingDisplayPause {
            paused ? play() : pause()
            return
        }
        #endif
        lastPaused == true ? play() : pause()
    }
    func seek(to seconds: Double) { seek(to: seconds, exact: false) }
    /// A skip past an intro or credits, or a chapter jump: lands on the boundary itself even on the AV1
    /// software route, where an ordinary seek lands on a nearby keyframe.
    func seekExactly(to seconds: Double) { seek(to: seconds, exact: true) }
    /// Only the solo player's step controls opt in. The host already accumulated and clamped the target.
    func seekStep(to seconds: Double) {
        noteSeekInput("relative", since: DispatchTime.now().uptimeNanoseconds)
        seek(to: seconds, exact: false, joiningSteps: true)
    }

    private func seek(to seconds: Double, exact: Bool, joiningSteps: Bool = false) {
        let input = pendingInput
        pendingInput = nil
        guard seconds.isFinite, player != nil, ownsMount(mount) else { return }
        cancelStepSeek()
        // Fence immediately, before the bridge's queued seek enters the engine. A preceding
        // clock publication cannot consume a manual seek's pending progress receipt.
        loadedResumeOriginSeconds = nil
        seekRevision &+= 1
        awaitingSeekCompletion = true
        motionOrigin = nil
        preSeekRange = nil
        observedStop = false
        if let wait = refill { scheduleRefill(wait, at: .now()) }
        guard joiningSteps else {
            sendSeek(to: seconds, exact: exact, input: input)
            return
        }
        let generation = mount, revision = seekRevision
        stepPreviewTarget = seconds
        stepSeekTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            guard let self, seekRevision == revision, ownsMount(generation), terminalMount != generation else { return }
            stepSeekTask = nil
            sendSeek(to: seconds, exact: false, input: input)
        }
    }

    private func sendSeek(to seconds: Double, exact: Bool, input: AetherPlaybackTrace.Input?) {
        guard let player, let token = activeLoadToken else { return }
        rebuiltFrom = nil
        let admission = nativeMediaAdmission
        let revision = seekRevision
        if refill == nil, !engineWaiting, input?.reason.hasPrefix("watch-party") != true,
           let sample = refillReading(), !sample.range.contains(max(0, seconds)) {
            preSeekRange = sample.range
        }
        let complete: () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                // The wrapper settles its @Published mutation on the next actor turn.
                await Task.yield()
                guard let self, activeLoadToken == token, seekRevision == revision, admission?() != false else { return }
                let landing = player.currentTime
                // A revoked bridge returns a neutral clock. Never publish that
                // value as a real seek result after the controller's actor hop.
                guard activeLoadToken == token, seekRevision == revision, admission?() != false else { return }
                awaitingSeekCompletion = false
                // Completion alone is not landing: publishTime still requires the wrapper's
                // explicit outcome/readiness verdict; a stalled/superseded seek stays unsettled.
                publishTime(landing)
            }
        }
        let target = max(0, seconds)
        if VXProbe.enabled, let report = player.seekReporting {
            let generation = mount
            if trace == nil { trace = AetherPlaybackTrace(atLoad: false) }
            trace?.issue(revision, input: input, exact: exact, target: target, frontier: player.bufferedPosition)
            report(target, exact, { [weak self] phase, sought, rendered in
                guard let self, ownsMount(generation), seekRevision == revision else { return }
                trace?.observe(phase, target: sought, rendered: rendered)
            }, complete)
        } else {
            trace?.retire("unobserved")
            player.seek(to: target, exact: exact, completion: complete)
        }
    }
    func seek(by seconds: Double) {
        noteSeekInput("relative", since: DispatchTime.now().uptimeNanoseconds)
        seek(to: playbackPositionSeconds + seconds)
    }
    func setSpeed(_ speed: Double) {
        self.speed = speed
        player?.setRate(speed)
        emit(MPVProperty.speed, speed)
    }
    func stop() {
        #if os(tvOS)
        displayHold.invalidate()
        #endif
        mount &+= 1
        #if os(iOS) || os(tvOS)
        pictureInPicture.invalidate()
        #endif
        trace?.retire("retired"); trace = nil; pendingInput = nil
        retireAllSubtitlePublications()
        contributionLoad?.retire(); contributionLoad = nil
        localSubtitleTask?.cancel(); localSubtitleTask = nil
        // Retire callback authority before synchronous engine teardown can publish.
        activeLoadToken = nil
        sidecarRevision &+= 1
        player?.stop()
        hasFirstFrame = false
        loadedResumeOriginSeconds = nil
        settledProgressPosition = nil
        rebuiltFrom = nil
        seekRevision &+= 1
        awaitingSeekCompletion = false
        resumeOriginSeconds = 0
        holdsNextLoadPaused = false
        replaceSidecarFile(with: nil); externalRecords.removeAll()
        subtitleOverlay.setText(nil)
    }

    #if os(iOS)
    func setPictureZoom(_ scale: CGFloat) {
        guard let video = player?.view, scale.isFinite, (1...3).contains(scale) else { return }
        video.transform = CGAffineTransform(scaleX: scale, y: scale)
    }
    #endif

    func setVideoSize(_ mode: String) {
        videoSizeMode = mode
        UserDefaults.standard.set(mode, forKey: "stremiox.videoSize")
        player?.setVideoSize(mode)
    }

    // MARK: Tracks and subtitles

    /// One engine track, read from the bridge's plain dictionary.
    private struct Track: Equatable {
        let id: Int
        let title: String
        let language: String
        let codec: String
        let channels: Int
        let isForced: Bool

        init?(_ values: [String: Any]) {
            guard let id = values[VortXAetherBridgeTrackKey.id] as? Int else { return nil }
            self.id = id
            title = values[VortXAetherBridgeTrackKey.title] as? String ?? ""
            language = values[VortXAetherBridgeTrackKey.language] as? String ?? ""
            codec = values[VortXAetherBridgeTrackKey.codec] as? String ?? ""
            channels = values[VortXAetherBridgeTrackKey.channels] as? Int ?? 0
            isForced = values[VortXAetherBridgeTrackKey.isForced] as? Bool ?? false
        }

        var displayTitle: String {
            if !title.isEmpty { return title }
            if !language.isEmpty { return language }
            return codec.uppercased()
        }
    }

    private var audioTracks: [Track] { (player?.audioTracks ?? []).compactMap(Track.init) }
    private var subtitleTracks: [Track] { (player?.subtitleTracks ?? []).compactMap(Track.init) }

    func tracks(ofType type: String) -> [MPVTrack] {
        switch type {
        case "audio":
            let active = player?.activeAudioTrackID?.intValue
            return audioTracks.map { track in
                MPVTrack(id: track.id, type: "audio", title: track.displayTitle, lang: track.language,
                         selected: track.id == active, forced: track.isForced)
            }
        case "sub":
            let active = player?.activeSubtitleTrackID?.intValue
            return subtitleTracks.map { track in
                MPVTrack(id: track.id, type: "sub", title: track.displayTitle, lang: track.language,
                         selected: track.id == active, forced: track.isForced,
                         unavailableReason: track.codec.lowercased() == "xsub"
                            ? String(localized: "This subtitle format is unavailable in AetherEngine") : nil,
                         isAddedSubtitle: externalRecords[track.id] != nil, subtitleCodec: track.codec)
            }
        default:
            return []
        }
    }

    // An audio switch can rebuild the same source. Keep both choices, including an explicit Off,
    // until the requested audio and the original caption identities are present together.
    private struct AudioCaptions {
        var audio: Int
        let revision: UInt64
        let primary: Track?
        let secondary: Track?
        let credential: CredentialScopeRegistry.Capture
        let epoch: UUID
        enum Phase { case requested, loading, settled }
        var phase: Phase = .requested
    }
    private var audioCaptions: AudioCaptions?

    func setAudioTrack(_ id: Int) {
        guard let player, ownsMount(mount), player.activeAudioTrackID?.intValue != id else { return }
        if audioCaptions?.revision == sidecarRevision {
            audioCaptions?.audio = id
        } else {
            audioCaptions = nil
            let inventory = subtitleTracks
            let primary = inventory.first { $0.id == primarySubtitleID }
            let secondary = inventory.first { $0.id == secondarySubtitleID }
            if localSubtitleTask == nil, !inventory.isEmpty,
               primary != nil || primarySubtitleID < 0, secondary != nil || secondarySubtitleID < 0,
               let epoch = LegacyWatchOwnership.captureApplicationEpoch() {
                audioCaptions = .init(audio: id, revision: sidecarRevision, primary: primary, secondary: secondary,
                                      credential: CredentialScopeRegistry.shared.capture(), epoch: epoch)
            }
        }
        endRefillBeforeRebuild()
        player.selectAudioTrack(id: id)
        restoreAudioCaptions()
    }

    private func restoreAudioCaptions() {
        guard let hold = audioCaptions, let player else { return }
        guard hold.revision == sidecarRevision, ownsMount(mount), localSubtitleTask == nil,
              CredentialScopeRegistry.shared.isCurrent(hold.credential),
              LegacyWatchOwnership.applicationEpochIsCurrent(hold.epoch) else {
            audioCaptions = nil
            return
        }
        guard hold.phase != .loading, player.activeAudioTrackID?.intValue == hold.audio else { return }
        let inventory = subtitleTracks
        guard hold.primary.map(inventory.contains) ?? true, hold.secondary.map(inventory.contains) ?? true else { return }
        let primaryChanged = primarySubtitleID != (hold.primary?.id ?? -1)
        let secondaryChanged = secondarySubtitleID != (hold.secondary?.id ?? -1)
        // A changed audio index can be published BEFORE the same-source reload starts. Keep an
        // unchanged choice through that acknowledgement, including when both channels were Off.
        guard primaryChanged || secondaryChanged || hold.phase == .settled else { return }
        audioCaptions = nil
        func restore(_ track: Track, secondary: Bool) {
            guard hold.revision == sidecarRevision, ownsMount(mount),
                  CredentialScopeRegistry.shared.isCurrent(hold.credential),
                  LegacyWatchOwnership.applicationEpochIsCurrent(hold.epoch) else { return }
            var lease: CredentialPublicationOutbox.SubtitleEffectLease?
            defer { if let lease { CredentialPublicationOutbox.endSubtitleEffect(lease) } }
            if let record = externalRecords[track.id] {
                guard let publication = subtitlePublications[secondary], !publication.isRevoked,
                      record.source.permitsUse(), record.lifetime.isCurrent,
                      record.credential == hold.credential, record.epoch == hold.epoch else { return }
                if let owner = record.owner {
                    guard owner.account == record.credential, owner.applicationEpoch == record.epoch,
                          let effect = CredentialPublicationOutbox.tryBeginSubtitleEffect(owner.mount) else { return }
                    lease = effect
                    guard !publication.isRevoked else { return }
                }
            } else if track.id >= 100_000 { return }
            if secondary { player.selectSecondarySubtitleTrack(id: track.id) }
            else { player.selectSubtitleTrack(id: track.id) }
        }
        if secondaryChanged && secondarySubtitleID >= 0 { player.clearSecondarySubtitle() }
        if primaryChanged, hold.revision == sidecarRevision, ownsMount(mount) {
            if let primary = hold.primary { restore(primary, secondary: false) }
            else { player.clearSubtitle() }
        }
        if secondaryChanged, let secondary = hold.secondary { restore(secondary, secondary: true) }
    }

    func setSubtitleTrack(_ id: Int) {
        let originalRecord = externalRecords[id]
        if id >= 0, id == secondarySubtitleID { retireSubtitlePublication(secondary: true); player?.clearSecondarySubtitle() }
        if let originalRecord { selectStoredExternal(originalRecord, secondary: false); return }
        guard id < 100_000 else { return } // Unknown native external ID grants no file-reopen authority.
        // A manual Off/embedded pick supersedes any still-downloading add-on file.
        retireSubtitlePublication(secondary: false)
        sidecarRevision &+= 1
        localSubtitleTask?.cancel(); localSubtitleTask = nil
        if id < 0 { player?.clearSubtitle() } else { player?.selectSubtitleTrack(id: id) }
    }
    var mountedCaptionURLs: Set<String> {
        Set(subtitleTracks.compactMap { track in
            guard let record = externalRecords[track.id], record.source.permitsUse(), record.lifetime.isCurrent,
                  CredentialScopeRegistry.shared.isCurrent(record.credential),
                  LegacyWatchOwnership.applicationEpochIsCurrent(record.epoch) else { return nil }
            return record.source.identityURL.absoluteString
        })
    }

    var currentExternalSubtitle: (url: String, title: String, lang: String)? {
        guard let record = externalRecords[primarySubtitleID], record.source.permitsUse(),
              record.lifetime.isCurrent, CredentialScopeRegistry.shared.isCurrent(record.credential),
              LegacyWatchOwnership.applicationEpochIsCurrent(record.epoch) else { return nil }
        return (record.source.identityURL.absoluteString, record.title, record.lang)
    }
    var supportsSecondarySubtitles: Bool { player != nil }
    var primarySubtitleID: Int { player?.activeSubtitleTrackID?.intValue ?? -1 }
    var secondarySubtitleID: Int { player?.activeSecondarySubtitleTrackID?.intValue ?? -1 }
    func setSecondarySubtitleTrack(_ id: Int) {
        guard id < 0 || id != primarySubtitleID else { return }
        if let record = externalRecords[id] { selectStoredExternal(record, secondary: true); return }
        guard id < 100_000 else { return }
        retireSubtitlePublication(secondary: true)
        sidecarRevision &+= 1
        localSubtitleTask?.cancel(); localSubtitleTask = nil
        if id < 0 { player?.clearSecondarySubtitle() } else { player?.selectSecondarySubtitleTrack(id: id) }
    }
    var subtitleAlignmentRevision: UInt64? { activeLoadToken == nil ? nil : sidecarRevision }
    func captureSubtitleContributionLoad(for token: PlayerLoadToken) -> SubtitlePoolClient.ContributionLoad? {
        guard activeLoadToken == token, let original = contributionLoad,
              original.token == token, original.isCurrent else { return nil }
        return original
    }
    func cancelAutomaticSubtitleAlignment(ifRequestGeneration request: UInt64) {
        guard sidecarRevision == request else { return }
        sidecarRevision &+= 1
        localSubtitleTask?.cancel(); localSubtitleTask = nil
        player?.cancelSubtitlePreparation()
    }
    func selectLocalExternalSubtitleAutomatically(_ source: PlayerLocalSubtitleSource,
        title: String, lang: String, owner: PlayerSubtitleAlignmentOwner?,
        expectedLoad: PlayerLoadToken, expectedRevision: UInt64,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void) -> UInt64? {
        selectLocalSubtitle(source, title: title, lang: lang, owner: owner, expectedLoad: expectedLoad,
            expectedRevision: expectedRevision, secondary: false, completion: completion)
    }
    private func selectStoredExternal(_ record: ExternalRecord, secondary: Bool) {
        guard record.source.permitsUse(), record.lifetime.isCurrent,
              CredentialScopeRegistry.shared.isCurrent(record.credential),
              LegacyWatchOwnership.applicationEpochIsCurrent(record.epoch),
              let load = activeLoadToken else { return }
        _ = selectLocalSubtitle(record.source, title: record.title, lang: record.lang, owner: record.owner,
            expectedLoad: load, expectedRevision: sidecarRevision, secondary: secondary) { _ in }
    }
    private func selectLocalSubtitle(_ source: PlayerLocalSubtitleSource,
        title: String, lang: String, owner: PlayerSubtitleAlignmentOwner?,
        expectedLoad: PlayerLoadToken, expectedRevision: UInt64, secondary: Bool,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void) -> UInt64? {
        guard let player, source.permitsUse(), activeLoadToken == expectedLoad,
              sidecarRevision == expectedRevision,
              let lifetime = captureSubtitleContributionLoad(for: expectedLoad) else {
            completion(.superseded); return nil
        }
        retireSubtitlePublication(secondary: secondary)
        sidecarRevision &+= 1
        localSubtitleTask?.cancel()
        player.cancelSubtitlePreparation()
        let request = sidecarRevision
        let credential = CredentialScopeRegistry.shared.capture()
        guard let applicationEpoch = LegacyWatchOwnership.captureApplicationEpoch() else {
            completion(.superseded); return nil
        }
        localSubtitleTask = Task { @MainActor [weak self] in
            let prepared = await Task.detached(priority: .utility) { source.preparedNativeSubtitle() }.value
            guard let self, !Task.isCancelled, activeLoadToken == expectedLoad,
                  sidecarRevision == request, lifetime.isCurrent, source.permitsUse() else {
                completion(.superseded); return
            }
            guard self.sidecarFiles.count < 16, let prepared,
                  let file = Self.writeSidecar(prepared.data,
                    remote: URL(fileURLWithPath: "subtitle." + prepared.format)) else {
                completion(.failed); return
            }
            var effect: CredentialPublicationOutbox.SubtitleEffectLease?
            var commitWasAdmitted = false
            var committedTrackID: Int?
            let publication = AetherSubtitlePublication { [weak self] original in
                guard let self, self.subtitlePublications[secondary] === original else { return }
                self.subtitlePublications[secondary] = nil
                if self.sidecarRevision == request {
                    self.sidecarRevision &+= 1
                    self.localSubtitleTask?.cancel(); self.localSubtitleTask = nil
                    self.player?.cancelSubtitlePreparation()
                }
                guard commitWasAdmitted else { return }
                if let id = committedTrackID {
                    self.player?.removeExternalSubtitleTrack(id: id)
                    self.externalRecords[id] = nil
                }
                self.sidecarFiles.remove(file)
                try? FileManager.default.removeItem(at: file)
                // Removing the exact registered ID already clears its native channel. A generic
                // bridge clear here would cancel a newer preparation on the other channel.
                if !secondary { self.subtitleOverlay.setText(nil) }
            }
            self.subtitlePublications[secondary] = publication
            guard let epochObservation = LegacyWatchOwnership.observeSubtitleRendererRetirement(
                ifCurrent: applicationEpoch, retire: { _ = publication.revoke() }) else {
                publication.finishPreparation(); publication.close()
                try? FileManager.default.removeItem(at: file); completion(.superseded); return
            }
            publication.observeEpoch(epochObservation)
            if let owner {
                guard owner.account == credential, owner.applicationEpoch == applicationEpoch,
                      let admission = CredentialPublicationOutbox.tryBeginSubtitleEffect(owner.mount) else {
                    publication.finishPreparation(); publication.close()
                    try? FileManager.default.removeItem(at: file); completion(.superseded); return
                }
                let registration = CredentialPublicationOutbox.registerSubtitleRenderer(admission,
                    revoke: { publication.revoke() })
                let installed = registration.map(publication.install) ?? false
                CredentialPublicationOutbox.endSubtitleEffect(admission)
                guard installed, !publication.isRevoked else {
                    publication.finishPreparation(); publication.close()
                    try? FileManager.default.removeItem(at: file); completion(.superseded); return
                }
            }
            let permitsPreparation: @MainActor () -> Bool = { [weak self] in
                guard let self else { return false }
                return self.activeLoadToken == expectedLoad && self.sidecarRevision == request
                    && lifetime.isCurrent && source.permitsUse() && !publication.isRevoked
                    && CredentialScopeRegistry.shared.isCurrent(credential)
                    && LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch)
            }
            player.selectLocalSubtitle(url: file, title: title, lang: lang, secondary: secondary,
                permitsPreparation: permitsPreparation, permitsCommit: { [weak self] in
                guard let self else { return false }
                guard self.activeLoadToken == expectedLoad && self.sidecarRevision == request,
                      lifetime.isCurrent, source.permitsUse(), !publication.isRevoked,
                      CredentialScopeRegistry.shared.isCurrent(credential),
                      LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch) else { return false }
                if let owner {
                    guard owner.account == credential, owner.applicationEpoch == applicationEpoch,
                          let lease = CredentialPublicationOutbox.tryBeginSubtitleEffect(owner.mount) else { return false }
                    effect = lease
                    guard !publication.isRevoked else {
                        effect = nil; CredentialPublicationOutbox.endSubtitleEffect(lease); return false
                    }
                }
                commitWasAdmitted = true
                return true
            }, committedTrack: { [weak self] id in
                guard let self else { return }
                committedTrackID = id
                self.replaceSidecarFile(with: file)
                self.externalRecords[id] = .init(source: source, title: title, lang: lang, owner: owner,
                    credential: credential, epoch: applicationEpoch, lifetime: lifetime)
            }, finishedCommit: {
                if let lease = effect { effect = nil; CredentialPublicationOutbox.endSubtitleEffect(lease) }
            }) { [weak self] success in
                // The underlying await has returned, so its prepared handle/decoder has retired.
                publication.finishPreparation()
                guard let self, self.activeLoadToken == expectedLoad,
                      self.sidecarRevision == request, lifetime.isCurrent, source.permitsUse(),
                      !publication.isRevoked, CredentialScopeRegistry.shared.isCurrent(credential),
                      LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch) else {
                    publication.close()
                    try? FileManager.default.removeItem(at: file)
                    completion(.superseded); return
                }
                self.localSubtitleTask = nil
                if success {
                    completion(.selectedWithoutAlignment)
                } else {
                    publication.close()
                    try? FileManager.default.removeItem(at: file)
                    completion(.failed)
                }
            }
        }
        return request
    }
    func isDownloadSubtitle(track: Int, file: URL) -> Bool {
        externalRecords[track]?.source.identityURL == file
    }

    func withdrawExpiredDownloadSubtitle(load: PlayerLoadToken, file: URL) {
        guard activeLoadToken == load else { return }
        for (id, record) in externalRecords where record.source.identityURL == file && !record.source.permitsUse() {
            let drawn = primarySubtitleID == id
            externalRecords[id] = nil
            player?.removeExternalSubtitleTrack(id: id)
            if drawn { subtitleOverlay.setText(nil) }
        }
    }

    private func retireSubtitlePublication(secondary: Bool) {
        audioCaptions = nil
        let original = subtitlePublications[secondary]
        original?.close()
        if subtitlePublications[secondary] === original { subtitlePublications[secondary] = nil }
    }
    private func retireAllSubtitlePublications() {
        retireSubtitlePublication(secondary: false)
        retireSubtitlePublication(secondary: true)
    }
    /// Add-on subtitles download through the shared pinned transport, like the other lanes: HTTPS only, the
    /// connected address vetted, no redirects, size-capped. The engine opens only the local copy, never the
    /// add-on's URL, so its own fetcher never reaches an address the policy refused.
    func addExternalSubtitle(url: String, title: String, lang: String,
                             timeout: TimeInterval, completion: ((Bool) -> Void)?) {
        sidecarRevision &+= 1
        let revision = sidecarRevision
        guard let remote = URL(string: url), let token = activeLoadToken, player != nil else { completion?(false); return }
        let finish: @MainActor @Sendable (Bool) -> Void = { ok in completion?(ok) }
        SubtitleFileFetcher.fetch(remote, timeout: timeout) { [weak self] data in
            let file = data.flatMap { Self.writeSidecar($0, remote: remote) }
            Task { @MainActor in
                guard let self, let file, self.activeLoadToken == token, self.sidecarRevision == revision else {
                    if let file { try? FileManager.default.removeItem(at: file) }
                    finish(false)
                    return
                }
                self.replaceSidecarFile(with: file)
                self.audioCaptions = nil
                self.player?.selectSidecarSubtitle(url: file, headers: nil)
                finish(true)
            }
        }
    }

    private func replaceSidecarFile(with file: URL?) {
        // Native external track IDs remain selectable for this physical load. Keep their
        // authorized files until load retirement rather than deleting the preceding track's input.
        if let file { sidecarFiles.insert(file) }
        else {
            sidecarFiles.forEach { try? FileManager.default.removeItem(at: $0) }
            sidecarFiles.removeAll()
        }
        sidecarFile = file
    }

    /// The fetched bytes as a temporary file the engine can open, keeping the add-on's extension when it
    /// names a subtitle format (the engine also probes the content).
    nonisolated private static func writeSidecar(_ data: Data, remote: URL) -> URL? {
        let known: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "sup"]
        let pathExtension = remote.pathExtension.lowercased()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aether-subtitles", isDirectory: true)
        let file = directory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(known.contains(pathExtension) ? pathExtension : "srt")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            return file
        } catch {
            return nil
        }
    }
    func setSubDelay(_ seconds: Double) {
        subtitleDelay = seconds
        player?.setSubtitleDelay(seconds)
    }
    var audioDelayAtOpen: (() -> Double?)?
    private var issuedAudioDelay: (seconds: Double, current: (() -> Bool)?)?
    private var nextAudioRecoveryOwner: PlayerLoadToken?

    /// An in-place recovery keeps audio intent but still earns a fresh callback token.
    func prepareAudioDelayRecovery(from owner: PlayerLoadToken?) {
        nextAudioRecoveryOwner = owner == activeLoadToken ? owner : nil
    }

    func audioDelayReading(for load: PlayerLoadToken) -> (entry: Int64, track: Int, seconds: Double)? {
        guard activeLoadToken == load, hasFirstFrame, !awaitingSeekCompletion, nativeMediaAdmission?() != false,
              let track = player?.activeAudioTrackID?.intValue, track >= 0 else { return nil }
        // The revision changes on every physical load, including a retry with the same token.
        return (Int64(seekRevision), track, player?.requestedAudioDelaySeconds ?? issuedAudioDelay?.seconds ?? 0)
    }

    func setAudioDelay(_ seconds: Double) {
        _ = requestAudioDelay(seconds, whileCurrent: nil)
    }

    func requestAudioDelay(_ seconds: Double, whileCurrent current: (() -> Bool)?) -> Bool {
        guard let player, let activeLoadToken, seconds.isFinite, current?() != false,
              audioDelayReading(for: activeLoadToken) != nil else { return false }
        let requested = min(2, max(-2, seconds))
        issuedAudioDelay = requested == 0 ? nil : (requested, current)
        endRefillBeforeRebuild()
        player.setAudioDelay(requested)
        return true
    }
    func applySubtitleStyle() { subtitleOverlay.applyStyle() }
    func currentSubDelaySeconds() -> Double { subtitleDelay }

    // MARK: Facts and diagnostics

    func mediaDurationSeconds() -> Double { activeLoadToken == nil ? 0 : (player?.duration ?? 0) }
    func chapters() -> [MPVChapter] {
        guard activeLoadToken != nil else { return [] }
        return (player?.mediaChapters ?? []).compactMap { values in
            guard let start = values["start"] as? Double, start.isFinite, start >= 0 else { return nil }
            return MPVChapter(title: values["title"] as? String ?? "", start: start)
        }
    }
    func containerFrameRate() -> Double {
        guard activeLoadToken != nil, let fps = player?.videoFrameRate?.doubleValue,
              fps.isFinite, fps > 0 else { return 0 }
        return fps
    }
    func mediaSummary() -> (width: Int, height: Int, audioCodec: String, audioChannels: Int) {
        guard activeLoadToken != nil else { return (0, 0, "", 0) }
        let active = player?.activeAudioTrackID?.intValue
        let audio = audioTracks.first { $0.id == active }
        return (player?.videoWidth ?? 0, player?.videoHeight ?? 0, audio?.codec ?? "", audio?.channels ?? 0)
    }
    func playbackMetadataFacts() -> PlaybackMetadataFacts {
        guard activeLoadToken != nil, let player else { return PlaybackMetadataFacts() }
        var facts = PlaybackMetadataFacts()
        facts.width = max(0, player.videoWidth)
        facts.height = max(0, player.videoHeight)
        facts.dynamicRange = PlaybackMetadataFacts.DynamicRange(rawValue: player.videoDynamicRange) ?? .unknown
        let selectedBefore = player.activeAudioTrackID?.intValue
        let audio = audioTracks.first { $0.id == selectedBefore }
        if let audio, PlaybackMetadataFacts.audioSelectionMatches(selectedRowID: audio.id,
            beforeID: selectedBefore, afterID: player.activeAudioTrackID?.intValue) {
            facts.audioSelected = true
            facts.audioLanguage = audio.language
            facts.audioCodec = audio.codec
            facts.audioChannels = audio.channels
        }
        return facts
    }
    var playbackInfoGeneration: UInt64? { hasFirstFrame ? mount : nil }

    func playbackStats() -> [(String, String)] {
        playbackStats(readMeter: nil)
    }

    func playbackStats(readMeter: ((PlaybackMeterInput) -> Void)?) -> [(String, String)] {
        let generation = mount
        guard hasFirstFrame, ownsMount(generation), let player else { return [] }
        var rows = [("Player", "AetherEngine")]
        func add(_ name: String, _ value: String?) {
            if let value { rows.append((name, value)) }
        }
        let selected = player.activeAudioTrackID?.intValue
        let sample = player.playbackReadings ?? [:]
        let facts = playbackMetadataFacts()
        add("Container", PlaybackInfo.container(sample["container"] as? String))
        let route = player.videoRoute
        switch route {
        case "loopback": add("Video path", "AVPlayer · HLS remux")
        case "remoteBypass": add("Video path", "AVPlayer · HLS")
        case "software": add("Video path", String(localized: "Sample buffer"))
        default: break
        }
        if let size = PlaybackInfo.resolution(facts.width, facts.height) {
            add("Resolution", size)
            add("Video codec", PlaybackInfo.videoCodec(sample["videoCodec"] as? String))
            add("Frame rate", PlaybackInfo.fps(containerFrameRate()))
            add("Input range", PlaybackInfo.range(player.sourceVideoFormat))
            let sentOnly = sample["rangeConfirmed"] as? Bool == false
            add(sentOnly ? "Renderer request" : "Renderer range", PlaybackInfo.range(player.videoFormat))
            if let profile = player.sourceDolbyVisionProfile?.intValue, (1...10).contains(profile) {
                add("Dolby Vision profile", String(profile))
            }
            // Only the sample-buffer path probes the decoder that actually opened.
            if route == "software" {
                add("Video decoder", PlaybackInfo.decoder(player.videoDecoder))
                add("Decoded pixels", PlaybackInfo.pixels(sample["pixels"] as? String))
                add("Display buffer", PlaybackInfo.pixels(sample["pixelBuffer"] as? String))
            }
            add("Measured FPS", PlaybackInfo.fps(sample["observedFPS"] as? Double))
            if let count = sample["dropped"] as? Int, count >= 0 { add("Dropped", "\(count) total") }
        }
        let delivery = player.audioDelivery
        let pipeline = player.audioDecoder
        if player.activeAudioTrackID?.intValue == selected {
            if facts.audioSelected, let selected {
                let matches = sample["audioID"] as? Int == selected
                add("Audio codec", PlaybackInfo.audioCodec(facts.audioCodec))
                add("Audio format", PlaybackInfo.audioFormat(channels: facts.audioChannels,
                    layout: matches ? sample["layout"] as? String : nil,
                    rate: matches ? (sample["sampleRate"] as? Int).map(Double.init) : nil))
            }
            if delivery != "droppedNoPipeline", delivery != "noAudioInSource", delivery != "none" {
                add("Audio pipeline", PlaybackInfo.decoder(pipeline))
            }
            switch delivery {
            case "streamCopy": add("Delivery", String(localized: "Stream copy to renderer"))
            case "bridged": add("Delivery", String(localized: "Audio bridge"))
            case "decoded": add("Delivery", String(localized: "Decoded PCM"))
            case "playerManaged": add("Delivery", String(localized: "Managed by AVPlayer"))
            case "droppedNoPipeline": add("Delivery", String(localized: "No audio pipeline"))
            case "noAudioInSource": add("Delivery", String(localized: "No audio track"))
            default: break
            }
        }
        if let rate = sample["bitrateMbps"] as? Double {
            // Direct HLS reports declared variant bandwidth, not a packet measurement.
            add(route == "remoteBypass" ? "Indicated bitrate" : "Stream bitrate", PlaybackInfo.bitrate(rate * 1e6))
        }
        if readMeter == nil, let transfer = sample["transferMbps"] as? Double {
            add("Transfer rate", PlaybackInfo.bitrate(transfer * 1e6))
        }
        if !player.isSeeking, !awaitingSeekCompletion {
            let path: PlaybackMeterInput.Path? = switch route {
            case "software": .sampleBuffer
            case "loopback": .hlsRemux
            case "remoteBypass": .hls
            default: nil
            }
            if let path {
                var input = PlaybackMeterInput(path: path, revision: seekRevision, running: lastPaused == false)
                input.ahead = sample["contiguousBuffer"] as? Double
                if let start = sample["bufferStart"] as? Double, let end = sample["bufferEnd"] as? Double,
                   start.isFinite, end.isFinite, start < end { input.cached = start...end }
                if input.ahead == nil, let bytes = sample["cachedBytes"] as? Int64, bytes > 0 {
                    add("Cached", ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                }
                if let readMeter {
                    if player.positionIsSettled {
                        input.dropped = sample["dropped"] as? Int
                        if path == .sampleBuffer, let queued = sample["queuedFrames"] as? Int, queued > 0 {
                            input.outputCount = UInt64(queued)
                        }
                        input.activeTransferMbps = sample["transferMbps"] as? Double
                        input.bytes = sample["inputBytes"] as? Int64
                        input.sourceEpoch = sample["sourceEpoch"] as? UInt64
                        input.totalFrameDelay = sample["frameDelay"] as? Double
                        // A loopback consumer can drain local fragments while its
                        // source reader is idle, or refill at a different rate.
                        if path == .hlsRemux, let bytes = sample["sourceBytes"] as? Int64, bytes > 0 {
                            input.sourceBytes = bytes
                        }
                        readMeter(input)
                    }
                } else {
                    add("Buffer", PlaybackInfo.buffer(input.ahead))
                }
            }
        }
        return ownsMount(generation) ? rows : []
    }

    func setHardwareDecoding(_ on: Bool) {}
    var hardwareDecoding: Bool { true }
    func setAudioOutputMode(_ mode: AudioOutputMode) {}

    var needsConservativePreviewCadence: Bool {
        guard let player, player.videoWidth > 0, player.videoHeight > 0 else { return true }
        return player.videoWidth >= 3_840 || player.videoHeight >= 2_160
    }

    /// Both paths are local only. An older kit may service a drag, never a periodic capture.
    func requestScrubImage(at seconds: Double, periodic: Bool = false, current: @escaping () -> Bool,
                           completion: @escaping (VortXAetherBridgeImage) -> Void) {
        let generation = mount
        let valid = { [weak self] in
            guard let self else { return false }
            return hasFirstFrame && ownsMount(generation) && current()
        }
        guard seconds.isFinite, seconds >= 0, valid() else { return }
        let deliver: (VortXAetherBridgeImage) -> Void = { image in
            guard valid() else { return }
            completion(image)
        }
        if periodic {
            player?.requestPlaybackStill?(at: seconds, current: valid, completion: deliver)
        } else {
            player?.requestScrubImage?(at: seconds, current: valid, completion: deliver)
        }
    }

    func captureFrameJPEGData(maxWidth: CGFloat, completion: @escaping (Data?) -> Void) { completion(nil) }
    var hdrAvailable: Bool {
        guard activeLoadToken != nil, let player else { return false }
        return ["pq", "hlg", "dolbyVision"].contains(player.videoDynamicRange)
    }
    var playbackPositionSeconds: Double { rebuiltFrom ?? player?.currentTime ?? 0 }

    var replayMediaEligible: Bool {
        activeLoadToken != nil && hasFirstFrame && nativeMediaAdmission?() != false && player?.canSeek == true
    }

    var replayTransportReady: Bool {
        replayMediaEligible && !awaitingSeekCompletion && player?.positionIsSettled == true && player?.isSeeking == false
    }

    var replayAudioMuted: Bool? { player == nil ? nil : isMuted }

    func setVolume(_ volume0to100: Double) {
        userVolume = min(max(volume0to100, 0), 100)
        player?.volume = isMuted ? 0 : userVolume / 100
    }
    func setMuted(_ muted: Bool) {
        isMuted = muted
        player?.volume = muted ? 0 : userVolume / 100
    }

    #if os(iOS)
    /// Force the player into landscape (or back to portrait) for viewers who keep auto-rotation off, the same
    /// scene geometry request the libmpv lane makes.
    func setOrientation(landscape: Bool) {
        guard let window = subtitleOverlay.window, let scene = window.windowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait))
        window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
    #endif
}
/// One pending native decode and its eventual renderer. Account retirement denies publication
/// synchronously, cancels on the owning actor, and acknowledges cleanup only after preparation returns.
private final class AetherSubtitlePublication: @unchecked Sendable {
    private let lock = NSLock()
    private var revoked = false, clearScheduled = false, clearFinished = false, preparationFinished = false
    private var registration: CredentialPublicationOutbox.SubtitleRendererRegistration?
    private var epochObservation: LegacyWatchOwnership.SubtitleRendererEpochObservation?
    private let clear: @MainActor @Sendable (AetherSubtitlePublication) -> Void
    init(clear: @escaping @MainActor @Sendable (AetherSubtitlePublication) -> Void) { self.clear = clear }
    var isRevoked: Bool { lock.lock(); defer { lock.unlock() }; return revoked }
    func install(_ registration: CredentialPublicationOutbox.SubtitleRendererRegistration) -> Bool {
        lock.lock(); self.registration = registration; let current = !revoked; lock.unlock(); return current
    }
    func observeEpoch(_ observation: LegacyWatchOwnership.SubtitleRendererEpochObservation) {
        lock.lock(); epochObservation = observation; lock.unlock()
    }
    func revoke() -> Bool {
        lock.lock(); revoked = true
        let done = clearFinished && preparationFinished
        let schedule = !clearScheduled; clearScheduled = true; lock.unlock()
        if schedule { Task { @MainActor in self.close() } }
        return done
    }
    @MainActor func close() {
        lock.lock(); revoked = true; let needsClear = !clearFinished; clearScheduled = true; lock.unlock()
        if needsClear { clear(self) }
        lock.lock(); clearFinished = true
        let original = preparationFinished ? registration : nil
        let observation = preparationFinished ? epochObservation : nil
        if preparationFinished { epochObservation = nil }
        lock.unlock()
        if let observation { LegacyWatchOwnership.removeSubtitleRendererRetirement(observation) }
        if let original { _ = CredentialPublicationOutbox.unregisterSubtitleRenderer(original) }
    }
    @MainActor func finishPreparation() {
        lock.lock(); preparationFinished = true; let closeNow = revoked; lock.unlock()
        if closeNow { close() }
    }
}

#if os(tvOS)
extension AetherEngineController: TVDisplayPlaybackParticipant {
    private func interceptDisplayTransport(paused: Bool, generation: UInt64) -> Bool {
        guard displayHold.isHolding else {
            // A real system pause after playback wins over an older Play.
            // A repeated observation of the previous paused state does not.
            if paused == pendingDisplayPause || (paused && lastPaused == false) {
                pendingDisplayPause = nil
            }
            return false
        }
        if !paused {
            // The bridge can publish during its own state change. Pause
            // after it returns, never re-enter that callback.
            Task { @MainActor [weak self] in
                guard let self, ownsMount(generation), terminalMount != generation,
                      displayHold.isHolding else { return }
                displayPlayDeferred = true
                self.player?.pause()
            }
        }
        return true
    }

    func holdForDisplaySwitch(until settled: @escaping @MainActor () -> Bool) {
        let generation = mount
        guard displayOnDemand, ownsMount(generation), terminalMount != generation,
              !displayHold.isHolding else { return }
        let alreadyHeld = retireRefill(clear: true)
        displayPlayDeferred = lastPaused == false
        displayHold.begin(paused: pendingDisplayPause ?? (lastPaused == true), until: settled) { [weak self] requestedPause in
            guard let self, self.ownsMount(generation), self.terminalMount != generation,
                  !requestedPause, self.displayPlayDeferred else { return }
            self.player?.play()
        }
        if displayPlayDeferred && !alreadyHeld { player?.pause() }
    }
}
#endif
#endif

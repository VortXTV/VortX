import Foundation

#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Aether emits began or rejected from the initiating task. An asynchronous landing
// belongs to the resulting SDK ticket, never to the nearest target on the clock.
private enum AetherSeekScope {
    @TaskLocal static var issue: UInt64?
}

/// `VortXAetherPlayer` behind the runtime boundary the apps load (VortXAetherBridging.swift). The apps find
/// this class by its Objective-C name, so keep `VortXAetherBridgePlayer` stable.
@MainActor
@objc(VortXAetherBridgePlayer)
public final class VortXAetherBridgePlayer: NSObject, VortXAetherBridging {
    private let player: VortXAetherPlayer
    private var loadTask: Task<Void, Never>?
    private var scrubTask: Task<Void, Never>?
    private var scrubRevision: UInt64 = 0
    private var subtitleTask: Task<Void, Never>?
    private var subtitleGeneration: UInt64 = 0
    private var loadGeneration = 0
    private var seekRevision: UInt64 = 0
    /// Opens only when this generation actually enters its engine load. Cancelling a
    /// completed load Task does not retire the session that Task already opened.
    private var enteredSession = false
    private var loadAdmission: (() -> Bool)?
    private var acceptsCallbacks: Bool { enteredSession && isLoadAdmitted() }

    private func isLoadAdmitted() -> Bool {
        guard loadAdmission?() != false else {
            // Clear callback authority before stop. A synchronous terminal
            // event from the retired player must not reach the app.
            cancelLoad()
            return false
        }
        return true
    }

    public static func makePlayer() throws -> VortXAetherBridging {
        VortXAetherBridgePlayer(player: try VortXAetherPlayer())
    }

    public static func installedPlaybackFeatures() -> [String] { VortXAetherPlayer.builtFeatures }

    public func requestScrubImage(at seconds: Double, current: @escaping () -> Bool,
                                  completion: @escaping (VortXAetherBridgeImage) -> Void) {
        requestStill(at: seconds, periodic: false, current: current, completion: completion)
    }

    public func requestPlaybackStill(at seconds: Double, current: @escaping () -> Bool,
                                     completion: @escaping (VortXAetherBridgeImage) -> Void) {
        guard scrubTask == nil else { return }
        requestStill(at: seconds, periodic: true, current: current, completion: completion)
    }

    private func requestStill(at seconds: Double, periodic: Bool, current: @escaping () -> Bool,
                              completion: @escaping (VortXAetherBridgeImage) -> Void) {
        let previous = scrubTask
        previous?.cancel()
        guard player.scrubEnabled, acceptsCallbacks, current() else { return }
        scrubRevision &+= 1
        let revision = scrubRevision
        let generation = loadGeneration
        scrubTask = Task { @MainActor [weak self] in
            // Finish the previous decoder release before letting the next scrub open one.
            await previous?.value
            defer { if self?.scrubRevision == revision { self?.scrubTask = nil } }
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            guard let self, !Task.isCancelled, generation == loadGeneration, acceptsCallbacks, current() else { return }
            let still = periodic ? await player.playbackStill(at: seconds) : await player.scrubImage(at: seconds)
            guard let image = still, !Task.isCancelled, generation == loadGeneration, acceptsCallbacks, current() else { return }
            #if os(macOS)
            completion(NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)))
            #else
            completion(UIImage(cgImage: image))
            #endif
        }
    }

    private init(player: VortXAetherPlayer) {
        self.player = player
        super.init()
    }

    #if os(iOS) || os(tvOS)
    private var pictureChanged: ((NSObject?) -> Void)?

    public func observePictureInPicture(_ update: @escaping (NSObject?) -> Void) {
        pictureChanged = update
    }

    public func setPictureInPictureActive(_ active: Bool, controller: NSObject) -> Bool {
        guard !active || acceptsCallbacks else { return false }
        return player.setPictureInPictureActive(active, controller: controller)
    }
    #endif
    #if os(tvOS)
    public func refreshPictureInPicture() {
        guard acceptsCallbacks else { return }
        player.refreshPictureInPicture()
    }
    #endif

    private func wire(generation: Int) {
        #if os(iOS) || os(tvOS)
        player.onPictureInPicture = { [weak self, pictureChanged] controller in
            guard let self, generation == self.loadGeneration, acceptsCallbacks else { return }
            pictureChanged?(controller)
        }
        #endif
        player.onState = { [weak self] state in
            guard let self, generation == loadGeneration, acceptsCallbacks else { return }
            switch state {
            case .idle: self.onState?(.idle, nil)
            case .loading: self.onState?(.loading, nil)
            case .playing: self.onState?(.playing, nil)
            case .paused: self.onState?(.paused, nil)
            case .seeking: self.onState?(.seeking, nil)
            case .ended: self.onState?(.ended, nil)
            case .failed(let message): self.onState?(.failed, message)
            }
        }
        player.onTime = { [weak self] value in
            guard let self, generation == loadGeneration, acceptsCallbacks else { return }
            onTime?(value)
        }
        player.onDuration = { [weak self] value in
            guard let self, generation == loadGeneration, acceptsCallbacks else { return }
            onDuration?(value)
        }
        player.onBuffering = { [weak self] value in
            guard let self, generation == loadGeneration, acceptsCallbacks else { return }
            onBuffering?(value)
        }
        player.onBufferedPosition = { [weak self] value in
            guard let self, generation == loadGeneration, acceptsCallbacks else { return }
            onBufferedPosition?(value)
        }
        player.onTracksChanged = { [weak self] in
            guard let self, generation == loadGeneration, acceptsCallbacks else { return }
            onTracksChanged?()
        }
        player.onFirstFrame = { [weak self] in
            guard let self, generation == loadGeneration, acceptsCallbacks else { return }
            onFirstFrame?()
        }
        player.onSubtitleText = { [weak self] value in
            guard let self, generation == loadGeneration, acceptsCallbacks else { return }
            onSubtitleText?(value)
        }
    }

    public var view: VortXAetherBridgeView { player.view }

    public var onState: ((VortXAetherBridgeState, String?) -> Void)?
    public var onTime: ((Double) -> Void)?
    public var onDuration: ((Double) -> Void)?
    public var onBuffering: ((Bool) -> Void)?
    public var onBufferedPosition: ((Double) -> Void)?
    public var onTracksChanged: (() -> Void)?
    public var onFirstFrame: (() -> Void)?
    public var onSubtitleText: ((String?) -> Void)?

    // MARK: Loading and transport

    private var nextLoadAdmission: (() -> Bool)?
    private var nextAudioDelay: (() -> Double)?
    private var nextAudioLanguages: [String] = []
    private var nextCache: VortXAetherCacheHint?

    public func prepareVODForNextLoad(_ bytes: NSNumber?, seconds: NSNumber?, disc: Bool, dolbyVision: Bool, dualDisk: Bool) {
        nextCache = VortXAetherCacheHint(bytes: bytes?.int64Value, seconds: seconds?.doubleValue,
                                        disc: disc, dolbyVision: dolbyVision, dualDisk: dualDisk)
    }

    public func installEngineLog(_ receive: @escaping @Sendable (String) -> Void) {
        player.installEngineLog(receive)
    }

    private var foregroundTask: Task<Void, Never>?
    private var playAfterRestore = false

    public var ownsAudioSessionActivation: Bool { true }

    public func prepareAudioLanguagesForNextLoad(_ languages: [String]) {
        nextAudioLanguages = languages
    }

    public func prepareAudioDelayForNextLoad(_ read: @escaping () -> Double) {
        nextAudioDelay = read
    }

    public func authoriseNextLoad(_ current: @escaping () -> Bool) {
        nextLoadAdmission = current
    }

    public func load(url: URL, headers: [String: String]?, live: Bool, startPosition: NSNumber?, autoplay: Bool,
                     completion: @escaping (NSError?) -> Void) {
        let admission = nextLoadAdmission
        let delay = nextAudioDelay
        let languages = nextAudioLanguages
        let cache = nextCache
        cancelLoad()
        loadGeneration &+= 1
        let generation = loadGeneration
        let start = startPosition?.doubleValue
        loadTask = Task { [weak self] in
            guard let self, !Task.isCancelled, generation == self.loadGeneration, admission?() != false else {
                completion(Self.error(.cancelled))
                return
            }
            wire(generation: generation)
            enteredSession = true
            loadAdmission = admission
            defer {
                if generation == loadGeneration, admission?() == false { cancelLoad() }
            }
            do {
                try await player.load(url: url, headers: headers, live: live, startPosition: start, autoplay: autoplay,
                                      audioDelaySeconds: delay?() ?? 0, preferredAudioLanguages: languages, cache: cache,
                                      admission: admission)
                completion(Task.isCancelled || generation != loadGeneration || admission?() == false ? Self.error(.cancelled) : nil)
            } catch is CancellationError {
                completion(Self.error(.cancelled))
            } catch {
                completion(generation != loadGeneration || admission?() == false
                    ? Self.error(.cancelled) : Self.error(.loadFailed, error.localizedDescription))
            }
        }
    }

    /// Retires the physical session synchronously, including one whose load already
    /// completed. No callback may cross the gap before a replacement load enters.
    public func cancelLoad() {
        scrubRevision &+= 1
        scrubTask?.cancel()
        scrubTask = nil
        nextLoadAdmission = nil
        nextAudioDelay = nil
        nextAudioLanguages = []
        nextCache = nil
        foregroundTask?.cancel()
        foregroundTask = nil
        playAfterRestore = false
        cancelSubtitlePreparation()
        loadGeneration &+= 1
        player.onSeekEvent = nil
        let hadEnteredSession = enteredSession
        enteredSession = false
        loadAdmission = nil
        loadTask?.cancel()
        loadTask = nil
        #if os(iOS) || os(tvOS)
        player.onPictureInPicture = nil
        if hadEnteredSession { pictureChanged?(nil) }
        #endif
        if hadEnteredSession { player.stop() }
    }

    public func restoreForegroundVideo(current: @escaping (Bool) -> Bool) {
        guard foregroundTask == nil, acceptsCallbacks, player.needsForegroundVideoRestore else { return }
        let generation = loadGeneration
        playAfterRestore = false
        foregroundTask = Task { @MainActor [weak self] in
            guard let self, generation == loadGeneration else { return }
            defer { if generation == loadGeneration { foregroundTask = nil } }
            guard !Task.isCancelled, acceptsCallbacks, current(false) else { return }
            do {
                try await player.restoreForegroundVideo()
                guard !Task.isCancelled, generation == loadGeneration, acceptsCallbacks,
                      playAfterRestore, current(true) else { return }
                player.play()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, generation == loadGeneration, acceptsCallbacks, current(false) else { return }
                onState?(.failed, error.localizedDescription)
            }
        }
    }

    public func play() {
        guard isLoadAdmitted() else { return }
        if foregroundTask != nil { playAfterRestore = true } else { player.play() }
    }
    public func pause() {
        if foregroundTask != nil { playAfterRestore = false } else { player.pause() }
    }
    public func stop() { cancelLoad() }
    public func seek(to seconds: Double, exact: Bool, completion: (() -> Void)?) {
        issueSeek(seconds, exact: exact, outcome: nil, completion: completion)
    }

    public func seekReporting(to seconds: Double, exact: Bool,
        outcome: @escaping (VortXAetherSeekPhase, Double, Double) -> Void, completion: (() -> Void)?) {
        issueSeek(seconds, exact: exact, outcome: outcome, completion: completion)
    }

    private func issueSeek(_ seconds: Double, exact: Bool,
        outcome: ((VortXAetherSeekPhase, Double, Double) -> Void)?, completion: (() -> Void)?) {
        // Keep the last unissued seek in a burst. Do not interrupt a running SDK seek.
        seekRevision &+= 1
        let revision = seekRevision, generation = loadGeneration
        player.onSeekEvent = nil
        Task { [weak self] in
            guard let self, generation == loadGeneration, revision == seekRevision, acceptsCallbacks else { return }
            if let outcome {
                var ticket: UInt64?
                var finished = false
                player.onSeekEvent = { [weak self] id, phase, target, rendered in
                    guard let self, !finished, generation == loadGeneration, revision == seekRevision,
                          acceptsCallbacks else { return }
                    switch phase {
                    case .began, .rejected:
                        guard ticket == nil, AetherSeekScope.issue == revision else { return }
                        ticket = id
                    case .stalled, .superseded, .landed:
                        guard ticket == id else { return }
                    }
                    // A stall can still be followed by the same ticket's rendered landing.
                    if phase != .began && phase != .stalled {
                        finished = true
                        player.onSeekEvent = nil
                    }
                    outcome(phase, target, rendered)
                }
                await AetherSeekScope.$issue.withValue(revision) {
                    await player.seek(to: seconds, exact: exact)
                }
            } else {
                await player.seek(to: seconds, exact: exact)
            }
            guard generation == loadGeneration, revision == seekRevision, acceptsCallbacks else { return }
            completion?()
        }
    }
    public func setRate(_ rate: Double) { player.setRate(rate) }
    public func setVideoSize(_ mode: String) { player.setVideoSize(mode) }
    public var requestedAudioDelaySeconds: Double { acceptsCallbacks ? player.requestedAudioDelaySeconds : 0 }
    public func setAudioDelay(_ seconds: Double) {
        guard seconds.isFinite, acceptsCallbacks else { return }
        player.setAudioDelay(seconds)
    }
    public var volume: Double {
        get { player.volume }
        set { player.volume = newValue }
    }
    public var keepsPlayingInBackground: Bool {
        get { player.keepsPlayingInBackground }
        set { player.keepsPlayingInBackground = newValue }
    }

    public var currentTime: Double { acceptsCallbacks ? (player.currentTime) : 0 }
    public var duration: Double { acceptsCallbacks ? (player.duration) : 0 }
    public var canSeek: Bool { acceptsCallbacks ? (player.canSeek) : false }
    public var isSeeking: Bool { acceptsCallbacks ? (player.isSeeking) : false }
    public var positionIsSettled: Bool { acceptsCallbacks && player.positionIsSettled }
    public var bufferedPosition: Double { acceptsCallbacks ? (player.bufferedPosition) : 0 }

    // MARK: Tracks

    public var audioTracks: [[String: Any]] { acceptsCallbacks ? (player.audioTracks.map(Self.dictionary)) : [] }
    public var subtitleTracks: [[String: Any]] { acceptsCallbacks ? (player.subtitleTracks.map(Self.dictionary)) : [] }
    public var activeAudioTrackID: NSNumber? { acceptsCallbacks ? (player.activeAudioTrackID.map { NSNumber(value: $0) }) : nil }
    public var activeSubtitleTrackID: NSNumber? { acceptsCallbacks ? (player.activeSubtitleTrackID.map { NSNumber(value: $0) }) : nil }
    public func selectAudioTrack(id: Int) { player.selectAudioTrack(id: id) }
    public func selectSubtitleTrack(id: Int) {
        cancelSubtitlePreparation()
        player.selectSubtitleTrack(id: id)
    }
    public func clearSubtitle() {
        cancelSubtitlePreparation()
        player.clearSubtitle()
    }
    public var activeSecondarySubtitleTrackID: NSNumber? {
        acceptsCallbacks ? player.activeSecondarySubtitleTrackID.map { NSNumber(value: $0) } : nil
    }
    public func selectSecondarySubtitleTrack(id: Int) {
        cancelSubtitlePreparation()
        player.selectSecondarySubtitleTrack(id: id)
    }
    public func clearSecondarySubtitle() {
        cancelSubtitlePreparation()
        player.clearSecondarySubtitle()
    }
    public func removeExternalSubtitleTrack(id: Int) { player.removeExternalSubtitleTrack(id: id) }
    public func cancelSubtitlePreparation() {
        subtitleGeneration &+= 1
        subtitleTask?.cancel()
        subtitleTask = nil
    }
    public func selectLocalSubtitle(url: URL, title: String, lang: String, secondary: Bool,
        permitsPreparation: @escaping @MainActor () -> Bool, permitsCommit: @escaping @MainActor () -> Bool, committedTrack: @escaping @MainActor (Int) -> Void, finishedCommit: @escaping @MainActor () -> Void, completion: @escaping (Bool) -> Void) {
        cancelSubtitlePreparation()
        let generation = subtitleGeneration, load = loadGeneration
        guard acceptsCallbacks, url.isFileURL, permitsPreparation() else { completion(false); return }
        subtitleTask = Task { @MainActor [weak self] in
            guard let self else { completion(false); return }
            do {
                try await player.selectLocalSubtitle(url: url, title: title, lang: lang, secondary: secondary,
                    permitsPreparation: {
                        !Task.isCancelled && self.acceptsCallbacks && self.loadGeneration == load
                            && self.subtitleGeneration == generation && permitsPreparation()
                    }, permitsCommit: {
                    !Task.isCancelled && self.acceptsCallbacks && self.loadGeneration == load
                        && self.subtitleGeneration == generation && permitsCommit()
                }, committedTrack: committedTrack, finishedCommit: finishedCommit)
                guard !Task.isCancelled, acceptsCallbacks, loadGeneration == load,
                      subtitleGeneration == generation else { completion(false); return }
                subtitleTask = nil
                completion(true)
            } catch {
                if subtitleGeneration == generation { subtitleTask = nil }
                completion(false)
            }
        }
    }
    public func selectSidecarSubtitle(url: URL, headers: [String: String]?) {
        player.selectSidecarSubtitle(url: url, headers: headers)
    }
    public func setSubtitleDelay(_ seconds: Double) { player.setSubtitleDelay(seconds) }

    // MARK: Diagnostics

    public var videoWidth: Int { acceptsCallbacks ? (player.videoWidth) : 0 }
    public var videoHeight: Int { acceptsCallbacks ? (player.videoHeight) : 0 }
    public var videoFrameRate: NSNumber? { acceptsCallbacks ? (player.videoFrameRate.map { NSNumber(value: $0) }) : nil }
    public var videoDynamicRange: String { acceptsCallbacks ? (player.videoDynamicRange) : "unknown" }
    public var mediaChapters: [[String: Any]] { acceptsCallbacks ? (player.mediaChapters) : [] }
    public var playbackReadings: [String: Any] { acceptsCallbacks ? player.playbackReadings : [:] }
    public var videoFormat: String { acceptsCallbacks ? (player.videoFormat) : "unknown" }
    public var sourceVideoFormat: String { acceptsCallbacks ? (player.sourceVideoFormat) : "unknown" }
    public var sourceDolbyVisionProfile: NSNumber? { acceptsCallbacks ? (player.sourceDolbyVisionProfile.map { NSNumber(value: $0) }) : nil }
    public var videoDecoder: String? { acceptsCallbacks ? (player.videoDecoder) : nil }
    public var audioDecoder: String? { acceptsCallbacks ? (player.audioDecoder) : nil }
    public var audioDelivery: String { acceptsCallbacks ? (player.audioDelivery) : "unknown" }
    public var videoRoute: String { acceptsCallbacks ? (player.videoRoute) : "unknown" }
    public var isDolbyVisionPresented: Bool { acceptsCallbacks ? (player.isDolbyVisionPresented) : false }

    private static func dictionary(_ track: VortXAetherTrack) -> [String: Any] {
        [VortXAetherBridgeTrackKey.id: track.id, VortXAetherBridgeTrackKey.title: track.title,
         VortXAetherBridgeTrackKey.language: track.language, VortXAetherBridgeTrackKey.codec: track.codec,
         VortXAetherBridgeTrackKey.channels: track.channels, VortXAetherBridgeTrackKey.isDefault: track.isDefault,
         VortXAetherBridgeTrackKey.isForced: track.isForced]
    }

    private static func error(_ code: VortXAetherBridgeErrorCode, _ description: String? = nil) -> NSError {
        NSError(domain: VortXAetherBridgeErrorDomain, code: code.rawValue,
                userInfo: description.map { [NSLocalizedDescriptionKey: $0] })
    }
}

import AVFoundation
import AudioToolbox
import CoreAudio
#if os(iOS) || os(tvOS)
import AVKit
#endif
import Combine
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif
// Internal: AetherEngine and its AetherLib* FFmpeg headers stay inside this framework, apart from the apps'
// MPVKit FFmpeg headers.
internal import AetherEngine

// The only file that imports AetherEngine. This framework is where the engine is linked, so its FFmpeg
// references resolve to the AetherLib* frameworks here instead of the app's static MPVKit FFmpeg. The apps
// reach it only through `VortXAetherBridgePlayer` (VortXAetherBridging.swift), loaded at runtime.

/// Aether chooses the decoder and delivery format. Only request a height bed when
/// the output reports all of its positions. A count or a list of supported formats
/// cannot identify the room (5.1.4 and 7.1.2 both have ten channels).
enum VortXAetherAudioRoute {
    private static let layouts = VortXAetherFeatures.layouts.compactMap(SpatialSpeakerLayout.init(rawValue:))

    static func match(labels: [AudioChannelLabel]) -> SpatialSpeakerLayout? {
        let positions = Set(labels)
        guard positions.count == labels.count else { return nil }
        return layouts.first { layout in
            guard layout.channelCount == labels.count else { return false }
            var tag = layout.channelLayoutTag
            var expanded = ManagedAudioChannelLayout(maximumDescriptions: layout.channelCount)
            var size = UInt32(expanded.sizeInBytes)
            let expected = size
            return expanded.withUnsafeMutablePointer { output in
                guard AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutForTag,
                          UInt32(MemoryLayout.size(ofValue: tag)), &tag, &size, output) == noErr,
                      size == expected, output.pointee.mNumberChannelDescriptions == labels.count else { return false }
                return Set(AudioChannelLayout.UnsafePointer(output).map(\.mChannelLabel)) == positions
            }
        }
    }

    #if os(macOS)
    // Core Audio may return just a tag, or a variable number of descriptions.
    // Check the returned byte count before accessing those descriptions.
    static func preferredLayout(
        read: (UnsafeMutablePointer<AudioChannelLayout>, inout UInt32) -> OSStatus
    ) -> SpatialSpeakerLayout? {
        guard let limit = layouts.map(\.channelCount).max(),
              let header = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions) else { return nil }
        var storage = ManagedAudioChannelLayout(maximumDescriptions: limit)
        let capacity = UInt32(storage.sizeInBytes)
        var size = capacity
        return storage.withUnsafeMutablePointer { output in
            guard read(output, &size) == noErr, size >= header, size <= capacity else { return nil }
            let tag = output.pointee.mChannelLayoutTag
            if tag != kAudioChannelLayoutTag_UseChannelDescriptions {
                return layouts.first { $0.channelLayoutTag == tag }
            }
            let count = Int(output.pointee.mNumberChannelDescriptions)
            guard count <= limit, header + count * MemoryLayout<AudioChannelDescription>.stride <= size else { return nil }
            return match(labels: AudioChannelLayout.UnsafePointer(output).map(\.mChannelLabel))
        }
    }
    #endif

    static func current() -> SpatialSpeakerLayout? {
        #if os(macOS)
        guard #available(macOS 26, *), let device = try? AudioHardwareSystem.shared.defaultOutputDevice else { return nil }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyPreferredChannelLayout,
            mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        let layout = preferredLayout { output, size in
            AudioObjectGetPropertyData(device.id, &address, 0, nil, &size, output)
        }
        return (try? AudioHardwareSystem.shared.defaultOutputDevice?.id) == device.id ? layout : nil
        #else
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard outputs.count == 1, let channels = outputs.first?.channels else { return nil }
        return match(labels: channels.map(\.channelLabel))
        #endif
    }
}

/// One audio or subtitle track, in plain values.
public struct VortXAetherTrack: Sendable, Equatable {
    public let id: Int
    public let title: String
    public let language: String
    public let codec: String
    public let channels: Int
    public let isDefault: Bool
    public let isForced: Bool
}

/// The engine's transport state.
public enum VortXAetherState: Sendable, Equatable {
    case idle, loading, playing, paused, seeking, ended
    case failed(String)
}

@MainActor
public final class VortXAetherPlayer {
    /// The view the engine presents into. Host it full screen; the engine swaps its layer per session.
    public let view: VortXAetherBridgeView

    public var onState: ((VortXAetherState) -> Void)?
    /// Playback clock, the scrubber axis.
    public var onTime: ((Double) -> Void)?
    public var onDuration: ((Double) -> Void)?
    public var onBuffering: ((Bool) -> Void)?
    /// Position buffered ahead on the same axis as `onTime`.
    public var onBufferedPosition: ((Double) -> Void)?
    public var onTracksChanged: (() -> Void)?
    public var onFirstFrame: (() -> Void)?
    var onSeekEvent: ((UInt64, VortXAetherSeekPhase, Double, Double) -> Void)?
    /// The text of the active subtitle cue at the displayed frame, or nil when none is showing.
    public var onSubtitleText: ((String?) -> Void)?

    private let engine: AetherEngine
    private var subscriptions: Set<AnyCancellable> = []
    private var cues: [SubtitleCue] = []
    private var secondaryCues: [SubtitleCue] = []
    private var secondarySelectionID: Int?
    private let subtitleCanvas = VortXAetherSubtitleCanvas(frame: .zero)
    private var sizeMode = "fit"
    private var lastSubtitleText: String?
    private var subtitleDelaySeconds = 0.0
    /// Invalidates next-turn inventory notifications when their session retires.
    private var observationGeneration = 0
    private var pendingTrackGeneration: Int?
    private var isStopping = false
    /// A snapshot paired with onTime, never inferred from a falling seek level.
    public private(set) var positionIsSettled = false
    private var timePublicationTask: Task<Void, Never>?
    private var latestSeekID: UInt64?
    private var seekNeedsLanding = false
    private var landedPosition: Double?
    private var clockPublicationRevision = 0
    private var deferredSupersessionRevision: Int?

    static var builtFeatures: [String] {
        AetherEngine.OptionalComponent.allCases.filter { $0.isBuiltIn }.map { $0.traitName }
    }

    // Reading a route can block on the audio service. Re-read at each load and leave
    // mid-play route changes to Aether and the OS without restarting the video.
    var detectAudioLayout: @MainActor () async -> SpatialSpeakerLayout? = {
        await Task.detached(priority: .userInitiated) { VortXAetherAudioRoute.current() }.value
    }

    private let preferences: UserDefaults
    private(set) var scrubEnabled = false

    public init(preferences: UserDefaults = .standard) throws {
        self.preferences = preferences
        engine = try AetherEngine()
        // This kit mounts a bare layer. The engine activates after the display gate.
        engine.nativeAudioSessionActivationEnabled = true
        let playerView = AetherPlayerView(frame: .zero)
        // A stable container keeps subtitle overlays above every native/software video-layer swap.
        let container = VortXAetherBridgeView(frame: .zero)
        #if os(macOS)
        container.wantsLayer = true
        playerView.autoresizingMask = [.width, .height]
        subtitleCanvas.autoresizingMask = [.width, .height]
        #else
        playerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        subtitleCanvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        #endif
        container.addSubview(playerView)
        container.addSubview(subtitleCanvas)
        view = container
        subtitleCanvas.nativeVideoRectProvider = { [weak self] in self?.nativeSubtitleVideoRect() }
        engine.bind(view: playerView)
        observe()
    }

    #if os(iOS) || os(tvOS)
    var onPictureInPicture: ((NSObject?) -> Void)?
    private weak var pictureSource: AnyObject?
    private weak var pictureItem: AVPlayerItem?
    private weak var pictureController: AVPictureInPictureController?
    private var pictureRefresh: Task<Void, Never>?

    /// Aether already owns playback. Use its *presenting* layer or its software
    /// content source, never another player, capture surface or audio session.
    private var presentingSource: AnyObject? {
        #if os(tvOS)
        // A native layer is the only verified Apple TV presentation route.
        // A conversion can reveal a Profile 7 bitstream behind a Profile 5 record.
        guard engine.sourceDVProfile != 7, engine.dolbyVisionConversion != .profile7ToProfile81 else { return nil }
        #endif
        switch engine.videoRoute {
        case .loopback, .remoteBypass:
            guard let layer = engine.nativePlayerLayer, let player = engine.currentAVPlayer,
                  layer.player === player, let item = engine.currentAVPlayerItem,
                  player.currentItem === item, engine.softwarePiPSource == nil else { return nil }
            return layer
        #if os(iOS)
        case .software:
            guard engine.currentAVPlayer == nil, engine.currentAVPlayerItem == nil else { return nil }
            return engine.softwarePiPSource
        #endif
        default: return nil
        }
    }

    func setPictureInPictureActive(_ active: Bool, controller: NSObject) -> Bool {
        guard pictureController === controller else { return false }
        if active {
            // AVPlayer may replace an item in-place before its current-item
            // observation reaches the main actor. Recheck both identities.
            guard let pictureSource, presentingSource === pictureSource,
                  pictureItem === engine.currentAVPlayerItem,
                  engine.hasFirstFrameReadyForDisplay || engine.pictureInPictureActive else {
                // A failed start detaches the app's delegate immediately. Retire
                // this binding too, even if AVKit retains its controller through
                // a fast ready -> unready -> ready change on the same layer.
                retirePictureInPicture()
                schedulePictureInPicture()
                return false
            }
        }
        if engine.pictureInPictureActive != active { engine.pictureInPictureActive = active }
        return true
    }

    #if os(tvOS)
    func refreshPictureInPicture() {
        // AVKit may still retain a controller whose display layer was detached
        // when the profile picker opened. A live attachment always wins.
        guard !isStopping, pictureController?.delegate == nil else { return }
        retirePictureInPicture()
        schedulePictureInPicture()
    }
    #endif

    private func retirePictureInPicture() {
        pictureRefresh?.cancel()
        pictureRefresh = nil
        pictureSource = nil
        pictureItem = nil
        let attached = pictureController != nil
        pictureController = nil
        if engine.pictureInPictureActive { engine.pictureInPictureActive = false }
        if attached { onPictureInPicture?(nil) }
    }

    /// Combine emits in willSet. Coalesce changes before reading the final pair
    /// of route and source, without touching the per-frame clock.
    private func schedulePictureInPicture() {
        guard !isStopping, pictureRefresh == nil, onPictureInPicture != nil else { return }
        let generation = observationGeneration
        pictureRefresh = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, observationGeneration == generation else { return }
            pictureRefresh = nil
            switch engine.state {
            case .playing, .paused, .seeking: break
            default: retirePictureInPicture(); return
            }
            let source = presentingSource
            if let source, pictureSource === source, pictureController != nil,
               pictureItem === engine.currentAVPlayerItem,
               engine.hasFirstFrameReadyForDisplay || engine.pictureInPictureActive { return }
            retirePictureInPicture()
            guard !isStopping, observationGeneration == generation,
                  let source, presentingSource === source, engine.hasFirstFrameReadyForDisplay,
                  AVPictureInPictureController.isPictureInPictureSupported() else { return }
            let controller: AVPictureInPictureController?
            if let layer = source as? AVPlayerLayer {
                controller = AVPictureInPictureController(playerLayer: layer)
            } else {
                #if os(iOS)
                controller = engine.softwarePiPSource?.makePictureInPictureController()
                #else
                return
                #endif
            }
            guard let controller else { return }
            pictureSource = source
            pictureItem = engine.currentAVPlayerItem
            pictureController = controller
            onPictureInPicture?(controller)
        }
    }
    #endif

    // MARK: Loading and transport

    /// `autoplay` false holds the new session paused at mount; `play()` starts it later.
    public func load(url: URL, headers: [String: String]?, live: Bool, startPosition: Double?, autoplay: Bool = true,
                     audioDelaySeconds: Double = 0, preferredAudioLanguages: [String] = [],
                     admission: (() -> Bool)? = nil) async throws {
        observationGeneration &+= 1
        #if os(iOS) || os(tvOS)
        retirePictureInPicture()
        #endif
        resetPositionObservation()
        cues = []; secondaryCues = []; secondarySelectionID = nil
        subtitleCanvas.present(images: [], ids: [], secondaryText: nil, videoSize: .zero, mode: sizeMode)
        publishSubtitle(nil)
        var options = LoadOptions()
        let features = VortXAetherFeatures(Self.builtFeatures)
        let mode = features.resolvedPicture(preferences.string(forKey: VortXAetherFeatures.pictureKey))
        // Aether enables the curve fold by default in builds that include it.
        options.foldsDolbyVisionFEL = !live && features.hasCurves && mode == VortXAetherFeatures.curves
        options.preferDualLayerDolbyVision = !live && features.hasDualLayer && mode == VortXAetherFeatures.dual
        if !live, features.audioTitle != nil,
           let raw = (preferences.object(forKey: features.audioKey) ?? VortXAetherFeatures.automaticLayout) as? String {
            let layout: SpatialSpeakerLayout?
            if raw == VortXAetherFeatures.automaticLayout {
                let generation = observationGeneration
                layout = await detectAudioLayout()
                guard observationGeneration == generation, !Task.isCancelled else { throw CancellationError() }
            } else {
                layout = VortXAetherFeatures.layouts.contains(raw) ? SpatialSpeakerLayout(rawValue: raw) : nil
            }
            if let layout {
                options.objectAudioRendering = .render(layout)
                options.rendersDTSXObjectAudio = features.dtsX
            }
        }
        // VortX has custom controls. No background reader or AVKit I-frame playlist.
        options.generatesBackgroundScrubPreviews = false
        scrubEnabled = !live && features.hasStills &&
            ((preferences.object(forKey: VortXAetherFeatures.scrubKey) as? Bool) ?? VortXAetherFeatures.defaultScrubStills)
        options.httpHeaders = headers ?? [:]
        options.autoplay = autoplay
        options.isLive = live
        // Preserve script, region and preference order. Original is a disposition, not a language.
        options.preferredAudioLanguages = preferredAudioLanguages.filter {
            !["", "original", "und", "unk", "mul", "mis", "zxx"].contains($0.lowercased())
        }
        if audioDelaySeconds.isFinite { options.audioDelaySeconds = min(2, max(-2, audioDelaySeconds)) }
        // Auto can suspend for the current route. Recheck the original grant at engine entry.
        guard !Task.isCancelled, admission?() != false else { throw CancellationError() }
        _ = try await engine.load(url: url, startPosition: startPosition, options: options)
    }

    var needsForegroundVideoRestore: Bool { engine.needsForegroundVideoRestore }

    func restoreForegroundVideo() async throws {
        guard engine.needsForegroundVideoRestore else { return }
        // A torn-down session would otherwise reuse the first mount's autoplay. Let the
        // SDK recover its parked clock and tracks, then honor only a current Play request.
        try await engine.reloadAtCurrentPosition { $0.autoplay = false }
    }

    func scrubImage(at seconds: Double) async -> CGImage? {
        guard scrubEnabled, seconds.isFinite, seconds >= 0, engine.supportsCacheBackedStills else { return nil }
        return await engine.vodScrubThumbnail(atSeconds: seconds, maxWidth: 480)
    }

    public func play() { engine.play() }
    public func pause() { engine.pause() }
    public func stop() {
        scrubEnabled = false
        observationGeneration &+= 1
        isStopping = true
        #if os(iOS) || os(tvOS)
        retirePictureInPicture()
        #endif
        resetPositionObservation()
        defer { isStopping = false }
        engine.stop()
        cues = []; secondaryCues = []; secondarySelectionID = nil
        subtitleCanvas.present(images: [], ids: [], secondaryText: nil, videoSize: .zero, mode: sizeMode)
        publishSubtitle(nil)
    }
    /// AetherEngine's `seek(to:exact:)`: exact lands on the target on the AV1 software route too, at the cost
    /// of decoding from the keyframe before it. Every other route is exact either way.
    public func seek(to seconds: Double, exact: Bool) async { await engine.seek(to: seconds, exact: exact) }
    public func setRate(_ rate: Double) { engine.setRate(Float(rate)) }
    public func setVideoSize(_ mode: String) {
        sizeMode = mode
        switch mode {
        case "zoom", "fill": engine.videoGravity = .resizeAspectFill
        case "stretch": engine.videoGravity = .resize
        default: engine.videoGravity = .resizeAspect
        }
        updateSubtitle(at: engine.sourceTime)
    }
    /// Seconds; positive presents audio later than video. The engine clamps to +/-2 s.
    public func setAudioDelay(_ seconds: Double) { engine.setAudioDelay(seconds) }
    public var requestedAudioDelaySeconds: Double { engine.audioDelaySeconds }
    /// 0...1.
    public var volume: Double {
        get { Double(engine.volume) }
        set { engine.volume = Float(min(max(newValue, 0), 1)) }
    }
    /// The app's background choice, handed to the engine as is. The engine starts with it on, which since
    /// 7.69.1 also lets a native iOS video keep its sound in the background (AE#1080).
    public var keepsPlayingInBackground: Bool {
        get { engine.backgroundPlaybackEnabled }
        set { engine.backgroundPlaybackEnabled = newValue }
    }

    public var currentTime: Double { engine.currentTime }
    public var duration: Double { engine.duration }
    public var canSeek: Bool { engine.canSeek }
    public var isSeeking: Bool { engine.isSeeking }
    public var bufferedPosition: Double { engine.bufferedPosition }

    // MARK: Tracks

    public var audioTracks: [VortXAetherTrack] { engine.audioTracks.map(Self.track) }
    public var subtitleTracks: [VortXAetherTrack] { engine.subtitleTracks.map(Self.track) }
    public var activeAudioTrackID: Int? { engine.activeAudioTrackIndex }
    public var activeSubtitleTrackID: Int? { engine.activeSubtitleTrackIndex }

    public func selectAudioTrack(id: Int) { engine.selectAudioTrack(index: id) }
    public func selectSubtitleTrack(id: Int) {
        if secondarySelectionID == id { clearSecondarySubtitle() }
        engine.selectSubtitleTrack(index: id)
    }
    public var activeSecondarySubtitleTrackID: Int? {
        engine.isSecondarySubtitleActive ? secondarySelectionID : nil
    }
    public func selectSecondarySubtitleTrack(id: Int) {
        guard id != engine.activeSubtitleTrackIndex,
              engine.subtitleTracks.contains(where: { $0.id == id }) else { return }
        secondarySelectionID = id
        engine.selectSecondarySubtitleTrack(index: id)
        scheduleTracksChanged()
    }
    public func removeExternalSubtitleTrack(id: Int) {
        engine.removeExternalSubtitleTrack(id: id)
        if secondarySelectionID == id { secondarySelectionID = nil }
        updateSubtitle(at: engine.sourceTime)
        scheduleTracksChanged()
    }
    public func clearSecondarySubtitle() {
        secondarySelectionID = nil
        secondaryCues = []
        engine.clearSecondarySubtitle()
        updateSubtitle(at: engine.sourceTime)
        scheduleTracksChanged()
    }
    public func selectLocalSubtitle(url: URL, title: String, lang: String, secondary: Bool,
        permitsPreparation: @MainActor () -> Bool, permitsCommit: @MainActor () -> Bool, committedTrack: @MainActor (Int) -> Void, finishedCommit: @MainActor () -> Void) async throws {
        guard !Task.isCancelled, url.isFileURL, permitsPreparation() else { throw CancellationError() }
        let prepared = try await engine.prepareExternalSubtitle(
            ExternalSubtitleTrack(url: url, name: title, language: lang, httpHeaders: [:]))
        // Native commit performs no I/O or suspension. Off, embedded selection, retirement and
        // caller credential/presentation revocation are checked immediately before mutation.
        guard !Task.isCancelled, permitsCommit() else { prepared.discard(); throw CancellationError() }
        defer { finishedCommit() }
        let track = try engine.commitExternalSubtitle(prepared, secondary: secondary)
        if secondary { secondarySelectionID = track.id }
        committedTrack(track.id)
        scheduleTracksChanged()
    }
    public func clearSubtitle() {
        engine.clearSubtitle()
        publishSubtitle(nil)
    }
    public func selectSidecarSubtitle(url: URL, headers: [String: String]?) {
        engine.selectSidecarSubtitle(url: url, httpHeaders: headers)
    }
    /// Seconds; positive shows cues later.
    public func setSubtitleDelay(_ seconds: Double) {
        guard seconds.isFinite else { return }
        subtitleDelaySeconds = seconds
        updateSubtitle(at: engine.sourceTime)
    }

    // MARK: Diagnostics

    public var videoWidth: Int { Int(engine.sourceVideoWidth) }
    public var videoHeight: Int { Int(engine.sourceVideoHeight) }
    public var videoFrameRate: Double? { engine.sourceVideoFrameRate }
    // The load-time format can still say SDR during a display switch, or Dolby Vision
    // after the mounted item has fallen back to its HDR base layer.
    public var videoDynamicRange: String {
        guard case .confirmed(let format) = engine.dynamicRangeState else { return "unknown" }
        switch format {
        case .sdr: return "sdr"
        case .hdr10, .hdr10Plus: return "pq"
        case .hlg: return "hlg"
        case .dolbyVision: return "dolbyVision"
        @unknown default: return "unknown"
        }
    }
    public var mediaChapters: [[String: Any]] {
        engine.mediaChapters.map { ["title": $0.name, "start": $0.startSeconds] }
    }
    /// Read the engine's existing snapshot only on demand. Keep filenames, track
    /// titles, user preferences and network identifiers out of the runtime boundary.
    var playbackReadings: [String: Any] {
        var result: [String: Any] = [:]
        switch engine.dynamicRangeState {
        case .confirmed: result["rangeConfirmed"] = true
        case .unconfirmedSent: result["rangeConfirmed"] = false
        @unknown default: break
        }
        result["container"] = engine.sourceContainerFormat
        result["videoCodec"] = engine.sourceVideoCodecName
        if let decoded = engine.decodedVideoFormat {
            result["pixels"] = decoded.frame.pixelFormat
            result["pixelBuffer"] = decoded.pixelBufferFormat
        }
        if let id = engine.activeAudioTrackIndex, let audio = engine.audioTracks.first(where: { $0.id == id }) {
            result["audioID"] = id
            result["layout"] = audio.channelLayout
            result["sampleRate"] = audio.sampleRate
        }
        var presentationSize: CGSize?
        let route = videoRoute
        if route == "software" {
            result["queuedFrames"] = engine.softwareHostFramesEnqueued
            if !engine.isSeeking { presentationSize = engine.softwareDisplaySize }
        }
        if let live = engine.liveTelemetry {
            result["observedFPS"] = live.observedFps
            result["bitrateMbps"] = live.instantBitrateMbps
            result["dropped"] = live.droppedFrameCount
            result["inputBytes"] = live.networkTransferredBytes
            result["sourceBytes"] = live.demuxerBytesFetched
            result["transferMbps"] = live.networkThroughputMbps
            result["frameDelay"] = live.accumulatedFrameDelaySeconds
            result["sourceEpoch"] = live.softwareCacheSourceEpoch ?? UInt64(exactly: live.producerRestartCount)
        }
        // A later loaded range may be separated from the playhead by a gap.
        // Only use the range covering this item’s actual presentation time.
        if !engine.isSeeking, let native = engine.currentAVPlayer, let item = engine.currentAVPlayerItem,
           native.currentItem === item {
            if route == "loopback" {
                // The SDK exposes which playlist is mounted through this flag, even without subtitles.
                result["servesMaster"] = engine.nativeSubtitleRenditionsServed
            }
            if route == "loopback" || route == "remoteBypass" {
                presentationSize = item.presentationSize
                result["perFrameHDR"] = item.appliesPerFrameHDRDisplayMetadata
            }
            let now = item.currentTime().seconds
            let current = item.loadedTimeRanges.compactMap { value -> ClosedRange<Double>? in
                let range = value.timeRangeValue
                let start = range.start.seconds, end = range.end.seconds
                guard start.isFinite, end.isFinite, start <= now, now <= end else { return nil }
                return start...end
            }.max { $0.upperBound < $1.upperBound }
            if let current {
                result["bufferStart"] = current.lowerBound
                result["bufferEnd"] = current.upperBound
                result["contiguousBuffer"] = current.upperBound - now
            }
        }
        // Presentation dimensions account for aperture and aspect ratio. They are not the HDMI mode.
        if let size = presentationSize, (1...65536).contains(size.width), (1...65536).contains(size.height) {
            result["presentationWidth"] = Int(size.width.rounded())
            result["presentationHeight"] = Int(size.height.rounded())
        }
        return result
    }
    public var videoFormat: String { String(describing: engine.dynamicRangeState.videoFormat) }
    public var sourceVideoFormat: String { String(describing: engine.sourceVideoFormat) }
    public var sourceDolbyVisionProfile: Int? { engine.sourceDVProfile }
    public var videoDecoder: String? { engine.activeVideoDecoder }
    public var audioDecoder: String? { engine.activeAudioDecoder }
    public var audioDelivery: String { engine.audioDelivery.rawValue }
    public var videoRoute: String { String(describing: engine.videoRoute) }
    public var isDolbyVisionPresented: Bool {
        if case .confirmed(.dolbyVision) = engine.dynamicRangeState { return true }
        return false
    }

    // MARK: Observation

    private func observe() {
        #if os(iOS) || os(tvOS)
        engine.$videoRoute.combineLatest(engine.$softwarePiPSource, engine.$currentAVPlayer, engine.$currentAVPlayerItem)
            .dropFirst().sink { [weak self] _ in self?.schedulePictureInPicture() }
            .store(in: &subscriptions)
        #if os(tvOS)
        engine.$sourceDVProfile.combineLatest(engine.$dolbyVisionConversion)
            .dropFirst().sink { [weak self] _ in self?.schedulePictureInPicture() }
            .store(in: &subscriptions)
        #endif
        #endif
        engine.$state.removeDuplicates().sink { [weak self] state in
            guard let self else { return }
            // A same-source audio/background rebuild also has a new readiness phase.
            if case .loading = state { resetPositionObservation() }
            #if os(iOS) || os(tvOS)
            switch state {
            case .playing, .paused, .seeking: schedulePictureInPicture()
            default: retirePictureInPicture()
            }
            #endif
            onState?(Self.state(state))
        }.store(in: &subscriptions)
        engine.clock.$currentTime.sink { [weak self] _ in
            // Deferred seeks publish their target before their seek flag/event.
            // Read the completed mutation on the next actor turn, not in willSet.
            guard let self else { return }
            clockPublicationRevision &+= 1
            scheduleTimePublication()
        }.store(in: &subscriptions)
        engine.seekEvents.sink { [weak self] event in
            self?.observeSeek(event)
        }.store(in: &subscriptions)
        engine.clock.$sourceTime.sink { [weak self] seconds in
            self?.updateSubtitle(at: seconds)
        }.store(in: &subscriptions)
        engine.clock.$bufferedPosition.removeDuplicates().sink { [weak self] seconds in
            self?.onBufferedPosition?(seconds)
        }.store(in: &subscriptions)
        engine.$duration.removeDuplicates().sink { [weak self] seconds in
            self?.onDuration?(seconds)
        }.store(in: &subscriptions)
        engine.$isBuffering.removeDuplicates().sink { [weak self] buffering in
            self?.onBuffering?(buffering)
        }.store(in: &subscriptions)
        engine.$hasFirstFrameReadyForDisplay.removeDuplicates().sink { [weak self] ready in
            guard let self else { return }
            #if os(iOS) || os(tvOS)
            schedulePictureInPicture()
            #endif
            if ready { onFirstFrame?() } else { positionIsSettled = false }
            scheduleTimePublication()
        }.store(in: &subscriptions)
        Publishers.Merge4(engine.$audioTracks.map { _ in () }, engine.$subtitleTracks.map { _ in () },
                          engine.$activeAudioTrackIndex.removeDuplicates().map { _ in () },
                          engine.$activeSubtitleTrackIndex.removeDuplicates().map { _ in () })
            .sink { [weak self] in self?.scheduleTracksChanged() }
            .store(in: &subscriptions)
        engine.$mediaChapters.removeDuplicates().sink { [weak self] _ in
            self?.scheduleTracksChanged()
        }.store(in: &subscriptions)
        engine.$isSecondarySubtitleActive.removeDuplicates().sink { [weak self] _ in
            self?.scheduleTracksChanged()
        }.store(in: &subscriptions)
        engine.$secondarySubtitleCues.sink { [weak self] cues in
            guard let self else { return }
            secondaryCues = cues
            updateSubtitle(at: engine.sourceTime)
        }.store(in: &subscriptions)
        engine.$subtitleCues.sink { [weak self] cues in
            guard let self else { return }
            self.cues = cues
            self.updateSubtitle(at: self.engine.sourceTime)
        }.store(in: &subscriptions)
    }

    private func resetPositionObservation() {
        timePublicationTask?.cancel()
        timePublicationTask = nil
        positionIsSettled = false
        latestSeekID = nil
        seekNeedsLanding = false
        landedPosition = nil
        deferredSupersessionRevision = nil
    }

    private func observeSeek(_ event: SeekEvent) {
        guard !isStopping else { return }
        let phase: VortXAetherSeekPhase
        switch event.outcome {
        case .began:
            phase = .began
            deferredSupersessionRevision = nil
            latestSeekID = event.id
            seekNeedsLanding = true
            landedPosition = nil
        case .landed(let renderedTime):
            phase = .landed
            // A late landing from a superseded seek cannot settle a newer target.
            guard latestSeekID == event.id, renderedTime.isFinite else { return }
            deferredSupersessionRevision = nil
            seekNeedsLanding = false
            landedPosition = renderedTime
        case .stalled:
            phase = .stalled
            guard latestSeekID == event.id else { return }
            deferredSupersessionRevision = nil
            seekNeedsLanding = true
            landedPosition = nil
        case .superseded:
            phase = .superseded
            guard latestSeekID == event.id else { return }
            latestSeekID = nil
            seekNeedsLanding = true
            landedPosition = nil
            deferredSupersessionRevision = event.origin == .deferred ? clockPublicationRevision : nil
        case .rejected(let reason):
            phase = .rejected
            // AetherEngine 7.53.0 and later restore a refused forward-only deferred seek's clock from
            // nativeHost.currentTime/sourceTime AFTER superseding its ticket and
            // BEFORE this rejection. Require that exact sequence; a generic
            // rejection cannot turn a stalled/superseded target into a landing.
            if reason == .sourceNotSeekable, event.origin == .programmatic, latestSeekID == nil,
               let revision = deferredSupersessionRevision,
               clockPublicationRevision == (revision &+ 1), !engine.isSeeking {
                seekNeedsLanding = false
                landedPosition = nil
            }
            deferredSupersessionRevision = nil
        }
        scheduleTimePublication()
        onSeekEvent?(event.id, phase, event.target, phase == .landed ? landedPosition ?? .nan : .nan)
    }

    private func scheduleTimePublication() {
        guard !isStopping else { return }
        let generation = observationGeneration
        timePublicationTask?.cancel()
        timePublicationTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, generation == observationGeneration, !isStopping else { return }
            timePublicationTask = nil
            // The refused-deferred restoration is one synchronous upstream chain.
            // A later unrelated clock/rejection must not inherit its exception.
            deferredSupersessionRevision = nil
            let seconds = landedPosition ?? engine.currentTime
            landedPosition = nil
            guard seconds.isFinite else { return }
            let sessionCanPresent: Bool
            switch engine.state {
            case .idle, .loading, .error: sessionCanPresent = false
            default: sessionCanPresent = true
            }
            positionIsSettled = sessionCanPresent && engine.hasFirstFrameReadyForDisplay
                && !engine.isSeeking && !seekNeedsLanding
            onTime?(seconds)
        }
    }

    private func scheduleTracksChanged() {
        // @Published emits in willSet. Read one complete snapshot after the current
        // burst of changes. A retired task must never consume a later load's slot.
        let generation = observationGeneration
        guard !isStopping, pendingTrackGeneration != generation else { return }
        pendingTrackGeneration = generation
        Task { @MainActor [weak self] in
            guard let self, generation == observationGeneration, !isStopping else { return }
            pendingTrackGeneration = nil
            onTracksChanged?()
        }
    }

    private var subtitleDisplaySize: CGSize {
        func valid(_ size: CGSize) -> Bool {
            size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
        }
        if let measured = engine.softwareDisplaySize, valid(measured) { return measured }
        if let presented = engine.nativePlayerLayer?.player?.currentItem?.presentationSize,
           valid(presented) { return presented }
        let coded = CGSize(width: Int(engine.sourceVideoWidth), height: Int(engine.sourceVideoHeight))
        let sar = engine.sourceVideoPixelAspectRatio
        let fallback = CGSize(width: coded.width * CGFloat(sar), height: coded.height)
        return valid(fallback) ? fallback : coded
    }

    private func nativeSubtitleVideoRect() -> CGRect? {
        guard let native = engine.nativePlayerLayer else { return nil }
        let rect = native.videoRect
        guard [rect.minX, rect.minY, rect.width, rect.height, rect.maxX, rect.maxY].allSatisfy(\.isFinite),
              rect.width > 0, rect.height > 0 else { return nil }
        #if os(macOS)
        guard let canvasLayer = subtitleCanvas.layer else { return nil }
        #else
        let canvasLayer = subtitleCanvas.layer
        #endif
        // The native layer and subtitle canvas are siblings under the stable host container.
        // Convert its actual measured picture rectangle, including current layer layout/gravity.
        let converted = canvasLayer.convert(rect, from: native)
        guard [converted.minX, converted.minY, converted.width, converted.height,
               converted.maxX, converted.maxY].allSatisfy(\.isFinite) else { return nil }
        return converted
    }

    private func updateSubtitle(at sourceTime: Double) {
        let time = sourceTime - subtitleDelaySeconds
        guard time.isFinite else { return }
        let primary = cues.filter { $0.startTime <= time && time < $0.endTime }
        let secondary = secondaryCues.filter { $0.startTime <= time && time < $0.endTime }
        func text(_ active: [SubtitleCue]) -> String? {
            let lines = active.compactMap { cue -> String? in
                let raw: String
                switch cue.body {
                case .text(let text): raw = text
                case .richText(let runs): raw = runs.map(\.text).joined()
                case .image: return nil
                }
                // Flatten only the text destined for the two plain labels. Keep styled images intact.
                let line = PlainCaptionText.display(raw)
                return line.isEmpty ? nil : line
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
        let bitmap = (primary + secondary).filter { if case .image = $0.body { return true }; return false }
        let images = bitmap.compactMap { cue -> SubtitleImage? in
            if case .image(let image) = cue.body { return image }; return nil
        }
        subtitleCanvas.present(images: images, ids: bitmap.map(\.id), secondaryText: text(secondary),
            videoSize: CGSize(width: Int(engine.sourceVideoWidth), height: Int(engine.sourceVideoHeight)),
            displaySize: subtitleDisplaySize, mode: sizeMode)
        publishSubtitle(text(primary))
    }

    private func publishSubtitle(_ text: String?) {
        guard text != lastSubtitleText else { return }
        lastSubtitleText = text
        onSubtitleText?(text)
    }

    private static func track(_ info: TrackInfo) -> VortXAetherTrack {
        VortXAetherTrack(id: info.id, title: info.name, language: info.language ?? "", codec: info.codec,
                         channels: info.channels, isDefault: info.isDefault, isForced: info.isForced)
    }

    private static func state(_ state: PlaybackState) -> VortXAetherState {
        switch state {
        case .idle: return .idle
        case .loading: return .loading
        case .playing: return .playing
        case .paused: return .paused
        case .seeking: return .seeking
        case .ended: return .ended
        case .error(let message): return .failed(message)
        @unknown default: return .failed("Unknown player state")
        }
    }
}

/// Maps authored bitmap canvases onto the actual displayed video rectangle. Input and returned
/// rectangles use top-left coordinates; a cropped rip keeps the subtitle canvas width-aligned,
/// vertically centered, matching AetherEngine's documented SubtitleImage contract (7.53.0 through 7.82.0;
/// since 7.81.0 it states the coded-pixel canvas rule for anamorphic video that `imageRect` already follows).
@MainActor
final class VortXAetherSubtitleCanvas: VortXAetherBridgeView {
    private var images: [SubtitleImage] = []
    private var ids: [Int] = []
    private var videoSize = CGSize.zero
    private var displaySize = CGSize.zero
    var nativeVideoRectProvider: (@MainActor () -> CGRect?)?
    private var mode = "fit"
    private(set) var imageLayers: [CALayer] = []
    #if os(macOS)
    private let label = NSTextField(labelWithString: "")
    override var isFlipped: Bool { true }
    override init(frame frameRect: NSRect) { super.init(frame: frameRect); configure() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() { super.layout(); layoutContent() }
    #else
    private let label = UILabel()
    override init(frame: CGRect) { super.init(frame: frame); configure() }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
    override func layoutSubviews() { super.layoutSubviews(); layoutContent() }
    #endif
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    private func configure() {
        #if os(macOS)
        wantsLayer = true
        layer?.masksToBounds = true
        label.alignment = .center; label.textColor = .white
        label.font = .systemFont(ofSize: 28, weight: .semibold)
        label.maximumNumberOfLines = 0
        #else
        isUserInteractionEnabled = false
        clipsToBounds = true
        label.textAlignment = .center; label.textColor = .white
        label.font = .systemFont(ofSize: 28, weight: .semibold); label.numberOfLines = 0
        label.shadowColor = .black; label.shadowOffset = CGSize(width: 1, height: 1)
        #endif
        addSubview(label)
    }
    func present(images: [SubtitleImage], ids: [Int], secondaryText: String?, videoSize: CGSize,
                 displaySize: CGSize = .zero, mode: String) {
        self.ids = ids; self.images = images
        if images.count != imageLayers.count {
            imageLayers.forEach { $0.removeFromSuperlayer() }
            imageLayers = images.map { image in
                let item = CALayer(); item.contents = image.cgImage; item.contentsGravity = .resize
                #if os(macOS)
                layer?.insertSublayer(item, at: 0)
                #else
                layer.insertSublayer(item, at: 0)
                #endif
                return item
            }
        }
        for (image, item) in zip(images, imageLayers) { item.contents = image.cgImage }
        self.videoSize = videoSize; self.displaySize = displaySize; self.mode = mode
        #if os(macOS)
        label.stringValue = secondaryText ?? ""
        #else
        label.text = secondaryText
        #endif
        label.isHidden = secondaryText?.isEmpty != false
        layoutContent()
    }
    nonisolated static func imageRect(position: CGRect, canvas: CGSize, video: CGSize,
                                      bounds: CGRect, mode: String, displayVideo: CGSize? = nil,
                                      measuredVideoRect: CGRect? = nil) -> CGRect {
        let values = [position.minX, position.minY, position.width, position.height, canvas.width,
            canvas.height, video.width, video.height, bounds.minX, bounds.minY, bounds.width, bounds.height]
        guard values.allSatisfy(\.isFinite), position.width > 0, position.height > 0,
              video.width > 0, video.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let display: CGSize
        if let displayVideo, displayVideo.width.isFinite, displayVideo.height.isFinite,
           displayVideo.width > 0, displayVideo.height > 0 { display = displayVideo }
        else { display = video }
        let videoRect: CGRect
        if let measuredVideoRect,
           [measuredVideoRect.minX, measuredVideoRect.minY, measuredVideoRect.width,
            measuredVideoRect.height, measuredVideoRect.maxX, measuredVideoRect.maxY].allSatisfy(\.isFinite),
           measuredVideoRect.width > 0, measuredVideoRect.height > 0 { videoRect = measuredVideoRect }
        else if mode == "stretch" { videoRect = bounds }
        else {
            let x = bounds.width / display.width, y = bounds.height / display.height
            let scale = ["fill", "zoom"].contains(mode) ? max(x, y) : min(x, y)
            let size = CGSize(width: display.width * scale, height: display.height * scale)
            videoRect = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                               width: size.width, height: size.height)
        }
        let canvas = canvas.width > 0 && canvas.height > 0 ? canvas : video
        // First map the authored canvas width-aligned/center-anchored into coded pixels,
        // then apply the actual picture's independent display X/Y scales. Square-pixel
        // fit/fill retains the upstream formula; stretch and anamorphic DVD stay aligned.
        let authoredScale = video.width / canvas.width
        let xScale = authoredScale * videoRect.width / video.width
        let yScale = authoredScale * videoRect.height / video.height
        let rect = CGRect(x: videoRect.minX + position.minX * canvas.width * xScale,
            y: videoRect.midY + (position.minY * canvas.height - canvas.height / 2) * yScale,
            width: position.width * canvas.width * xScale, height: position.height * canvas.height * yScale)
        return [rect.minX, rect.minY, rect.width, rect.height, rect.maxX, rect.maxY,
                rect.midX, rect.midY].allSatisfy(\.isFinite) ? rect : .zero
    }
    private func layoutContent() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (image, item) in zip(images, imageLayers) {
            item.frame = Self.imageRect(position: image.position, canvas: image.canvasSize,
                video: videoSize, bounds: bounds, mode: mode, displayVideo: displaySize,
                measuredVideoRect: nativeVideoRectProvider?())
        }
        label.frame = CGRect(x: 24, y: 24, width: max(0, bounds.width - 48), height: 100)
        CATransaction.commit()
    }
}

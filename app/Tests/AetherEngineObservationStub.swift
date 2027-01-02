import AppKit
import AudioToolbox
import AVFoundation
import Combine
import Foundation

// Test-only module named AetherEngine. It supplies actual @Published willSet behavior
// and the public 7.82.0 seek-event shape (unchanged since 7.81.0); the maintained VortXAetherPlayer is unchanged.
public enum PlaybackState: Equatable { case idle, loading, playing, paused, seeking, ended, error(String) }
public enum VideoFormat { case sdr, hdr10, hdr10Plus, hlg, dolbyVision }
public enum VideoDynamicRangeState {
    case confirmed(VideoFormat), unconfirmedSent(VideoFormat)
    public var videoFormat: VideoFormat {
        switch self {
        case .confirmed(let value), .unconfirmedSent(let value): value
        }
    }
}
public enum VideoGravity { case resizeAspect, resizeAspectFill, resize }
public enum AudioDelivery: String { case pcm }
public enum SpatialSpeakerLayout: String, Sendable {
    case l512 = "5.1.2", l514 = "5.1.4", l712 = "7.1.2", l714 = "7.1.4", l916 = "9.1.6"
    public var channelLayoutTag: AudioChannelLayoutTag {
        switch self {
        case .l512: kAudioChannelLayoutTag_Atmos_5_1_2
        case .l514: kAudioChannelLayoutTag_Atmos_5_1_4
        case .l712: kAudioChannelLayoutTag_Atmos_7_1_2
        case .l714: kAudioChannelLayoutTag_Atmos_7_1_4
        case .l916: kAudioChannelLayoutTag_Atmos_9_1_6
        }
    }
    public var channelCount: Int { Int(channelLayoutTag & 0xffff) }
}
public enum ObjectAudioRendering: Equatable { case off, render(SpatialSpeakerLayout) }
public enum EngineLog {
    public enum Level { case info, other }
    public enum Category { case engine, swPlayback, other }
    nonisolated(unsafe) public static var structuredHandler: (@Sendable (String, Category, Level) -> Void)?
}
public struct CacheStatus {
    public enum Route { case loopbackFMP4, other }
    public enum Capability { case active, other }
    public var route = Route.other, capability = Capability.other, currentResidentBytes = 0
}
public struct Diagnostics { public var sessionCacheStatus = CacheStatus() }
public struct LoadOptions {
    public enum Storage { case automatic, disk }
    public var softwarePacketCacheStorage = Storage.automatic
    public var forwardBufferSegments: Int?
    public var sessionCacheByteBudget: Int?
    public var sessionCacheFreeReserveBytes: Int?
    public var preferDualLayerDolbyVision = false
    public var foldsDolbyVisionFEL = true
    public var objectAudioRendering: ObjectAudioRendering = .off
    public var rendersDTSXObjectAudio = true
    public var generatesBackgroundScrubPreviews = true
    public var httpHeaders: [String:String] = [:]
    public var autoplay = true
    public var preferredAudioLanguages: [String] = []
    public var isLive = false
    public var audioDelaySeconds = 0.0
    public init() {}
}
public struct LiveTelemetry {
    public var cachedBytes: Int64?
    public var droppedFrameCount: Int?, instantBitrateMbps: Double?, observedFps: Double?, forwardBufferSeconds: Double?
    public var networkTransferredBytes: Int64?, networkThroughputMbps: Double?, accumulatedFrameDelaySeconds: Double?
    public var demuxerBytesFetched: Int64 = 0, softwareCacheSourceEpoch: UInt64?, producerRestartCount = 0
    public init(drops: Int) { self.droppedFrameCount = drops }
}
public struct DecodedVideoFormat {
    public struct Frame { public let pixelFormat: String? = "yuv420p10le" }
    public let frame = Frame(), pixelBufferFormat = "x420"
    public init() {}
}
public struct TrackInfo: Equatable {
    public var id: Int; public var name: String; public var language: String? = nil
    public var sampleRate = 48000, channelLayout: String? = "stereo"
    public var codec = "aac"; public var channels = 2; public var isDefault = true; public var isForced = false
    public init(id: Int, name: String) { self.id = id; self.name = name }
}
public struct ChapterInfo: Equatable { public var name: String; public var startSeconds: Double }
public struct SubtitleRun { public var text: String }
public struct SubtitleImage: @unchecked Sendable {
    public let cgImage: CGImage; public let position: CGRect; public let canvasSize: CGSize
    public init(cgImage: CGImage, position: CGRect, canvasSize: CGSize = .zero) {
        self.cgImage = cgImage; self.position = position; self.canvasSize = canvasSize
    }
}
public enum SubtitleBody { case text(String), richText([SubtitleRun]), image(SubtitleImage) }
public struct SubtitleCue {
    public var id: Int; public var startTime: Double; public var endTime: Double; public var body: SubtitleBody
    public init(id: Int, startTime: Double, endTime: Double, body: SubtitleBody) {
        self.id = id; self.startTime = startTime; self.endTime = endTime; self.body = body
    }
}
public struct ExternalSubtitleTrack {
    public let url: URL
    public init(url: URL, name: String?, language: String?, httpHeaders: [String:String]) { self.url = url }
}
@MainActor public final class PreparedExternalSubtitle { public func discard() {} }
public struct SeekEvent {
    // 7.71.0 added the remote-command and Picture in Picture origins and `departure`, 7.78.0 the
    // timeline-origin rejection; the outcome cases are unchanged from 7.53.0.
    public enum Origin: Equatable { case programmatic, nativeScrub, deferred, remoteCommand, pictureInPicture }
    public enum Rejection: Equatable { case noActiveSession, liveWithoutDVR, sourceNotSeekable, beforeTimelineOrigin }
    public enum Outcome { case began, landed(renderedTime: Double), stalled, superseded, rejected(Rejection) }
    public var id: UInt64; public var origin: Origin; public var outcome: Outcome; public var target: Double
    public var departure: Double?
    public init(id: UInt64, origin: Origin = .programmatic, outcome: Outcome, target: Double, departure: Double? = nil) {
        self.id = id; self.origin = origin; self.outcome = outcome; self.target = target; self.departure = departure
    }
}
public final class AetherPlayerView: NSView {}
@MainActor public final class PlaybackClock {
    @Published public var currentTime = 0.0
    @Published public var sourceTime = 0.0
    @Published public var bufferedPosition = 0.0
    public init() {}
}
@MainActor public final class AetherEngine {
    public static var latest: AetherEngine!
    public enum OptionalComponent: String, CaseIterable {
        case dualLayerDolbyVision = "DualLayerDolbyVision", dolbyVisionFelCurves = "DolbyVisionFelCurves"
        case dolbyVisionStillReshaping = "DolbyVisionStillReshaping"
        case trueHDObjectAudio = "TrueHDObjectAudio", dtsxObjectAudio = "DTSXObjectAudio"
        public var traitName: String { rawValue }
        @MainActor public var isBuiltIn: Bool { AetherEngine.builtFeatures.contains(rawValue) }
    }
    public static var builtFeatures = Set<String>()
    public private(set) var lastOptions = LoadOptions()
    public func simulateDualDisk(budget: Int?) {
        lastOptions.forwardBufferSegments = 20
        lastOptions.sessionCacheByteBudget = budget
    }
    public var supportsCacheBackedStills = true
    public private(set) var scrubRequests: [Double] = []
    public private(set) var stillReleases = 0
    public func releaseScrubPreviewDecoders() async { stillReleases += 1 }
    public func vodScrubThumbnail(atSeconds seconds: Double, maxWidth: Int) async -> CGImage? {
        scrubRequests.append(seconds)
        return nil
    }
    public let clock = PlaybackClock()
    public struct PlaybackErrorInfo {
        public enum Kind { case softwarePipelineFailed, sourceRefused }
        public let kind: Kind
        public init(kind: Kind) { self.kind = kind }
    }
    public var errorInfo: PlaybackErrorInfo?
    public var isSessionReady = true
    @Published public var state = PlaybackState.idle
    @Published public var duration = 0.0
    @Published public var isBuffering = false
    @Published public var hasFirstFrameReadyForDisplay = false
    @Published public var audioTracks: [TrackInfo] = []
    @Published public var subtitleTracks: [TrackInfo] = []
    @Published public var activeAudioTrackIndex: Int?
    @Published public var activeSubtitleTrackIndex: Int?
    @Published public var mediaChapters: [ChapterInfo] = []
    @Published public var subtitleCues: [SubtitleCue] = []
    @Published public var secondarySubtitleCues: [SubtitleCue] = []
    @Published public var isSecondarySubtitleActive = false
    public var isSeeking = false
    public var isLive = false
    public var diagnostics = Diagnostics()
    public var residentRanges: [ClosedRange<Double>] = []
    @discardableResult nonisolated public static func prewarmDualLayerDolbyVision() async -> Bool { true }
    public var canSeek = true
    public var currentTime: Double { clock.currentTime }
    public var sourceTime: Double { clock.sourceTime }
    public var bufferedPosition: Double { clock.bufferedPosition }
    public var videoGravity = VideoGravity.resizeAspect
    public var volume: Float = 1
    public var softwareDisplaySize: CGSize?
    public var nativePlayerLayer: AVPlayerLayer?
    public var currentAVPlayer: AVPlayer?, currentAVPlayerItem: AVPlayerItem?
    public var sourceVideoPixelAspectRatio = 1.0
    public var sourceVideoWidth: Int32 = 1920, sourceVideoHeight: Int32 = 1080
    public var sourceContainerFormat: String?, sourceVideoCodecName: String?
    public var decodedVideoFormat: DecodedVideoFormat?, liveTelemetry: LiveTelemetry?
    public var sourceVideoFrameRate: Double? = 24
    public var videoFormat = VideoFormat.sdr, sourceVideoFormat = VideoFormat.sdr
    public var dynamicRangeState = VideoDynamicRangeState.confirmed(.sdr)
    public var nativeSubtitleRenditionsServed = false
    public var sourceDVProfile: Int?
    public var activeVideoDecoder: String?, activeAudioDecoder: String?
    public var audioDelivery = AudioDelivery.pcm
    public var videoRoute = "synthetic"
    public var softwareHostFramesEnqueued = 0
    /// 7.82.0: on by default; on iOS it also picks the native AVPlayer's background policy (AE#1080).
    public var backgroundPlaybackEnabled = true
    public var nativeAudioSessionActivationEnabled = false
    public private(set) var activatedAtLoad = false
    public var needsForegroundVideoRestore = false
    public private(set) var restoredAutoplay: [Bool] = []
    public var duringRestore: (() -> Void)?
    public enum CorrectionBehavior { case rebuild, refuse, ignore }
    public var correctionBehavior = CorrectionBehavior.rebuild
    public private(set) var correctionAttempts = 0
    public private(set) var playRequests = [PlaybackState]()
    public struct Correction { public let rebuilt: Bool }
    @discardableResult
    public func reloadAtCurrentPosition(applying change: (inout LoadOptions) -> Void) async throws -> Correction {
        correctionAttempts += 1
        switch correctionBehavior {
        case .refuse: throw NSError(domain: "synthetic", code: 1)
        case .ignore: return Correction(rebuilt: false)
        case .rebuild: break
        }
        change(&lastOptions)
        if case .error = state {
            lastOptions.autoplay = false
            errorInfo = nil
        }
        restoredAutoplay.append(lastOptions.autoplay)
        needsForegroundVideoRestore = false
        state = .loading
        duringRestore?()
        if case .error = state { throw NSError(domain: "synthetic", code: 2) }
        await Task.yield()
        try Task.checkCancellation()
        state = lastOptions.autoplay ? .playing : .paused
        return Correction(rebuilt: true)
    }
    private let seekSubject = PassthroughSubject<SeekEvent,Never>()
    public var seekEvents: AnyPublisher<SeekEvent,Never> { seekSubject.eraseToAnyPublisher() }
    public func send(_ event: SeekEvent) { seekSubject.send(event) }
    public init() throws { Self.latest = self }
    public func bind(view: AetherPlayerView) {}
    public func load(url: URL, startPosition: Double?, options: LoadOptions) async throws {
        lastOptions = options
        activatedAtLoad = nativeAudioSessionActivationEnabled
        needsForegroundVideoRestore = false
        audioDelaySeconds = options.audioDelaySeconds
        state = .loading; hasFirstFrameReadyForDisplay = false; clock.currentTime = startPosition ?? 0
    }
    public func play() { playRequests.append(state); state = .playing }
    public func pause() { state = .paused }
    public func stop() {
        state = .idle; hasFirstFrameReadyForDisplay = false; isSeeking = false
        clock.currentTime = 0; clock.sourceTime = 0; duration = 0
        audioTracks = []; subtitleTracks = []; activeAudioTrackIndex = nil; activeSubtitleTrackIndex = nil
        mediaChapters = []; subtitleCues = []; secondarySubtitleCues = []; isSecondarySubtitleActive = false
    }
    /// 7.82.0 (since 7.54.0): `seek(to:)` is `seek(to:exact: false)`. Records each request for the wrapper tests.
    public var seekRequests: [(seconds: Double, exact: Bool)] = []
    public func seek(to seconds: Double) async { await seek(to: seconds, exact: false) }
    public func seek(to seconds: Double, exact: Bool) async { seekRequests.append((seconds, exact)) }
    public func setRate(_ rate: Float) {}
    public private(set) var audioDelaySeconds = 0.0
    public func setAudioDelay(_ seconds: Double) { audioDelaySeconds = min(2, max(-2, seconds)) }
    public func selectAudioTrack(index: Int) { activeAudioTrackIndex = index }
    public func selectSubtitleTrack(index: Int) { activeSubtitleTrackIndex = index }
    public func clearSubtitle() { subtitleCues = []; activeSubtitleTrackIndex = nil }
    public func removeExternalSubtitleTrack(id: Int) {
        subtitleTracks.removeAll { $0.id == id }
        if activeSubtitleTrackIndex == id { clearSubtitle() }
    }
    public func clearSecondarySubtitle() { secondarySubtitleCues = []; isSecondarySubtitleActive = false }
    public func selectSecondarySubtitleTrack(index: Int) { isSecondarySubtitleActive = true }
    public func prepareExternalSubtitle(_ track: ExternalSubtitleTrack) async throws -> PreparedExternalSubtitle { .init() }
    public func commitExternalSubtitle(_ prepared: PreparedExternalSubtitle, secondary: Bool = false) throws -> TrackInfo { .init(id: 100000, name: "Prepared") }
    public func selectSidecarSubtitle(url: URL, httpHeaders: [String:String]?) {}
}

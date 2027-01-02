import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// The boundary between the apps and VortXAetherKit. This one file compiles into BOTH the framework and every
// app that offers AetherEngine, so the two copies always declare the same Objective-C selectors. The apps never
// link or import VortXAetherKit: they load it at runtime (AetherEngineLoader), only on a system the engine
// supports (iOS 18, tvOS 18, macOS 15), so the iOS 16 and macOS 14 floors keep working. The Objective-C runtime
// matches a protocol by name, so the framework's player class casts to the app's copy of this protocol.
// Only Foundation and platform view types cross: no AetherEngine type, and no class declared on both sides.

/// The engine's transport state.
@objc(VortXAetherBridgeState)
public enum VortXAetherBridgeState: Int {
    case idle, loading, playing, paused, seeking, ended, failed
}

/// SDK evidence, independent of completion of the async seek call.
@objc(VortXAetherSeekPhase)
public enum VortXAetherSeekPhase: Int {
    case began, landed, stalled, superseded, rejected
}

/// Error codes the framework reports in `VortXAetherBridgeErrorDomain`.
@objc(VortXAetherBridgeErrorCode)
public enum VortXAetherBridgeErrorCode: Int {
    /// A newer load, `cancelLoad()` or `stop()` replaced this load.
    case cancelled = 1
    /// The engine rejected or failed the load; the error's description says why.
    case loadFailed = 2
}

public let VortXAetherBridgeErrorDomain = "VortXAetherBridge"

#if os(macOS)
public typealias VortXAetherBridgeView = NSView
public typealias VortXAetherBridgeImage = NSImage
#else
public typealias VortXAetherBridgeView = UIView
public typealias VortXAetherBridgeImage = UIImage
#endif

/// Both sides interpret the actual kit's component names and device preferences the same way.
/// No AetherEngine type or compile-time assumption crosses the runtime framework boundary.
struct VortXAetherFeatures: Sendable {
    static let pictureKey = "vortx.aether.profile7"
    static let scrubKey = "vortx.aether.scrubStills"
    static let curves = "DolbyVisionFelCurves"
    static let dual = "DualLayerDolbyVision"
    static let automaticLayout = "auto"
    static let layouts = ["5.1.2", "5.1.4", "7.1.2", "7.1.4", "9.1.6"]

    var defaultPicture: String { hasCurves ? Self.curves : "off" }
    // A device can switch between kits without losing the viewer's original choice.
    func resolvedPicture(_ saved: String?) -> String {
        guard let saved else { return defaultPicture }
        return saved == Self.dual && !hasDualLayer ? defaultPicture : saved
    }
    static let defaultScrubStills = true

    let hasCurves: Bool
    let hasDualLayer: Bool
    let hasStills: Bool
    let trueHD: Bool
    let dtsX: Bool

    static var supportsSpatialAudio: Bool {
        if #available(iOS 26, tvOS 26, macOS 26, *) { return true }
        return false
    }

    init(_ names: [String], spatialAudio: Bool = VortXAetherFeatures.supportsSpatialAudio) {
        hasCurves = names.contains(Self.curves)
        hasDualLayer = names.contains(Self.dual)
        hasStills = names.contains("DolbyVisionStillReshaping")
        trueHD = spatialAudio && names.contains("TrueHDObjectAudio")
        dtsX = spatialAudio && names.contains("DTSXObjectAudio")
    }

    // A manual room configuration belongs to that specific combination of decoders.
    var audioKey: String { "vortx.aether.layout." + (trueHD ? "truehd" : "") + (dtsX ? "dtsx" : "") }
    var audioTitle: String? {
        if trueHD && dtsX { return "TrueHD Atmos and DTS:X" }
        if trueHD { return "TrueHD Atmos" }
        return dtsX ? "DTS:X" : nil
    }
}

/// Track dictionary keys for `audioTracks` / `subtitleTracks`.
public enum VortXAetherBridgeTrackKey {
    public static let id = "id"               // Int
    public static let title = "title"         // String
    public static let language = "language"   // String, empty when unknown
    public static let codec = "codec"         // String
    public static let channels = "channels"   // Int
    public static let isDefault = "isDefault" // Bool
    public static let isForced = "isForced"   // Bool
}

@MainActor
@objc(VortXAetherBridging)
public protocol VortXAetherBridging: NSObjectProtocol {
    /// A new player with its own engine, or the reason the engine could not start.
    static func makePlayer() throws -> VortXAetherBridging

    /// Query the kit without constructing a player. Earlier kits expose neither selector.
    @objc optional static func installedPlaybackFeatures() -> [String]
    @objc optional func requestScrubImage(at seconds: Double, current: @escaping () -> Bool,
                                         completion: @escaping (VortXAetherBridgeImage) -> Void)

    /// Background stills need explicit support for decoder release and pressure limits.
    @objc optional func requestPlaybackStill(at seconds: Double, current: @escaping () -> Bool,
                                           completion: @escaping (VortXAetherBridgeImage) -> Void)

    /// The view the engine presents into. Host it full screen; the engine swaps its layer per session.
    var view: VortXAetherBridgeView { get }

    /// State changes; the message is set for `.failed`.
    var onState: ((VortXAetherBridgeState, String?) -> Void)? { get set }
    /// Playback clock, the scrubber axis.
    var onTime: ((Double) -> Void)? { get set }
    var onDuration: ((Double) -> Void)? { get set }
    var onBuffering: ((Bool) -> Void)? { get set }
    /// Position buffered ahead on the same axis as `onTime`.
    var onBufferedPosition: ((Double) -> Void)? { get set }
    var onTracksChanged: (() -> Void)? { get set }
    var onFirstFrame: (() -> Void)? { get set }
    #if os(iOS) || os(tvOS)
    /// An opaque system AVKit controller for an actual display layer. Older
    /// kits without these selectors simply expose no Picture in Picture.
    @objc optional func observePictureInPicture(_ update: @escaping (NSObject?) -> Void)
    @objc optional func setPictureInPictureActive(_ active: Bool, controller: NSObject) -> Bool
    #endif
    #if os(tvOS)
    @objc optional func refreshPictureInPicture()
    #endif
    /// The text of the active subtitle cue at the displayed frame, or nil when none is showing.
    var onSubtitleText: ((String?) -> Void)? { get set }

    /// Recheck the caller's authority when the next queued load actually enters the engine.
    @objc optional func authoriseNextLoad(_ current: @escaping () -> Bool)
    /// One admitted retry can carry the viewer's requested offset into the opening options.
    @objc optional func prepareAudioDelayForNextLoad(_ read: @escaping () -> Double)
    /// One physical load only. Older kits retain their existing language selection.
    @objc optional func prepareAudioLanguagesForNextLoad(_ languages: [String])
    @objc optional func prepareVODForNextLoad(_ bytes: NSNumber?, seconds: NSNumber?, disc: Bool, dolbyVision: Bool, dualDisk: Bool)
    @objc optional func installEngineLog(_ receive: @escaping @Sendable (String) -> Void)
    @objc optional var ownsAudioSessionActivation: Bool { get }
    /// Only for an admitted return from background. Check authority again before resuming.
    @objc optional func restoreForegroundVideo(current: @escaping (Bool) -> Bool)
    /// The delay in the session's options. Some output routes cannot apply it immediately.
    @objc optional var requestedAudioDelaySeconds: Double { get }

    /// Opens a source. `startPosition` nil starts at the beginning; `autoplay` false holds the session paused
    /// until `play()`. The completion runs once, with nil on success, or an error in
    /// `VortXAetherBridgeErrorDomain` (`cancelled` when a newer load, `cancelLoad()` or `stop()` replaced it).
    func load(url: URL, headers: [String: String]?, live: Bool, startPosition: NSNumber?, autoplay: Bool,
              completion: @escaping (NSError?) -> Void)
    func cancelLoad()
    func play()
    func pause()
    func stop()
    /// `exact` true lands on `seconds` even on the route that otherwise lands on a nearby keyframe (AV1
    /// decoded in software); use it for a skip past an intro or credits and a chapter jump, not a scrub.
    func seek(to seconds: Double, exact: Bool, completion: (() -> Void)?)
    /// Optional for older runtime kits. The callback contains the SDK target and, only for
    /// .landed, rendered position. Both are seconds. Completion is never a landing receipt.
    @objc optional func seekReporting(to seconds: Double, exact: Bool,
        outcome: @escaping (VortXAetherSeekPhase, Double, Double) -> Void, completion: (() -> Void)?)
    func setRate(_ rate: Double)
    func setVideoSize(_ mode: String)
    /// Seconds; positive presents audio later than video. The engine clamps to +/-2 s.
    func setAudioDelay(_ seconds: Double)
    /// 0...1.
    var volume: Double { get set }
    /// Whether playback may go on once the app leaves the foreground (iOS: background audio, a native video's
    /// sound included; tvOS: Picture in Picture keepalive). Starts at the engine's own default, on.
    var keepsPlayingInBackground: Bool { get set }

    var currentTime: Double { get }
    var duration: Double { get }
    var canSeek: Bool { get }
    /// Physical seek lifetime, which can outlast the optimistic transport state.
    var isSeeking: Bool { get }
    /// Settlement of the last onTime snapshot. False for an optimistic, stalled or
    /// superseded seek even after isSeeking falls; true only with display evidence.
    var positionIsSettled: Bool { get }
    var bufferedPosition: Double { get }

    /// Tracks as dictionaries keyed by `VortXAetherBridgeTrackKey`.
    var audioTracks: [[String: Any]] { get }
    var subtitleTracks: [[String: Any]] { get }
    var activeAudioTrackID: NSNumber? { get }
    var activeSubtitleTrackID: NSNumber? { get }
    func selectAudioTrack(id: Int)
    func selectSubtitleTrack(id: Int)
    func clearSubtitle()
    var activeSecondarySubtitleTrackID: NSNumber? { get }
    func selectSecondarySubtitleTrack(id: Int)
    func clearSecondarySubtitle()
    /// Decode a bounded local text file, then commit only while its original caller still permits use.
    /// Success means native preparation and commit completed; no remote URL is opened by this API.
    func selectLocalSubtitle(url: URL, title: String, lang: String, secondary: Bool,
        permitsPreparation: @escaping @MainActor () -> Bool, permitsCommit: @escaping @MainActor () -> Bool, committedTrack: @escaping @MainActor (Int) -> Void, finishedCommit: @escaping @MainActor () -> Void, completion: @escaping (Bool) -> Void)
    func cancelSubtitlePreparation()
    func removeExternalSubtitleTrack(id: Int)
    func selectSidecarSubtitle(url: URL, headers: [String: String]?)
    /// Seconds; positive shows cues later.
    func setSubtitleDelay(_ seconds: Double)

    /// Observed stream dimensions and nominal frame rate; zero/nil when unmeasured.
    var videoWidth: Int { get }
    var videoHeight: Int { get }
    var videoFrameRate: NSNumber? { get }
    /// Stable presentation value: sdr, pq, hlg, dolbyVision or unknown.
    var videoDynamicRange: String { get }
    /// Container chapter dictionaries: title (String), start (Double), on the seek axis.
    var mediaChapters: [[String: Any]] { get }
    /// One on-demand sample. Older runtime kits simply omit the selector.
    @objc optional var playbackReadings: [String: Any] { get }
    var videoFormat: String { get }
    var sourceVideoFormat: String { get }
    var sourceDolbyVisionProfile: NSNumber? { get }
    var videoDecoder: String? { get }
    var audioDecoder: String? { get }
    var audioDelivery: String { get }
    var videoRoute: String { get }
    var isDolbyVisionPresented: Bool { get }
}

// Only primitive values cross the late-loaded Objective-C boundary. This describes one
// on-demand load, and is absent for restricted connections, live and local playback.
public struct VortXAetherCacheHint: Sendable {
    let bytes: Int64?
    let seconds: Double?
    let disc: Bool
    let dolbyVision: Bool
    let dualDisk: Bool
}

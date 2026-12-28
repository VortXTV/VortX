import AVFoundation
import Foundation

/// Low-rate, read-only playback evidence. Engines leave unsupported properties
/// nil so diagnostics can fail soft without changing playback behavior.
struct PlaybackDiagnostics: Sendable {
    var frameDropCount: Int?
    var decoderFrameDropCount: Int?
    var mistimedFrameCount: Int?
    var delayedFrameCount: Int?
    var avSync: Double?
    var totalAVSyncChange: Double?
    var pausedForCache: Bool?
    var cacheUnderrun: Bool?
    var cacheIdle: Bool?
    var cacheBufferingPercent: Int?
    var cacheDuration: Double?
    var hardwareDecoder: String?
    var estimatedVideoFPS: Double?
    var containerFPS: Double?
    var displayFPS: Double?
    var videoSyncMode: String?
    var videoSpeedCorrection: Double?
    var audioSpeedCorrection: Double?
    var audioOutput: String?
    var framePresentation: FramePresentationDiagnosticsSnapshot?

    var hasValues: Bool {
        frameDropCount != nil || decoderFrameDropCount != nil
            || mistimedFrameCount != nil || delayedFrameCount != nil
            || avSync != nil || cacheUnderrun != nil || hardwareDecoder != nil
            || framePresentation != nil
    }
}

/// Captured at the external-subtitle request, never reconstructed from whichever account is current
/// after extraction. Only the Bridge's original native binding can mint the mount receipt.
struct PlayerSubtitleAlignmentOwner: Sendable {
    let mount: CredentialPublicationOutbox.SubtitleMountOwner
    let account: CredentialScopeRegistry.Capture
    let applicationEpoch: UUID
    let profileID: UUID

    private init(mount: CredentialPublicationOutbox.SubtitleMountOwner,
                 account: CredentialScopeRegistry.Capture, applicationEpoch: UUID, profileID: UUID) {
        self.mount = mount; self.account = account
        self.applicationEpoch = applicationEpoch; self.profileID = profileID
    }

    @MainActor
    static func capture(core: CoreBridge, target: PlaybackMutationTarget) -> Self? {
        guard case .native(let original?) = target,
              let epoch = LegacyWatchOwnership.captureApplicationEpoch(),
              let mount = core.captureNativeSubtitleOwner(target, originalApplicationEpoch: epoch) else { return nil }
        return .init(mount: mount, account: original.credential,
                     applicationEpoch: epoch, profileID: original.profileID)
    }
}

/// Presentation authority only. A UUID distinguishes repeated requests for the same URL/load,
/// and the weak original player makes cancellation unable to touch a successor engine.
@MainActor
struct SubtitleAlignmentPresentationRequest {
    let id = UUID()
    /// Retires pre-engine byte preparation independently from the engine's actual load scope.
    let preparationCancellation = SubtitleEmbeddedExtractor.TimingWindowCancellation()
    let url: String
    let selectsRequestedFile: Bool
    weak var player: (any PlayerEngine)?
    var requestGeneration: UInt64?

    init(player: any PlayerEngine, url: String, selectsRequestedFile: Bool = false) {
        self.player = player; self.url = url; self.selectsRequestedFile = selectsRequestedFile
    }
}

struct PlayerAlignedSubtitleSelection: Sendable {
    let url: String
    let title: String
    let lang: String
}

enum PlayerSubtitleAlignmentResult: Sendable {
    case aligned, unavailable, unmatched, superseded, failed, needsStop

    var failureMessage: String? {
        switch self {
        case .aligned: return nil
        case .unavailable:
            return String(localized: "Automatic alignment is unavailable for this video and subtitle. Your current subtitles were kept.")
        case .unmatched:
            return String(localized: "No reliable timing match was found. Your current subtitles were kept.")
        case .superseded:
            return String(localized: "Playback or subtitle settings changed before alignment finished. Your current subtitles were kept.")
        case .needsStop:
            return String(localized: "Stop playback before trying alignment again.")
        case .failed:
            return String(localized: "Subtitle alignment failed. Try selecting the subtitle normally.")
        }
    }
}

/// The normal requested selection may load unchanged when a real alignment cannot be made.
/// This is distinct from the explicit alignment action, whose failure keeps the previous selection.
enum PlayerExternalSubtitleSelectionResult: Sendable {
    case aligned, selectedWithoutAlignment, failed, superseded, needsStop

    var succeeded: Bool {
        switch self {
        case .aligned, .selectedWithoutAlignment: return true
        case .failed, .superseded, .needsStop: return false
        }
    }
    var failureMessage: String? {
        switch self {
        case .aligned, .selectedWithoutAlignment: return nil
        case .failed: return String(localized: "Subtitle failed to load")
        case .superseded: return nil // A newer user/source/account decision owns the UI.
        case .needsStop: return PlayerSubtitleAlignmentResult.needsStop.failureMessage
        }
    }
}

/// One shared policy for both Apple chromes and both manual/preferred-language requests.
/// The normal file is already selected under an exact mount receipt before alignment starts.
/// A missing/poor reference keeps that selection; a retired owner or uncertain renderer is never success.
enum PlayerExternalSubtitleSelectionPolicy {
    enum Action: Sendable, Equatable { case aligned, keepRequestedSelection, superseded, needsStop }

    static func action(after result: PlayerSubtitleAlignmentResult) -> Action {
        switch result {
        case .aligned: return .aligned
        case .unavailable, .unmatched, .failed: return .keepRequestedSelection
        case .superseded: return .superseded
        case .needsStop: return .needsStop
        }
    }
}

/// The finite surface the player chrome drives playback through. Today the chrome (`PlayerScreen` on
/// iOS/Mac, `TVPlayerView` on tvOS) talks to the engine exclusively via `coordinator.player?.<method>`
/// plus an inbound string-keyed property-event bus (`MPVPlayerDelegate`). Every member below is something
/// the chrome already calls; this protocol just names that contract so a SECOND engine can satisfy it.
///
/// Why this exists: libmpv (`MPVMetalViewController`, vo=gpu-next/MoltenVK) cannot do true Dolby Vision
/// passthrough; it only tone-maps DV to SDR, and mpv's `target-colorspace-hint` double-frees MoltenVK
/// (see `MPVMetalViewController.syncDisplayDynamicRange`). AVFoundation (`AVPlayer`/`AVPlayerLayer`) does
/// native DV (Profile 5 / 8.x) and HDR EDR. So an AVPlayer-backed conformer plays DV + HTTP/HLS streams
/// through the SAME chrome, while libmpv stays the engine for torrents and everything AVFoundation can't
/// demux. `MPVMetalViewController` already implements every requirement here; the AVPlayer conformer maps
/// `AVPlayerItem` KVO + a periodic time observer onto the same `MPVProperty` event keys.
///
/// `@MainActor` + `AnyObject`: the chrome runs on the main actor and holds the engine as a `weak` reference,
/// exactly as `MPVMetalViewController` (a `UIViewController`/`NSViewController`) is held today.
@MainActor
protocol PlayerEngine: AnyObject {
    // Loading + transport
    /// yt-direct adaptive pair: load `url` (a video-only adaptive stream) with an EXTERNAL AUDIO SIDECAR
    /// merged in at load (mpv `--audio-files`). nil = no sidecar (identical to the 3-arg form). The libmpv
    /// engine mounts it; AVFoundation drops the sidecar because it cannot merge a second remote file.
    /// `reusing` is reserved for a proven retry of the same logical media request. Every unrelated load
    /// receives a fresh opaque token, returned atomically with the engine issue.
    @discardableResult
    func loadFile(_ url: URL, headers: [String: String]?, live: Bool, audioSidecar: URL?,
                  reusing loadToken: PlayerLoadToken?) -> PlayerLoadToken
    /// The logical request currently allowed to publish callbacks. nil means callbacks fail closed while
    /// the engine is between requests, was invalidated, or has stopped.
    var activeLoadToken: PlayerLoadToken? { get }
    /// Optional sharing authority must come from this exact engine's loaded token/mount.
    /// Unsupported engines fail closed; a UI-created lifetime is never load provenance.
    func captureSubtitleContributionLoad(for token: PlayerLoadToken) -> SubtitlePoolClient.ContributionLoad?
    func invalidateLoadToken()
    /// Configure the SOURCE-timeline second at which the next logical load should begin. AVPlayer consumes
    /// this before a remux mount is constructed; engines without a remux-origin path use the no-op default.
    /// The value is one-shot so an unrelated later title can never inherit an earlier resume point.
    func configureResumeOrigin(seconds: Double)
    /// Request ownership only: this active load already received the exact source-time origin.
    /// This does not prove that a frame landed or authorize saving progress.
    func ownsLoadResumeOrigin(seconds: Double) -> Bool
    /// Admit progress from a decoder-owned settled sample when its clock can publish targets.
    /// Engines with the historical progress contract retain the requested value by default.
    func admittedProgressPosition(_ requested: Double, owner: PlayerLoadToken?) -> Double?
    /// The launch site sets this from the stream's Dolby Vision flag BEFORE `loadFile`. The AVPlayer lane
    /// (true DV) uses it to switch the Apple TV into Dolby Vision mode before the item attaches; the libmpv
    /// lane renders DV as a tone-mapped PQ base layer, so it requests only HDR10 (a decoded-pixel pipeline
    /// cannot present true DV; flipping the panel to DV over tone-mapped PQ is the "fake DV" other players
    /// are criticized for).
    var contentIsDolbyVision: Bool { get set }
    /// True only for the app's full playback chrome. Embedded hero/trailer players leave
    /// this false, so a frame-presentation mitigation can never alter their renderer.
    var isFullPlayerPresentation: Bool { get set }
    func play()
    func pause()
    func togglePause()
    func seek(to seconds: Double)
    /// A stored resume offset is not a viewer scrub. libmpv overrides this to avoid the tvOS
    /// out-of-window user-seek cache-hold transaction; engines without that distinction use seek(to:).
    func seekForResume(to seconds: Double)
    /// A jump to a marked boundary (the end of a skipped intro, recap or credits, or a chapter start), chosen
    /// by `PlayerSeekPrecision`. AetherEngine overrides this so its AV1 software route lands on the boundary
    /// instead of a nearby keyframe; engines whose seeks already land on the target use seek(to:).
    func seekExactly(to seconds: Double)
    func seek(by seconds: Double)
    func setSpeed(_ speed: Double)
    func stop()

    // Video sizing
    func setVideoSize(_ mode: String)
    #if os(iOS)
    /// Temporary, linear magnification of the picture, independent of the saved aspect.
    func setPictureZoom(_ scale: CGFloat)
    #endif
    var videoSizeMode: String { get }

    // Tracks + subtitles
    func tracks(ofType type: String) -> [MPVTrack]
    /// Refresh both control inventories together. This does not promise a native atomic snapshot.
    func audioAndSubtitleTracks() -> (audio: [MPVTrack], subtitles: [MPVTrack])
    func setAudioTrack(_ id: Int)
    func setSubtitleTrack(_ id: Int)
    var supportsSecondarySubtitles: Bool { get }
    var primarySubtitleID: Int { get }
    var secondarySubtitleID: Int { get }
    func setSecondarySubtitleTrack(_ id: Int)
    func addExternalSubtitle(url: String, title: String, lang: String,
                             timeout: TimeInterval, completion: ((Bool) -> Void)?)
    var automaticSubtitleAlignmentAvailable: Bool { get }
    var alignedExternalSubtitle: PlayerAlignedSubtitleSelection? { get }
    func alignExternalSubtitle(url: String, title: String, lang: String,
                               owner: PlayerSubtitleAlignmentOwner,
                               completion: @escaping (PlayerSubtitleAlignmentResult) -> Void) -> UInt64?
    /// Normal requested add-on selection, separate from explicit keep-current alignment.
    func selectExternalSubtitleAutomatically(url: String, title: String, lang: String,
        owner: PlayerSubtitleAlignmentOwner?,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void) -> UInt64?
    /// Already-authorized local bytes; expected load/revision were captured before the pool await.
    /// Unsupported conformers fail without mounting or inventing a cancellation generation.
    func selectLocalExternalSubtitleAutomatically(_ source: PlayerLocalSubtitleSource,
        title: String, lang: String, owner: PlayerSubtitleAlignmentOwner?,
        expectedLoad: PlayerLoadToken, expectedRevision: UInt64,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void) -> UInt64?
    /// Explicit keep-current alignment from the same guarded bytes; never redownload the identity URL.
    func alignLocalExternalSubtitle(_ source: PlayerLocalSubtitleSource,
        title: String, lang: String, owner: PlayerSubtitleAlignmentOwner,
        expectedLoad: PlayerLoadToken, expectedRevision: UInt64,
        completion: @escaping (PlayerSubtitleAlignmentResult) -> Void) -> UInt64?
    /// Cancel only the original request issued by this same engine, including normal automatic selection.
    func cancelAutomaticSubtitleAlignment(ifRequestGeneration request: UInt64)
    /// Whether the currently selected subtitle path can apply `setSubDelay` live. libmpv supports this for
    /// every selected subtitle; AVPlayer supports it only while the VortX external-cue overlay is active.
    var subtitleDelayAvailable: Bool { get }
    /// Opaque revision for the current subtitle selection/timing intent, not a download cancellation token.
    /// Capture it with the original load/track/owner before preparing alignment; any intervening selection,
    /// timing edit or load transition retires that preparation. nil means this engine cannot provide it.
    /// Equality alone does not authorize applying a result: final load, track and owner admission is required.
    var subtitleAlignmentRevision: UInt64? { get }
    func setSubDelay(_ seconds: Double)

    // Subtitle timing seam (design 5.5, task A4). The defaults below fail closed: no events, no retained
    // reference, a delay reset that reports failure, and no prepared mount or reselect.
    /// Receives the automatic subtitle's mount and verdict events on the main actor. nil sends nothing.
    var subtitleTimingSink: PlayerSubtitleTimingSink? { get set }
    /// The reference the last automatic attempt of the current load was measured against.
    var retainedSubtitleReference: PlayerSubtitleReferenceSnapshot? { get }
    /// Writes the subtitle delay to exactly 0; true only once the player confirms the value.
    func resetSubtitleDelay(completion: @escaping @MainActor @Sendable (Bool) -> Void)
    /// Mounts and selects an app-prepared local subtitle file (a corrected or frame rate variant) for `mount`.
    /// The original file requires its worker-safe source permit through native admission and registration.
    /// Never aligns and never selects an embedded track. Returns the request number, or nil when refused;
    /// `completion` gets the mounted track id, or nil. The caller keeps `file` in place until the load ends.
    func mountPreparedLocalSubtitle(_ file: URL, mount: SubtitleMountID, title: String, lang: String,
        sourcePermit: (@Sendable () -> Bool)?,
        completion: @escaping @MainActor @Sendable (Int?) -> Void) -> UInt64?
    /// Selects again a file this player mounted for `id`, without mounting or aligning. False when unknown.
    func reselectMountedSubtitle(_ id: SubtitleMountID) -> Bool
    /// The automatic path's raw file of `url` is on screen: keep its track as `id`, so a return from a prepared
    /// file selects it again through `reselectMountedSubtitle`. Nothing when this player mounted no such file.
    func adoptMountedSubtitle(url: String, as id: SubtitleMountID)
    func setAudioDelay(_ seconds: Double)
    func applySubtitleStyle()

    // Community-subtitle fingerprint + learned-offset inputs (P3/P4). Read off the engine's own state; the
    // libmpv engine implements these against mpv properties, the AVPlayer engine takes the 0 defaults below
    // (its path can't apply sub-delay or extract embedded text, so a 0/absent value is correct there).
    func containerFrameRate() -> Double
    func mediaDurationSeconds() -> Double
    func currentSubDelaySeconds() -> Double

    // Chapters + media info
    func chapters() -> [MPVChapter]
    func mediaSummary() -> (width: Int, height: Int, audioCodec: String, audioChannels: Int)
    /// Active selected/decoded media evidence for the shared read-only metadata pills.
    func playbackMetadataFacts() -> PlaybackMetadataFacts
    func playbackStats() -> [(String, String)]
    func playbackDiagnostics() -> PlaybackDiagnostics

    // Decode + audio routing
    func setHardwareDecoding(_ on: Bool)
    var hardwareDecoding: Bool { get }
    func setAudioOutputMode(_ mode: AudioOutputMode)

    // Trickplay + HDR availability
    func captureFrameJPEGData(maxWidth: CGFloat, completion: @escaping (Data?) -> Void)
    var hdrAvailable: Bool { get }

    /// The LIVE playback position in seconds, read straight off the engine (mpv `time-pos` / AVPlayer
    /// currentTime). Used by the wall-clock trickplay capture driver so it can grab a frame at the true
    /// position even when the engine's timePos event stream is sparse/coalesced. 0 before playback.
    var playbackPositionSeconds: Double { get }

    /// Live audio volume, 0...100 (mpv `volume` scale; the AVPlayer engine maps 0...1 <-> 0...100). Set-only
    /// via setVolume; the getter reflects the last applied value so the chrome slider stays in sync.
    func setVolume(_ volume0to100: Double)
    /// Mute / unmute the live audio output without losing the volume level.
    func setMuted(_ muted: Bool)

    #if os(iOS)
    /// iOS-only: force the player into landscape (or back). tvOS is always landscape; macOS has no rotation.
    func setOrientation(landscape: Bool)
    #endif
}

extension PlayerEngine {
    /// The mounted player can differ from the preference after fallback.
    var diagnosticLane: String {
        #if VORTX_AETHER_ENGINE
        if self is AetherEngineController { return "aether" }
        #endif
        if self is AVPlayerEngineController { return "avplayer" }
        if self is MPVMetalViewController { return "libmpv" }
        return "unknown"
    }

    func captureSubtitleContributionLoad(for token: PlayerLoadToken) -> SubtitlePoolClient.ContributionLoad? { nil }
    /// Engines with cached inventories retain their existing per-type behavior. libmpv overrides
    /// this requirement to avoid walking its native track list twice in one chrome refresh.
    func audioAndSubtitleTracks() -> (audio: [MPVTrack], subtitles: [MPVTrack]) {
        (tracks(ofType: "audio"), tracks(ofType: "sub"))
    }

    func seekForResume(to seconds: Double) { seek(to: seconds) }
    func seekExactly(to seconds: Double) { seek(to: seconds) }

    /// libmpv receives its resume as an ordinary post-load seek. Origin-aware engines override this.
    func configureResumeOrigin(seconds: Double) {}
    func ownsLoadResumeOrigin(seconds: Double) -> Bool { false }
    func admittedProgressPosition(_ requested: Double, owner: PlayerLoadToken?) -> Double? { requested }

    /// libmpv is the established full-capability path. The AVPlayer conformer overrides this with its
    /// current-track external-overlay state, so adding the capability does not widen every concrete engine.
    var supportsSecondarySubtitles: Bool { self is MPVMetalViewController }
    var primarySubtitleID: Int { (self as? MPVMetalViewController)?.primarySubtitleID ?? -1 }
    /// libmpv's primary held selected but hidden, or -1. Other engines never hold a hidden track.
    var hiddenPrimarySubtitleID: Int { (self as? MPVMetalViewController)?.hiddenPrimarySubtitleID ?? -1 }
    var secondarySubtitleID: Int { (self as? MPVMetalViewController)?.secondarySubtitleID ?? -1 }
    func setSecondarySubtitleTrack(_ id: Int) { (self as? MPVMetalViewController)?.setSecondarySubtitleTrack(id) }
    /// Applies a load-time subtitle decision. libmpv holds the chosen track selected and switches only its
    /// visibility, so a later On never reselects a demuxer stream; other engines select the track or Off.
    func applySubtitleDecision(track: Int, visible: Bool) {
        if let mpv = self as? MPVMetalViewController {
            mpv.setSubtitleTrack(track, visible: visible)
        } else {
            setSubtitleTrack(visible ? track : -1)
        }
    }
    var subtitleDelayAvailable: Bool { true }

    /// Unsupported conformers must not accidentally grant automatic-alignment authority with a fixed zero.
    var subtitleAlignmentRevision: UInt64? { nil }

    var subtitleTimingSink: PlayerSubtitleTimingSink? { get { nil } set { } }
    var retainedSubtitleReference: PlayerSubtitleReferenceSnapshot? { nil }
    func resetSubtitleDelay(completion: @escaping @MainActor @Sendable (Bool) -> Void) { completion(false) }
    func mountPreparedLocalSubtitle(_ file: URL, mount: SubtitleMountID, title: String, lang: String,
        sourcePermit: (@Sendable () -> Bool)?,
        completion: @escaping @MainActor @Sendable (Int?) -> Void) -> UInt64? {
        completion(nil)
        return nil
    }
    func reselectMountedSubtitle(_ id: SubtitleMountID) -> Bool { false }
    func adoptMountedSubtitle(url: String, as id: SubtitleMountID) {}

    /// Unsupported engines issue no automatic request; concrete MPV/AVKit conformers retire their own.
    func cancelAutomaticSubtitleAlignment(ifRequestGeneration request: UInt64) {}

    var automaticSubtitleAlignmentAvailable: Bool { false }
    var alignedExternalSubtitle: PlayerAlignedSubtitleSelection? { nil }
    func alignExternalSubtitle(url: String, title: String, lang: String,
                               owner: PlayerSubtitleAlignmentOwner,
                               completion: @escaping (PlayerSubtitleAlignmentResult) -> Void) -> UInt64? {
        completion(.unavailable)
        return nil
    }

    /// Normal add-on selection: MPV mounts the exact requested file, then aligns under its receipt.
    /// AVKit retains its ordinary selection path; this does not advertise alignment capability there.
    func selectExternalSubtitleAutomatically(url: String, title: String, lang: String,
        owner: PlayerSubtitleAlignmentOwner?,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void
    ) -> UInt64? {
        if let mpv = self as? MPVMetalViewController {
            guard let owner else { completion(.superseded); return nil }
            return mpv.selectExternalSubtitleAutomatically(url: url, title: title, lang: lang,
                owner: owner, completion: completion)
        }
        addExternalSubtitle(url: url, title: title, lang: lang) {
            completion($0 ? .selectedWithoutAlignment : .failed)
        }
        return nil
    }

    func selectLocalExternalSubtitleAutomatically(_ source: PlayerLocalSubtitleSource,
        title: String, lang: String, owner: PlayerSubtitleAlignmentOwner?,
        expectedLoad: PlayerLoadToken, expectedRevision: UInt64,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void
    ) -> UInt64? {
        completion(.failed)
        return nil
    }

    func alignLocalExternalSubtitle(_ source: PlayerLocalSubtitleSource,
        title: String, lang: String, owner: PlayerSubtitleAlignmentOwner,
        expectedLoad: PlayerLoadToken, expectedRevision: UInt64,
        completion: @escaping (PlayerSubtitleAlignmentResult) -> Void
    ) -> UInt64? {
        completion(.unavailable)
        return nil
    }

    /// The chrome calls `addExternalSubtitle(url:title:lang:)` (the rest defaulted). Protocol requirements
    /// can't carry default values, so this convenience forwards to the full requirement, needed once the
    /// chrome holds the engine as `any PlayerEngine`. `MPVMetalViewController`'s own defaulted overload still
    /// wins when the engine is referenced as the concrete type.
    func addExternalSubtitle(url: String, title: String, lang: String) {
        addExternalSubtitle(url: url, title: title, lang: lang, timeout: 20, completion: nil)
    }

    /// The form the chrome actually uses: 3 named args plus a trailing `completion` closure (timeout
    /// defaulted). A trailing-closure call binds to this overload, not the no-completion one above.
    func addExternalSubtitle(url: String, title: String, lang: String, completion: ((Bool) -> Void)?) {
        addExternalSubtitle(url: url, title: title, lang: lang, timeout: 20, completion: completion)
    }

    @discardableResult
    func loadFile(_ url: URL, headers: [String: String]?, live: Bool) -> PlayerLoadToken {
        loadFile(url, headers: headers, live: live, audioSidecar: nil, reusing: nil)
    }

    @discardableResult
    func loadFile(_ url: URL, headers: [String: String]?, live: Bool,
                  audioSidecar: URL?) -> PlayerLoadToken {
        loadFile(url, headers: headers, live: live, audioSidecar: audioSidecar, reusing: nil)
    }

    // Default no-op fingerprint/offset inputs for engines that don't surface them (the AVPlayer engine).
    // `MPVMetalViewController`'s concrete implementations override these.
    func containerFrameRate() -> Double { 0 }
    func mediaDurationSeconds() -> Double { 0 }
    func currentSubDelaySeconds() -> Double { 0 }
    func playbackDiagnostics() -> PlaybackDiagnostics { PlaybackDiagnostics() }
    func playbackMetadataFacts() -> PlaybackMetadataFacts { PlaybackMetadataFacts() }

    /// Default 0 for any engine that doesn't override (the wall-clock capture driver falls back to the
    /// chrome's own `currentTime` when this is 0). Both concrete engines override with the real position.
    var playbackPositionSeconds: Double { 0 }

    /// Default no-op for engines that don't track the flag. BOTH concrete engines override with a stored
    /// property: `MPVMetalViewController` reads it in `syncDisplayDynamicRange` (requests HDR10 for its
    /// tone-mapped DV output), and `AVPlayerEngineController` reads it in `loadFile` to switch the Apple TV
    /// into Dolby Vision mode BEFORE the item is attached (covers native DV MP4/MOV/HLS, not just the remux).
    var contentIsDolbyVision: Bool { get { false } set { } }

    /// Engines without the libmpv/Metal presentation lane intentionally ignore this hint.
    var isFullPlayerPresentation: Bool { get { false } set { } }
}

/// `MPVMetalViewController` already implements every `PlayerEngine` member, so this is a pure conformance
/// declaration with zero behavior change. If it ever fails to compile, the protocol drifted from the engine.
extension MPVMetalViewController: PlayerEngine {}

#if os(iOS) || os(tvOS)
/// Shared audio-session setup for the AVPlayer engine path (iOS + tvOS). AVPlayer / AVPlayerViewController
/// negotiate the hardware output format themselves, so this path does NOT need the route-aware channel /
/// sample-rate policy that libmpv's audiounit AO requires (`MPVMetalViewController.configureAudioSession`).
/// It only has to:
///   1. Claim `.playback` + `.moviePlayback` so PiP, background, and locked-screen audio work (PiP refuses
///      to start without an active `.playback` session), and
///   2. Advertise multichannel content so the system can pass through Dolby Atmos / multichannel PCM (#78)
///      AND apply AirPods head-tracked Spatial Audio (#88).
/// `setSupportsMultichannelContent(true)` is a capability HINT, not a re-route: it is benign on HDMI / eARC /
/// built-in-speaker routes (the system already negotiates those) and never downmixes a real receiver. It just
/// unlocks the spatial / multichannel layout on routes that can take it (chiefly AirPods). Idempotent across
/// engines because only one player is live at a time, so a libmpv -> AVPlayer hand-off is safe.
enum AVPlayerAudioSession {
    static func activateForMovie(airPlayVideo: Bool = false) {
        let session = AVAudioSession.sharedInstance()
        do {
            #if os(iOS)
            do {
                try session.setCategory(.playback, mode: .moviePlayback,
                                        policy: airPlayVideo ? .longFormVideo : .default, options: [])
            } catch {
                // A route can change while the player is mounting. Keep local audio available.
                try session.setCategory(.playback, mode: .moviePlayback, options: [])
            }
            #else
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            #endif
            try session.setActive(true)
            // iOS min is 16.0 and tvOS min is 26.x, both above the 15.0 floor of this API, so no #available
            // guard is needed. #78 Atmos passthrough + #88 AirPods Spatial.
            try? session.setSupportsMultichannelContent(true)
        } catch {
            // Fail-soft: inline playback still works; only PiP / background audio / spatial negotiation degrade.
        }
    }
}
#endif

import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// SwiftUI's controller-representable protocol differs by platform; alias it so the struct body is
// shared and only the make/update/dismantle methods (whose names differ) branch below.
#if canImport(UIKit)
typealias PlatformViewControllerRepresentable = UIViewControllerRepresentable
#elseif canImport(AppKit)
typealias PlatformViewControllerRepresentable = NSViewControllerRepresentable
#endif

struct MPVMetalPlayerView: PlatformViewControllerRepresentable {
    @ObservedObject var coordinator: Coordinator
    private var startsPaused = false
    private var startOriginSeconds: Double?
    private var holdsDisplayMode = false

    init(coordinator: Coordinator) {
        self.coordinator = coordinator
    }

    /// Shared construction + wiring of the player controller (identical on every platform).
    private func makeController(_ context: Context) -> MPVMetalViewController {
        let mpv = MPVMetalViewController()
        mpv.playDelegate = coordinator
        mpv.nativePlaybackLease = coordinator.nativePlaybackLease
        mpv.playUrl = coordinator.playUrl
        mpv.playHeaders = coordinator.playHeaders
        mpv.playUrlLive = coordinator.playLive
        mpv.playAudioSidecarURL = coordinator.playAudioSidecar
        mpv.contentIsDolbyVision = coordinator.contentIsDolbyVision
        mpv.dolbyVisionFallbackInfo = coordinator.dolbyVisionFallbackInfo
        mpv.startMuted = coordinator.muted
        mpv.previewAudio = coordinator.previewAudio
        mpv.previewSoundProfile = context.environment.playerPreviewSound
        mpv.startPaused = startsPaused
        mpv.keepsDisplayMode = holdsDisplayMode
        mpv.playStartOrigin = startOriginSeconds
        mpv.loopPlayback = coordinator.loops
        mpv.probeChannel = coordinator.probeChannel
        mpv.forceFillVideo = coordinator.forceFill
        let coord = context.coordinator
        mpv.onSingleTap = { [weak coord] in coord?.onTap?() }
        context.coordinator.player = mpv
        return mpv
    }

    #if canImport(UIKit)
    func makeUIViewController(context: Context) -> MPVMetalViewController { makeController(context) }
    func updateUIViewController(_ controller: MPVMetalViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: MPVMetalViewController, coordinator: Coordinator) {
        if coordinator.muted, coordinator.player === controller { coordinator.onPropertyChange = nil }
        controller.stop()
    }
    #elseif canImport(AppKit)
    func makeNSViewController(context: Context) -> MPVMetalViewController { makeController(context) }
    func updateNSViewController(_ controller: MPVMetalViewController, context: Context) {}
    static func dismantleNSViewController(_ controller: MPVMetalViewController, coordinator: Coordinator) {
        if coordinator.muted, coordinator.player === controller { coordinator.onPropertyChange = nil }
        controller.stop()
    }
    #endif

    public func makeCoordinator() -> Coordinator {
        coordinator
    }

    func play(_ url: URL, headers: [String: String]? = nil, audioSidecar: URL? = nil, isDolbyVision: Bool = false) -> Self {
        coordinator.playUrl = url
        coordinator.playHeaders = headers
        coordinator.playAudioSidecar = audioSidecar
        coordinator.contentIsDolbyVision = isDolbyVision
        return self
    }

    func live(_ live: Bool) -> Self {
        coordinator.playLive = live
        return self
    }

    /// Opt-in transport carry; ambient previews and ordinary mounts keep their defaults.
    func initiallyPaused(_ paused: Bool) -> Self {
        var copy = self
        copy.startsPaused = paused
        return copy
    }

    /// Opt-in: open the initial load AT this source-time origin (mpv per-file `start`) instead of at zero
    /// followed by a post-first-frame resume seek. Surfaces that never call it keep the zero-origin open.
    func startOrigin(_ seconds: Double?) -> Self {
        var copy = self
        copy.startOriginSeconds = seconds
        return copy
    }

    /// A trailer in the full player: play it in whatever mode the TV already shows. A short clip never
    /// renegotiates HDMI, which blanks the picture and cuts the sound.
    func keepsDisplayMode(_ keeps: Bool) -> Self {
        var copy = self
        copy.holdsDisplayMode = keeps
        return copy
    }

    /// Hero-preview only (#44): mount this libmpv instance muted and looping for an ambient background
    /// trailer clip. The main player never calls this, so its audio + auto-next behaviour is unchanged.
    func muted(_ muted: Bool, loop: Bool = false, previewAudio: Bool = false) -> Self {
        coordinator.muted = muted
        coordinator.previewAudio = muted && previewAudio
        coordinator.loops = loop
        return self
    }

    /// Ambient hero clip only: narrate this instance's probe lines under its own channel, so a decorative
    /// trailer's buffering / playing / endfile events are never read as the real player's. The main player
    /// never calls this and keeps the "player" channel every existing diagnostic already greps for.
    func probeChannel(_ channel: StaticString) -> Self {
        coordinator.probeChannel = channel
        return self
    }

    /// Hero-preview only (#44): crop-to-fill so the ambient clip fills the whole hero band instead of a small
    /// letterboxed box. Never called by the main player, so real playback aspect is unchanged.
    func videoFill(_ fill: Bool) -> Self {
        coordinator.forceFill = fill
        return self
    }

    func onPropertyChange(_ handler: @escaping (any PlayerEngine, String, Any?, PlayerLoadToken) -> Void) -> Self {
        coordinator.onPropertyChange = handler
        return self
    }

    /// Compatibility form for non-transactional surfaces such as muted hero trailers.
    func onPropertyChange(_ handler: @escaping (any PlayerEngine, String, Any?) -> Void) -> Self {
        coordinator.onPropertyChange = { engine, name, data, _ in handler(engine, name, data) }
        return self
    }

    func onTap(_ handler: @escaping () -> Void) -> Self {
        coordinator.onTap = handler
        return self
    }

    @MainActor
    public final class Coordinator: MPVPlayerDelegate, ObservableObject {
        // `any PlayerEngine` so the same Coordinator + chrome can be driven by either the libmpv
        // controller or an AVFoundation engine; whichever is assigned here is what the chrome talks to.
        /// Resolve the captured launch owner once per mount. Apply before native autoplay,
        /// including a fallback that creates a different player during the same session.
        var openingSound: (() -> PlayerSoundOpening)?
        let audioDelay = PlayerAudioDelaySession()
        var audioDelayAtOpen: (() -> Double?)?
        private(set) var mountedSoundCeiling = 100
        weak var player: (any PlayerEngine)? {
            didSet {
                guard let player, !muted, let opening = openingSound?() else { return }
                mountedSoundCeiling = opening.preferences.ceiling
                let delay: (() -> Double?)? = audioDelayAtOpen.map { _ in
                    { [weak self] in self?.audioDelayAtOpen?() }
                }
                #if VORTX_AETHER_ENGINE
                (player as? AetherEngineController)?.audioDelayAtOpen = delay
                #endif
                if let mpv = player as? MPVMetalViewController {
                    mpv.openingSound = opening
                    mpv.audioDelayAtOpen = delay
                } else {
                    player.setVolume(opening.level)
                    if opening.muted { player.setMuted(true) }
                }
            }
        }

        weak var nativePlaybackLease: UsenetNodeClient.OperationLease?
        private var requestedPlayURL: URL?
        var playUrl : URL? {
            get {
                guard let requestedPlayURL,
                      UsenetNodeClient.OperationLease.admitsMedia(requestedPlayURL, lease: nativePlaybackLease)
                else { return nil }
                return requestedPlayURL
            }
            set { requestedPlayURL = newValue }
        }
        var playHeaders: [String: String]?
        var playLive = false
        /// yt-direct adaptive pair: external audio stream mounted with the (video-only) playUrl at load.
        var playAudioSidecar: URL?
        /// Dolby Vision flag for the launching stream; copied onto the controller in makeController so the
        /// libmpv lane requests DV display mode for DV content on the FIRST load, not just source switches.
        var contentIsDolbyVision = false
        /// Real (non-guessed) DV-profile evidence for the launching stream, copied onto the controller in
        /// makeController alongside `contentIsDolbyVision`. Set by `demoteAVPlayerToMPV` (PlayerScreen /
        /// TVPlayerView) from the outgoing AVPlayer's own remux parse just before this Coordinator's mpv
        /// controller is (re)created; every other caller leaves it at `.unknown`, the same fail-soft
        /// default `MPVMetalViewController.dolbyVisionFallbackInfo` already had.
        var dolbyVisionFallbackInfo = DVPlaybackPolicy.DolbyVisionFallbackInfo.unknown
        /// Hero-preview only (#44): start the libmpv instance muted / looping for an ambient background clip.
        var muted = false
        var previewAudio = false
        var loops = false
        /// Ambient hero clip only (#44): crop-to-fill so the clip fills the whole hero band, never letterboxed.
        var forceFill = false
        /// The VXProbe channel the controller narrates under; "player" is the real playback surface.
        var probeChannel: StaticString = "player"
        var onPropertyChange: ((any PlayerEngine, String, Any?, PlayerLoadToken) -> Void)?
        var onTap: (() -> Void)?

        /// Transfer the exact proposed source to this load. A delayed engine open must
        /// recheck the original lease, even if another source has since taken its place.
        func prepareNativeLoad(_ url: URL, lease: UsenetNodeClient.OperationLease?, on player: any PlayerEngine) {
            (player as? MPVMetalViewController)?.nativePlaybackLease = lease
            let admission = UsenetNodeClient.OperationLease.nativeAdmission(for: url, lease: lease)
            (player as? AVPlayerEngineController)?.nextNativeMediaAdmission = admission
            #if VORTX_AETHER_ENGINE
            (player as? AetherEngineController)?.nextNativeMediaAdmission = admission
            #endif
        }

        func play(_ url: URL) {
            guard let player, UsenetNodeClient.OperationLease.admitsMedia(url, lease: nativePlaybackLease) else { return }
            prepareNativeLoad(url, lease: nativePlaybackLease, on: player)
            player.loadFile(url, headers: playHeaders, live: playLive)
        }

        func propertyChange(propertyName: String, data: Any?, loadToken: PlayerLoadToken) {
            guard let player,
                  PlayerLoadProvenanceState.accepts(
                    callbackToken: loadToken, activeToken: player.activeLoadToken
                  ) else { return }

            // Check the accepted load. The proposed replacement can already
            // own the surface when an old progress or terminal event arrives.
            guard (player as? MPVMetalViewController)?.nativeMediaAdmission?() != false,
                  (player as? AVPlayerEngineController)?.nativeMediaAdmission?() != false else { return }
            if let decoder = player as? any PlexMultipartDecoder, let edition = decoder.multipartPlayback {
                guard let event = edition.event(propertyName, data: data, token: loadToken, on: decoder) else { return }
                self.onPropertyChange?(player, event.0, event.1, loadToken)
            } else {
                self.onPropertyChange?(player, propertyName, data, loadToken)
            }
        }
    }
}

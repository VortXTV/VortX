#if os(iOS) || os(tvOS)
import AVFoundation
import UIKit

/// The active full-screen player is the sole owner. In particular, an ambient preview, the
/// outgoing side of a replacement or an old interruption cannot claim the system session.
@MainActor
final class ApplePlaybackLifecycle: NSObject {
    struct Owner: Equatable {
        let player: ObjectIdentifier
        let load: PlayerLoadToken
        let generation: UInt64?
    }
    typealias Policy = ApplePlaybackContinuity<Owner>
    static let shared = ApplePlaybackLifecycle()
    private let policy = Policy(
        begin: { LoopbackPlaybackAssertion.begin(for: $0, onExpiration: $1) },
        end: { LoopbackPlaybackAssertion.end() },
        stop: { VortxNativeServer.stopOnBackground() })
    private var monitor: Task<Void, Never>?

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(interruption(_:)),
            name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance())
    }

    @objc private nonisolated func interruption(_ note: Notification) {
        MainActorNotificationDelivery.deliver(note) { [weak self] note in
            guard let self, let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                policy.interruptionBegan()
            case .ended:
                let raw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                policy.interruptionEnded(
                    shouldResume: AVAudioSession.InterruptionOptions(rawValue: raw).contains(.shouldResume),
                    active: UIApplication.shared.applicationState == .active)
            @unknown default: break
            }
        }
    }

    func mount(_ id: UUID, current: @escaping @MainActor () -> Policy.Input?) {
        policy.mount(id, current: current)
    }

    func owns(_ id: UUID) -> Bool { policy.owns(id) }
    func manages(_ player: MPVMetalViewController) -> Bool {
        policy.currentOwner?.player == ObjectIdentifier(player)
    }
    func unmount(_ id: UUID) {
        guard policy.owns(id) else { return }
        monitor?.cancel()
        monitor = nil
        policy.unmount(id)
    }

    func episode(_ id: UUID, player: (any PlayerEngine)?, load: PlayerLoadToken) {
        // AVPlayer claims the session at item attach, and the optional adapter owns its own load.
        // A reused mpv controller alone has no new setup pass between episodes.
        guard let mpv = player as? MPVMetalViewController, mpv.replacedMediaForAudio,
              UIApplication.shared.applicationState == .active else { return }
        policy.episode(id, owner: Owner(player: ObjectIdentifier(mpv), load: load, generation: mpv.playbackInfoGeneration))
    }

    func background() {
        guard !policy.inBackground else { return }
        monitor?.cancel()
        monitor = nil
        policy.background(now: ProcessInfo.processInfo.systemUptime)
        guard policy.needsCheck, monitor == nil else { return }
        monitor = Task { @MainActor [weak self] in
            while let self, policy.needsCheck {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard !Task.isCancelled else { return }
                policy.check(now: ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    func foreground() {
        guard policy.inBackground else { return }
        monitor?.cancel()
        monitor = nil
        policy.foreground()
    }

    func resumeAfterStartup() {
        guard monitor == nil, policy.resumeWhenReady(publication: VortxNativeServer.nativeDownloadPublication) else { return }
        // Graceful shutdown can occupy the server queue for up to four seconds. Bound the
        // wait and let the existing same-source revalidation own the actual media remount.
        monitor = Task { @MainActor [weak self] in
            for _ in 0..<24 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard !Task.isCancelled, let self,
                      policy.resumeWhenReady(publication: VortxNativeServer.nativeDownloadPublication)
                else { return }
            }
            self?.policy.cancelResume()
        }
    }

    func confirmPlaying(_ id: UUID) { policy.confirmPlaying(id) }

    func hostRecovery(_ id: UUID) -> Policy.HostRecovery {
        guard !StremioServer.isCustom else { return .none }
        return policy.hostRecovery(id, publication: VortxNativeServer.nativeDownloadPublication)
    }

    /// Inspect the physical input, which can be a local proxy even when the displayed source is remote.
    /// Only the current listener's origin is handed to UIKit, never the path, headers or provider URL.
    static func input(player: (any PlayerEngine)?, url: URL, authorized: Bool, playing: Bool,
                      viewerPaused: Bool, audible: Bool) -> Policy.Input? {
        guard let player, let load = player.activeLoadToken else { return nil }
        var generation: UInt64?
        var media = url
        var pip = false
        var startingPiP = false
        var permitted = authorized
        var running = playing
        if let mpv = player as? MPVMetalViewController {
            guard !mpv.startMuted else { return nil }
            generation = mpv.playbackInfoGeneration
            media = mpv.continuitySource ?? url
            permitted = permitted && mpv.nativeMediaAdmission?() != false
            running = running && !mpv.requestedPauseIntent
        } else if let av = player as? AVPlayerEngineController {
            generation = av.currentItemGeneration
            pip = av.isPictureInPictureActive
            startingPiP = av.pictureInPictureTransition == .starting
            permitted = permitted && av.nativeMediaAdmission?() != false
            running = running && av.player.timeControlStatus != .paused
        }
        #if VORTX_AETHER_ENGINE
        if let adapter = player as? AetherEngineController {
            generation = adapter.continuityGeneration
            media = adapter.continuityOrigin ?? url
            pip = adapter.pictureInPicture.isPictureInPictureActive
            startingPiP = adapter.pictureInPicture.pictureInPictureTransition == .starting
            permitted = permitted && adapter.permitsContinuity
        }
        #endif
        let owner = Owner(player: ObjectIdentifier(player), load: load, generation: generation)
        var input = Policy.Input(owner: owner)
        input.authorized = permitted
        input.playing = running
        input.restoreAfterPark = player is MPVMetalViewController
        #if VORTX_AETHER_ENGINE
        if let adapter = player as? AetherEngineController, adapter.player?.restoreForegroundVideo != nil {
            input.restoreVideo = { [weak adapter] current in
                adapter?.player?.restoreForegroundVideo?(current: current)
            }
        }
        #endif
        input.viewerPaused = viewerPaused
        input.audible = audible && player.replayMute == false
        input.pictureInPicture = pip
        input.startingPictureInPicture = startingPiP
        #if os(iOS)
        input.backgroundAudio = PlaybackSettings.keepPlayingInBackground
        #else
        input.backgroundAudio = false
        #endif
        if !StremioServer.isCustom, let base = VortxNativeServer.publishedBaseURL,
           let origin = URL(string: base), let publication = VortxNativeServer.nativeDownloadPublication,
           media.scheme == "http", media.host == origin.host, media.port == origin.port,
           media.user == nil, media.password == nil {
            let proxy = media != url && (url.scheme == "https" || url.scheme == "http") && url.host != origin.host
            input.host = .init(url: origin, publication: publication, proxy: proxy)
        }
        input.pause = { [weak player] in player?.pause() }
        input.play = { [weak player] in player?.play() }
        input.activate = { [weak player] in
            guard let player, player.activeLoadToken == load else { return }
            #if VORTX_AETHER_ENGINE
            // The bare-layer kit already activates at the play gate and on interruption recovery.
            if let adapter = player as? AetherEngineController,
               adapter.player?.ownsAudioSessionActivation == true { return }
            #endif
            if let mpv = player as? MPVMetalViewController {
                mpv.restorePlaybackAudio()
            } else {
                // The mounted driver already owns its route policy, including external video.
                try? AVAudioSession.sharedInstance().setActive(true)
            }
        }
        return input
    }
}
#endif

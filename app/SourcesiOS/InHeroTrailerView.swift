import SwiftUI

/// In-hero auto-play trailer for the iOS / iPad / Mac detail page and Home billboard (#44). It plays a
/// libmpv-playable trailer URL: a DIRECT (non-YouTube) trailer stream, or the server's `/yt/{id}` resolver
/// URL (owner FINAL architecture: the FULL trailer resolved on demand through the app's own server route and
/// played NATIVELY, the same path our YouTube URL playback uses). The muted ambient loop is now that same
/// full `/yt` trailer; the retired R2 `/clip` billboard snippet is gone (owner directive).
/// This is the PRIMARY iOS/Mac hero-trailer path on every server-capable build; the WKWebView IFrame twin
/// (`InHeroYouTubeTrailerView`) is only the Lite/no-server fallback. (The tvOS twin `TVInHeroTrailerView` is
/// the only libmpv hero-clip path on its platform, since tvOS has no web view.)
///
/// A looping libmpv layer, silent by default, fades in over the still backdrop after the hero
/// settles. The still art underneath is the permanent fallback, so a missing / slow / blocked clip never
/// leaves the band black.
///
/// Two loop modes (matching tvOS): pass `window` for a short SILENT WINDOW (the DETAIL hero shows a brief
/// snippet), or leave it nil for the whole muted trailer on a built-in `loop-file=inf` loop (the HOME
/// featured hero). The same view serves both so the home + detail heroes share one decorative libmpv layer.
///
/// Gating + fallback (mirrors tvOS exactly):
///   • The caller gates on the `stremiox.autoplayTrailers` setting + `accessibilityReduceMotion`, and only
///     mounts this view when a trailer's `playableURL` resolved, so reduced-motion / setting-off / no-server
///     never starts a clip.
///   • The clip plays only when the embedded server is reachable (checked async on appear). On the Lite
///     build there is no `/yt` route, so `TrailerRequest.playableURL` is nil and the caller never builds
///     this view: it cleanly no-ops to the still backdrop.
///   • If libmpv reports a load failure (`endFileError`, e.g. resolution failed), the clip hides and the
///     still backdrop stays. No error is ever surfaced.
///
/// Lifecycle: a dedicated lightweight libmpv `Coordinator` is created per mounted instance and torn down
/// when the view disappears. Keyed on the trailer URL so rotating A -> B rebuilds the layer for B rather
/// than painting A's clip over B's backdrop.
struct InHeroTrailerView: View {
    /// The resolved trailer playable URL ({serverBase}/yt/{id} or a direct stream). The caller guarantees
    /// it is non-nil (so the Lite build, where it is nil, never reaches here).
    let url: URL
    /// The hero band height the clip must fill, matched to the backdrop so the cross-fade is seamless.
    let height: CGFloat

    /// When set, play a short SILENT WINDOW instead of the whole trailer: seek to `start` on reveal and
    /// re-seek back to `start` every time playback passes `start + length`, so the band shows a brief
    /// ambient snippet that loops. The detail hero uses this. When nil, the whole trailer loops via mpv's
    /// own `loop-file=inf` (the HOME hero uses that, full muted trailer).
    var window: (start: Double, length: Double)? = nil
    var audioSidecar: URL?
    var volume: Double?
    /// The idle gate changes independently of the source and never restarts the clip.
    var allowSound = true
    var timing = TrailerTiming("auto")
    var isCurrent: @MainActor () -> Bool = { true }
    var playbackFailed: @MainActor () -> Void = {}
    @Environment(\.homeTrailerFocus) private var trailerFocus
    @Environment(\.playerPreviewSound) private var previewSound
    @StateObject private var presentation = TrailerPresentation()
    @State private var displayedLoad: PlayerLoadToken?

    private var soundAllowed: Bool { presentation.soundAllowed(inline: allowSound) }

    private var expandAction: TrailerExpandAction? {
        guard showClip, bufferingGrace.ticket == nil, !presentation.expanded, let displayedLoad else { return nil }
        return TrailerExpandAction(owner: ObjectIdentifier(presentation), audible: soundEnabled) {
            presentation.expand(focus: trailerFocus, audible: soundEnabled) {
                guard showClip, bufferingGrace.ticket == nil, !failed, serverReady, isCurrent(),
                      let player = coordinator.player else { return false }
                return player.activeLoadToken == displayedLoad && coordinator.playUrl == url
                    && coordinator.playAudioSidecar == audioSidecar && !FullscreenPlaybackGate.shared.playerActive
            }
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    /// A dedicated looping libmpv instance for the ambient clip. Created and torn down with
    /// the view, never shared with the main player's coordinator.
    @StateObject private var coordinator = MPVMetalPlayerView.Coordinator()

    /// "A fullscreen player is up" signal. This hero view stays MOUNTED under a presented player (the
    /// browse UI is not torn down by fullScreenCover / the Mac host), so without this gate the clip's
    /// libmpv instance kept decoding + re-fetching its looping 1080p trailer beneath the whole movie:
    /// micro stutter and audio crackle on every stream. The clip unmounts while a player is active and
    /// remounts (with a fresh reveal fade) when playback closes.
    @ObservedObject private var playbackGate = FullscreenPlaybackGate.shared

    /// Flips true once the clip has actually started decoding AND the start-delay beat has passed, which
    /// cross-fades it in over the still backdrop. Gating the reveal on real playback means a clip that never
    /// loads (offline server, resolver miss) simply never appears, leaving the still art.
    @State private var showClip = false
    @State private var trailerVideoProgress = TrailerVideoProgress<PlayerLoadToken>()
    @State private var pausedLoad: PlayerLoadToken?
    @State private var bufferingGrace = TrailerBufferingGrace<PlayerLoadToken>()
    @State private var firstOutputAt: TimeInterval?
    @State private var soundEnabled = false
    @State private var soundRequested = false
    /// Set if libmpv reports a load failure: keeps the clip hidden so the still backdrop stays visible
    /// instead of a frozen black surface.
    @State private var failed = false
    /// Set after the async reachability probe confirms the embedded server is up. The clip is only mounted
    /// when the server is online (a YouTube `/yt` trailer needs the server to resolve it).
    @State private var serverReady = false
    /// Cross-fade duration for the clip reveal.
    private static let fadeDuration: Double = 0.6

    /// A loopback URL (the in-process `/yt` resolver) needs the embedded server up; a remote URL (the public
    /// `trailer.vortx.tv/yt` resolver or a direct stream) does not, so it can mount immediately.
    private var isLoopbackURL: Bool {
        let host = (url.host ?? "").lowercased()
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    var body: some View {
        ZStack {
            if serverReady, !failed, !playbackGate.playerActive {
                // The looping libmpv surface. Opacity-gated (not conditionally mounted) so the
                // player keeps decoding behind the scrim while we wait for the start-delay beat; revealing
                // it is a pure cross-fade with no reload.
                MPVMetalPlayerView(coordinator: coordinator)
                    .play(url, audioSidecar: audioSidecar)
                    // Only a silent full-length backdrop loops. Audible trailers end on the still art.
                    .muted(true, loop: window == nil && volume == nil, previewAudio: volume != nil)
                    .videoFill(true)   // fill the WHOLE hero band, never a small letterboxed box (owner ask)
                    .probeChannel("trailer")   // diag-21: the hero trailer must not impersonate [player] in the diag log
                    .onPropertyChange { engine, name, data, owner in
                        guard serverReady, !failed, scenePhase == .active, !FullscreenPlaybackGate.shared.playerActive,
                              engine === coordinator.player, engine.activeLoadToken == owner else { return }
                        if let displayedLoad, displayedLoad != owner { hidePreview() }
                        handleProperty(engine, name, data, owner: owner)
                    }
                    // The viewport creates a hosting controller with a fresh environment.
                    .environment(\.playerPreviewSound, previewSound)
                    .trailerViewport(presentation)
                    .allowsHitTesting(false)   // ambient: never in the tap path
                    .overlay(scrim.trailerChrome())
                    .opacity(showClip ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: Self.fadeDuration), value: showClip)
                    .preference(key: TrailerExpandKey.self, value: expandAction)
                    .preference(key: TrailerExpandedKey.self, value: presentation.expanded)
                    .preference(key: TrailerBackdropMovingKey.self, value: showClip && volume != nil && bufferingGrace.ticket == nil)
                    .preference(key: TrailerBackdropPlayingKey.self,
                                value: showClip && soundAllowed && soundEnabled && bufferingGrace.ticket == nil)
                    .preference(key: TrailerBackdropBufferingHoldKey.self,
                                value: bufferingGrace.ticket?.holdsRotation == true)
            }
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .clipped()
        // Rebuild the whole layer (new coordinator, restarted delay) when the trailer changes, so A's clip
        // never lingers over B's backdrop.
        .id(url)
        .onValueChange(of: soundAllowed) { allowed in
            if !allowed { mutePreview() }
        }
        .onValueChange(of: scenePhase) { phase in
            if phase != .active { hidePreview() }
        }
        .task(id: bufferingGrace.ticket == nil ? displayedLoad : nil) {
            guard let owner = displayedLoad, bufferingGrace.ticket == nil,
                  await trailerVideoProgress.waitForPreviewStall(owner: owner),
                  !Task.isCancelled, displayedLoad == owner, bufferingGrace.ticket == nil else { return }
            // Decode can resume on this same load, but the still art and controls own a stalled hero.
            hidePreview(finished: !isCurrent())
        }
        .task(id: bufferingGrace.ticket) {
            guard let ticket = bufferingGrace.ticket else { return }
            do { try await Task.sleep(until: ticket.expires, clock: .continuous) } catch { return }
            guard !Task.isCancelled, scenePhase == .active, !playbackGate.playerActive,
                  displayedLoad == ticket.owner,
                  bufferingGrace.expire(ticket, owner: ticket.owner) else { return }
            DiagnosticsLog.log("trailer", "preview returned to artwork reason=cache_wait")
            // The same decoder may still recover. Only a terminal event retires it.
            hidePreview(finished: !isCurrent(), preservingCachePause: true)
        }
        .onDisappear {
            serverReady = false
            hidePreview()
        }
        .task(id: url) {
            guard !Task.isCancelled else { return }
            serverReady = false
            hidePreview()
            pausedLoad = nil
            failed = false
            guard isCurrent() else { return }
            // A REMOTE url (the public trailer.vortx.tv/yt resolver or a direct CDN stream) does NOT need the
            // embedded server, so mount it IMMEDIATELY. Only a loopback /yt URL (resolved by the in-process
            // server) waits on the reachability probe. iOS previously gated even remote clips on the localhost probe, adding 0-4s of
            // start latency; tvOS already scopes this to loopback - this ports that fix (owner: start < 1s).
            if isLoopbackURL {
                if await StremioServer.isOnline(), !Task.isCancelled, isCurrent() { serverReady = true }
            } else {
                serverReady = true
            }
        }
        // A fullscreen player presented over this hero just unmounted the clip (libmpv torn down). Reset
        // the reveal beat so the clip re-runs its decode-gated fade-in when it remounts after playback
        // closes, instead of flashing a black not-yet-decoding surface at full opacity.
        // Single-parameter onChange form: the iOS target deploys to 16.0, where the zero-parameter
        // iOS 17 overload does not exist (it broke the CI iOS build).
        .onValueChange(of: playbackGate.playerActive) { active in
            if active { hidePreview() }
        }
        // Decorative ambient layer; the hero title / actions carry the accessible content.
        .accessibilityHidden(true)
    }

    /// The scrim the moving clip carries so the title / logo / meta / synopsis stay legible over video.
    /// A moving clip has bright motion the still backdrop does not, so this scrim is tuned to match OR
    /// EXCEED the still-backdrop scrim (see the hero `backdrop` overlays): a deeper vertical fade, a top
    /// scrim for the chrome discs, and a leading fade for the title column. Without the top scrim and the
    /// deeper mid stops the logo looked washed out / covered once the clip faded in (owner report), even
    /// though the details paint ABOVE the clip in the ZStack.
    private var scrim: some View {
        ZStack {
            LinearGradient(stops: [
                .init(color: .clear, location: 0.0),
                .init(color: Theme.Palette.canvas.opacity(0.30), location: 0.45),
                .init(color: Theme.Palette.canvas.opacity(0.62), location: 0.72),
                .init(color: Theme.Palette.canvas.opacity(0.90), location: 0.90),
                .init(color: Theme.Palette.canvas, location: 1.0),
            ], startPoint: .top, endPoint: .bottom)
            LinearGradient(colors: [Theme.Palette.canvas.opacity(0.45), .clear],
                           startPoint: .top, endPoint: .center)
            LinearGradient(colors: [Theme.Palette.canvas.opacity(0.6), .clear],
                           startPoint: .leading, endPoint: .center)
        }
        .allowsHitTesting(false)
    }

    /// Start and finish the reveal on video activity. A sleeping task must never
    /// unmute a frozen frame or a preview that has already ended.
    private func handleProperty(_ engine: any PlayerEngine, _ name: String, _ data: Any?, owner: PlayerLoadToken) {
        switch name {
        case MPVProperty.timePos:
            guard !failed, !FullscreenPlaybackGate.shared.playerActive,
                  let event = data as? PlayerTimePositionEvent, event.loadToken == owner,
                  pausedLoad != owner, !bufferingGrace.isCachePaused(owner),
                  let mpv = engine as? MPVMetalViewController,
                  let count = mpv.trailerDrawableCount(for: event.loadToken) else { return }
            let now = ProcessInfo.processInfo.systemUptime
            switch trailerVideoProgress.observe(owner: event.loadToken, seconds: event.seconds,
                                               drawables: count, uptime: now, active: event.transportSettled) {
            case .waiting:
                return
            case .moving:
                guard isCurrent() else { hidePreview(finished: true); return }
                if bufferingGrace.ticket?.owner == owner { bufferingGrace.rendered(owner: owner) }
                // Never unmute from an idle callback alone. The current load must still be rendering.
                if TrailerPreviewAudio.mayReveal(visible: showClip, allowed: soundAllowed, volume: volume,
                                                 covered: FullscreenPlaybackGate.shared.playerActive), let volume {
                    if !soundRequested {
                        soundRequested = true
                        mpv.setVolume(volume)
                        mpv.setMuted(false)
                        soundEnabled = mpv.trailerSoundEnabled
                    } else if trailerVideoProgress.shouldSampleSound(at: now) {
                        mpv.repairTrailerSound(for: event.loadToken)
                        let audible = mpv.trailerSoundEnabled
                        if audible != soundEnabled { soundEnabled = audible }
                    }
                }
                if let firstOutputAt {
                    if !showClip, now - firstOutputAt >= timing.revealDelay(tv: false) {
                        let facts = mpv.mediaSummary()
                        presentation.videoSize = CGSize(width: facts.width, height: facts.height)
                        displayedLoad = event.loadToken
                        withAnimation(reduceMotion ? nil : .easeOut(duration: Self.fadeDuration)) { showClip = true }
                    }
                    if let window, event.seconds >= window.start + window.length {
                        engine.seek(to: window.start)
                    }
                } else {
                    firstOutputAt = now
                    if let window { engine.seek(to: window.start) }
                }
            case .recover:
                hidePreview()
                guard engine.activeLoadToken == owner else { return }
                guard isCurrent() else { failed = true; return }
                engine.seek(to: event.seconds)
            case .stop:
                if isCurrent() { playbackFailed() }
                DiagnosticsLog.log("trailer", "preview returned to artwork reason=video_stalled")
                hidePreview(finished: true)
            }
        case MPVProperty.pause:
            guard let paused = data as? Bool else { return }
            pausedLoad = paused ? owner : nil
            if paused {
                trailerVideoProgress.interrupted(owner: owner)
                hidePreview()
            }
        case MPVProperty.pausedForCache:
            guard let paused = data as? Bool else { return }
            if paused { trailerVideoProgress.interrupted(owner: owner) }
            bufferingGrace.cachePauseChanged(paused, owner: owner,
                revealed: showClip && displayedLoad == owner, audible: soundAllowed && soundEnabled)
            // Retain the title first. Only a new moving frame can restore sound.
            if paused && soundRequested { mutePreview() }
        case MPVProperty.endFileError:
            if isCurrent() { playbackFailed() }
            DiagnosticsLog.log("trailer", "preview returned to artwork reason=engine_error")
            hidePreview(finished: true)
        case MPVProperty.endFileEof:
            // An address that stops short of its clip must not be offered to the next preview.
            if isCurrent(), let reached = trailerVideoProgress.reachedPosition(owner: owner),
               YouTubeDirectResolver.endedEarly(url, at: reached) { playbackFailed() }
            DiagnosticsLog.log("trailer", "preview returned to artwork reason=eof")
            hidePreview(finished: true)
        default:
            break
        }
    }

    private func mutePreview() {
        // Retire stale artwork even if the player has already advanced to another load.
        if displayedLoad == nil || displayedLoad == coordinator.player?.activeLoadToken {
            coordinator.player?.setMuted(true)
        }
        soundRequested = false
        soundEnabled = false
    }

    private func hidePreview(finished: Bool = false, preservingCachePause: Bool = false) {
        if !preservingCachePause { bufferingGrace = .init() }
        presentation.close()
        mutePreview()
        displayedLoad = nil
        firstOutputAt = nil
        showClip = false
        if finished { failed = true }
    }
}

import SwiftUI

/// In-hero auto-play trailer for the **tvOS** detail page (#44), the parity twin of the iOS / iPad / Mac
/// `InHeroTrailerView`. tvOS has no WKWebView, so the YouTube IFrame embed the touch surfaces use cannot
/// run here; this plays whatever DIRECT URL it is handed through **libmpv**. `TrailerRequest.playableURL`
/// yields either a direct (non-YouTube) stream or the native `{serverBase}/yt/{id}` full-trailer resolver
/// URL (the SAME path the Trailer button plays; the retired R2 `trailer.vortx.tv/clip` snippet is gone,
/// owner directive); a resolve miss 404s into the `endFileError` -> still-backdrop fallback below. See
/// TrailerRequest.swift.
///
/// A looping libmpv layer, silent by default, fades in over the still backdrop after the hero
/// appears, the same ambient treatment iOS gives. The still art underneath is the permanent fallback, so a
/// missing / slow / blocked clip never leaves the band black.
///
/// Loop mode: both the HOME and DETAIL heroes now leave `window` nil and loop the WHOLE muted trailer via a
/// built-in `loop-file=inf` loop (owner directive: the ambient background loop IS the full `/yt` trailer,
/// muted, not a short snippet). The `window` short-silent-window mode is retained for any caller that wants a
/// brief looped beat, but is no longer used by the shipping heroes.
///
/// Gating + fallback (mirrors iOS exactly):
///   • The caller gates on the `stremiox.autoplayTrailers` setting + `accessibilityReduceMotion`, and only
///     mounts this view when a trailer exists, so reduced-motion / setting-off never starts a clip.
///   • Only LOOPBACK urls (the embedded node server) wait on an async server-reachability probe; remote
///     urls (the `/clip` resolver, a direct CDN stream) mount immediately, so the Lite build
///     (`VORTX_NO_EMBEDDED_SERVER`) plays remote clips like any other target.
///   • If libmpv reports a load failure (`endFileError`, e.g. ytdl extraction failed), the clip hides and
///     the still backdrop stays.
///
/// tvOS focus / RemoteCatcher invariant: this layer is purely decorative. It is NON-focusable, takes no
/// hit-testing, and holds no `@FocusState`, so it never enters the focus path or competes with the player's
/// focus engine. The hero's title / actions remain the focusable, accessible content.
///
/// Lifecycle: a dedicated lightweight libmpv `Coordinator` is created per mounted instance and torn down
/// when the view disappears (SwiftUI dismantles `MPVMetalPlayerView`, which calls `stop()`), so the preview
/// never leaks a player or holds the streaming server busy. Keyed on the trailer URL so navigating A -> B
/// rebuilds the layer for B rather than painting A's clip over B's backdrop.
struct TVInHeroTrailerView: View {
    /// The resolved trailer playable URL (the `/clip` resolver mp4 or a direct stream). The caller
    /// guarantees it is non-nil.
    let url: URL

    /// When set, play a short SILENT WINDOW instead of the whole trailer: seek to `start` on reveal and
    /// re-seek back to `start` every time playback passes `start + length`, so the band shows a brief
    /// ambient snippet that loops. The detail hero uses this (owner: detail = short window). When nil,
    /// the whole trailer loops via mpv's own `loop-file=inf` (the HOME hero uses that, full muted trailer).
    var window: (start: Double, length: Double)? = nil
    var audioSidecar: URL?
    var volume: Double?
    /// The idle gate changes independently of the source and never restarts the clip.
    var allowSound = true
    var timing = TrailerTiming("auto")
    var isCurrent: @MainActor () -> Bool = { true }
    var playbackFailed: @MainActor () -> Void = {}
    /// True at the end of the clip, false when it cannot play. What follows is the page's choice, so it never repeats.
    var onEnd: (@MainActor (Bool) -> Void)?
    @Environment(\.homeTrailerFocus) private var trailerFocus
    @Environment(\.playerPreviewSound) private var previewSound
    @StateObject private var presentation = TrailerPresentation()
    @State private var displayedLoad: PlayerLoadToken?

    private var soundAllowed: Bool { presentation.soundAllowed(inline: allowSound) }

    private var expandAction: TrailerExpandAction? {
        guard showClip, !presentation.expanded, let displayedLoad else { return nil }
        return TrailerExpandAction(owner: ObjectIdentifier(presentation), audible: soundEnabled) {
            presentation.expand(focus: trailerFocus, audible: soundEnabled) {
                guard showClip, !failed, serverReady, isCurrent(), let player = coordinator.player else { return false }
                return player.activeLoadToken == displayedLoad && coordinator.playUrl == url
                    && coordinator.playAudioSidecar == audioSidecar && !FullscreenPlaybackGate.shared.playerActive
            }
        }
    }

    @ReducedMotion private var reduceMotion

    /// A dedicated looping libmpv instance for the ambient clip. Created and torn down with
    /// the view, never shared with the main player's coordinator.
    @StateObject private var coordinator = MPVMetalPlayerView.Coordinator()

    /// Flips true once the clip has actually started decoding AND the start-delay beat has passed, which
    /// cross-fades it in over the still backdrop. Gating the reveal on real playback means a clip that never
    /// loads (offline server, ytdl miss) simply never appears, leaving the still art.
    @State private var showClip = false
    @State private var trailerVideoProgress = TrailerVideoProgress<PlayerLoadToken>()
    @State private var pausedLoad: PlayerLoadToken?
    @State private var cachePausedLoad: PlayerLoadToken?
    @State private var firstOutputAt: TimeInterval?
    @State private var soundEnabled = false
    @State private var soundRequested = false
    /// Set if libmpv reports a load failure: keeps the clip hidden so the still backdrop stays visible
    /// instead of a frozen black surface.
    @State private var failed = false
    /// Gate for mounting the libmpv surface. For a REMOTE url (the `trailer.vortx.tv` resolver or a direct
    /// CDN stream) this flips true immediately (no embedded server is involved). For a LOOPBACK url (the
    /// embedded node server) it flips true only after the async reachability probe confirms that server is up.
    @State private var serverReady = false
    /// Cross-fade duration for the clip reveal.
    private static let fadeDuration: Double = 0.6

    /// True when the URL points at the on-device embedded server (loopback): those URLs require the
    /// in-process node server to be up. A remote host (the `trailer.vortx.tv` resolver, a direct CDN
    /// stream) is NOT loopback and plays without any embedded server. Used to scope the `isOnline()` gate.
    private static func isLoopback(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    var body: some View {
        ZStack {
            if serverReady, !failed {
                // The looping libmpv surface. Opacity-gated (not conditionally mounted) so the
                // player keeps decoding behind the scrim while we wait for the start-delay beat; revealing
                // it is a pure cross-fade with no reload.
                MPVMetalPlayerView(coordinator: coordinator)
                    .play(url, audioSidecar: audioSidecar)
                    // Only a silent full-length backdrop loops. Audible trailers end on the still art.
                    .muted(true, loop: window == nil && volume == nil && onEnd == nil, previewAudio: volume != nil)
                    .videoFill(true)   // fill the WHOLE hero band, never a small letterboxed box (owner ask)
                    // Ambient, decorative clip: log under [trailer], never [player]. Its buffering /
                    // playing / endfile lines interleaved with the real player's in an exported device
                    // log and read as extra phantom playbacks.
                    .probeChannel("trailer")
                    .onPropertyChange { engine, name, data, owner in
                        guard serverReady, !failed, engine === coordinator.player, engine.activeLoadToken == owner else { return }
                        if let displayedLoad, displayedLoad != owner { hidePreview() }
                        handleProperty(engine, name, data, owner: owner)
                    }
                    // The viewport creates a hosting controller with a fresh environment.
                    .environment(\.playerPreviewSound, previewSound)
                    .trailerViewport(presentation)
                    .allowsHitTesting(false)   // ambient: never in the focus / hit path
                    .overlay(scrim.trailerChrome())
                    .opacity(showClip ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: Self.fadeDuration), value: showClip)
                    .preference(key: TrailerExpandKey.self, value: expandAction)
                    .preference(key: TrailerExpandedKey.self, value: presentation.expanded)
                    .preference(key: TrailerBackdropMovingKey.self, value: showClip)
                    .preference(key: TrailerBackdropPlayingKey.self, value: showClip && soundAllowed && soundEnabled)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Rebuild the whole layer (new coordinator, restarted delay) when the trailer changes, so A's clip
        // never lingers over B's backdrop.
        .id(url)
        .onValueChange(of: soundAllowed) { allowed in
            if !allowed { mutePreview() }
        }
        .task(id: displayedLoad) {
            guard let owner = displayedLoad, await trailerVideoProgress.waitForPreviewStall(owner: owner),
                  !Task.isCancelled, displayedLoad == owner else { return }
            // A future moving frame can restart the reveal, even on this same load.
            hidePreview(finished: !isCurrent())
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
            cachePausedLoad = nil
            failed = false
            guard isCurrent() else { return }
            // The `isOnline()` precondition exists only for EMBEDDED-server URLs (the loopback torrent /
            // proxy node server): those genuinely can't play until that in-process server has booted. A
            // REMOTE url (the public `trailer.vortx.tv` resolver or a direct CDN trailer stream) needs no
            // embedded server, so gating it on `isOnline()` wrongly blocked the clip when the user has no /
            // an offline streaming server. Mount remote URLs straight away and let libmpv's own fetch (and
            // its `endFileError` -> backdrop fallback) be the only gate; only loopback URLs wait on the
            // embedded server. (On the Lite build a YouTube resolver URL is remote, so Lite GAINS trailers.)
            NSLog("[tvtrailer] mount loopback=%@ windowed=%@",
                  Self.isLoopback(url) ? "yes" : "no", window == nil ? "no" : "yes")
            if Self.isLoopback(url) {
                if await StremioServer.isOnline(), !Task.isCancelled, isCurrent() { serverReady = true }
            } else {
                serverReady = true
            }
        }
        // Decorative ambient layer; the hero title / actions carry the accessible content.
        .accessibilityHidden(true)
    }

    /// The scrim the moving clip carries. It is based on the tvOS `FullBleedBackdrop` scrim but tuned
    /// slightly DEEPER (and with an added top scrim) because a moving clip has bright motion the still art
    /// does not, so the logo / meta / synopsis (which paint ABOVE this clip) stay legible once it fades in
    /// (owner report: the clip appeared to cover the details). Still-art legibility is unchanged.
    private var scrim: some View {
        ZStack {
            LinearGradient(stops: [
                .init(color: .clear, location: 0.0),
                .init(color: Theme.Palette.canvas.opacity(0.28), location: 0.50),
                .init(color: Theme.Palette.canvas.opacity(0.62), location: 0.78),
                .init(color: Theme.Palette.canvas.opacity(0.92), location: 1.0),
            ], startPoint: .top, endPoint: .bottom)
            LinearGradient(colors: [Theme.Palette.canvas.opacity(0.40), .clear],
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
                  pausedLoad != owner, cachePausedLoad != owner,
                  let mpv = engine as? MPVMetalViewController,
                  let count = mpv.trailerDrawableCount(for: event.loadToken) else { return }
            let now = ProcessInfo.processInfo.systemUptime
            switch trailerVideoProgress.observe(owner: event.loadToken, seconds: event.seconds,
                                               drawables: count, uptime: now, active: event.transportSettled) {
            case .waiting:
                return
            case .moving:
                guard isCurrent() else { hidePreview(finished: true); return }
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
                    if !showClip, now - firstOutputAt >= timing.revealDelay(tv: true) {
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
                end(whole: false)
            }
        case MPVProperty.pause, MPVProperty.pausedForCache:
            guard let paused = data as? Bool else { return }
            if name == MPVProperty.pause { pausedLoad = paused ? owner : nil }
            else { cachePausedLoad = paused ? owner : nil }
            if paused {
                trailerVideoProgress.interrupted(owner: owner)
                hidePreview()
            }
        case MPVProperty.endFileError:
            if isCurrent() { playbackFailed() }
            DiagnosticsLog.log("trailer", "preview returned to artwork reason=engine_error")
            end(whole: false)
        case MPVProperty.endFileEof:
            // An address that stops short of its clip must not be offered to the next preview.
            if isCurrent(), let reached = trailerVideoProgress.reachedPosition(owner: owner),
               YouTubeDirectResolver.endedEarly(url, at: reached) { playbackFailed() }
            end(whole: true)
        default:
            break
        }
    }

    private func end(whole: Bool) {
        let current = isCurrent()
        hidePreview(finished: true)
        if current { onEnd?(whole) }
    }

    private func mutePreview() {
        // Retire stale artwork even if the player has already advanced to another load.
        if displayedLoad == nil || displayedLoad == coordinator.player?.activeLoadToken {
            coordinator.player?.setMuted(true)
        }
        soundRequested = false
        soundEnabled = false
    }

    private func hidePreview(finished: Bool = false) {
        presentation.close()
        mutePreview()
        displayedLoad = nil
        firstOutputAt = nil
        showClip = false
        if finished { failed = true }
    }
}

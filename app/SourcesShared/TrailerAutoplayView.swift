import SwiftUI

// Covered shells can stay mounted and continue receiving engine updates.
// Each presentation blocks only previews in the subtree beneath it.
private enum TrailerAutoplayCoveredKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var trailerAutoplayCovered: Bool {
        get { self[TrailerAutoplayCoveredKey.self] }
        set { self[TrailerAutoplayCoveredKey.self] = newValue }
    }
}

extension View {
    func trailerAutoplayCovered(_ covered: Bool) -> some View {
        transformEnvironment(\.trailerAutoplayCovered) { $0 = $0 || covered }
    }
}

/// The four Apple heroes share one selection and playback lifetime. A request
/// ends as soon as the title, preference, visibility or player owner changes.
struct TrailerAutoplayView: View {
    let metaID: String
    let type: String
    var defaultURL: URL?
    var defaultYouTubeID: String?
    /// Only a verified, visible VOD detail can discover a missing clip by title identity.
    var detailTitle: String?
    var height: CGFloat = 0
    /// Home validates the focused poster against its provider before any trailer selection.
    var fetchDefault: (@MainActor (TrailerAutoplay) async -> PosterTrailer.Preview?)?
    var stillFocused: @MainActor () -> Bool = { true }
    /// True for a preview that ran to its end, false for a title that has none that plays. The clip then never repeats.
    var onEnd: (@MainActor (Bool) -> Void)?

    @AppStorage("stremiox.trailerAutoplaySound") private var sound = true
    @AppStorage("stremiox.trailerAutoplayOrder") private var order = "any"
    @AppStorage("stremiox.trailerAutoplayTeasersOnly") private var teasersOnly = false
    @AppStorage(BrowseRendering.delayKey) private var delay = "auto"
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var account: StremioAccount
    @AppStorage("stremiox.playerVolume") private var playerVolume = 100.0
    @AppStorage("stremiox.playerMuted") private var playerMuted = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.trailerAutoplayCovered) private var covered
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.ambientShowing) private var ambientShowing
    @Environment(\.engineObservationActive) private var routeVisible
    @ObservedObject private var network = ConnectivityMonitor.shared
    @ObservedObject private var playbackGate = FullscreenPlaybackGate.shared
    @State private var appeared = false
    @State private var onScreen = false
    @State private var owner: PlaybackMutationTarget?
    @State private var accountGeneration: UInt64?
    @State private var initialProfile: UUID?

    private struct Request: Hashable {
        let metaID: String
        let type: String
        let owner: PlaybackMutationTarget
        let timing: TrailerTiming
        let selection: TrailerAutoplay
        let volume: Double?
        let defaultURL: URL?
        let defaultYouTubeID: String?
    }

    private var request: Request? {
        guard appeared, onScreen, isEnabled, !covered, !network.networkUse.pausesAutomaticTrailers,
              scenePhase == .active, routeVisible, !ambientShowing,
              !playbackGate.playerActive, !LiveTypes.contains(type),
              let owner, owner.stillOwnsCurrentContext(core: .shared), stillFocused(),
              accountGeneration == account.credentialBoundaryGeneration,
              PosterTrailerSession.permitted(profiles) else { return nil }
        let selection = TrailerAutoplay(order: .init(rawValue: order) ?? .any, teasersOnly: teasersOnly, sound: sound)
        if !selection.requiresSelection, defaultURL == nil, fetchDefault == nil {
            guard let detailTitle, !metaID.hasPrefix("kitsu:"),
                  PosterTrailer(type: type, id: metaID, title: detailTitle) != nil else { return nil }
        }
        let level = selection.audioVolume(playerVolume, visible: onScreen, muted: playerMuted).flatMap {
            PlayerSoundProfile(viewer: owner, core: .shared)?.previewVolume($0)
        }
        return Request(metaID: metaID, type: type, owner: owner, timing: TrailerTiming(delay), selection: selection,
                       volume: level,
                       defaultURL: selection.requiresSelection ? nil : defaultURL,
                       defaultYouTubeID: selection.requiresSelection ? nil : defaultYouTubeID)
    }

    // iOS 16 has no scroll-view bounds reader. At least exclude a whole hero that is
    // below or beside the window, including a horizontally paged-off screen.
    private var fallbackViewport: CGRect? {
        #if os(iOS)
        if #unavailable(iOS 17) {
            return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first(where: { $0.activationState == .foregroundActive })?.keyWindow?.bounds
        }
        #endif
        return nil
    }

    var body: some View {
        let viewportFallback = fallbackViewport
        let candidate = request
        ZStack {
            Color.clear
            if let request = candidate {
                Preview(request: request, height: height, fetchDefault: fetchDefault, stillFocused: stillFocused, onEnd: onEnd)
                    .environment(\.playerPreviewSound, request.volume == nil ? nil :
                        PlayerSoundProfile(viewer: request.owner, core: .shared))
                    .id(request)
                    .transition(.identity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { appeared = true }
        #if os(tvOS)
        .onChange(of: previewStage(ready: candidate != nil), initial: true) { _, stage in
            if stage != "mounting" { VXProbe.log("trailer", "ambient stage=\(stage)") }
        }
        #endif
        .task(id: [metaID, type]) {
            guard !Task.isCancelled else { return }
            initialProfile = profiles.activeID
            owner = .capture(core: .shared)
            accountGeneration = account.credentialBoundaryGeneration
        }
        .onReceive(CoreBridge.shared.homeProfilePublished.receive(on: DispatchQueue.main)) { published in
            // A cold launch may create the hero before its first acknowledged profile. Never
            // substitute a later viewer for a valid owner, including a switch away and back.
            guard owner == .native(nil), let initialProfile, initialProfile == profiles.activeID,
                  accountGeneration == account.credentialBoundaryGeneration,
                  published.stillOwnsCurrentContext(core: .shared) else { return }
            owner = published
        }
        .onDisappear { appeared = false }
        .onGeometryChange(for: Bool.self) { proxy in
            let frame = proxy.frame(in: .global)
            guard TrailerVisibility.includes(frame, in: viewportFallback) else { return false }
            if #available(iOS 17, macOS 14, tvOS 17, *), let viewport = proxy.bounds(of: .scrollView) {
                return !viewport.intersection(CGRect(origin: .zero, size: proxy.size)).isEmpty
            }
            return true
        } action: { visible in onScreen = visible }
    }

    #if os(tvOS)
    // Report only the transition, never a title, viewer, registry entry or playback URL.
    private func previewStage(ready: Bool) -> String {
        if ready { return "admitted" }
        if !appeared || owner == nil { return "mounting" }
        if !onScreen { return "offscreen" }
        if covered { return "covered" }
        if !isEnabled { return "disabled" }
        if !routeVisible { return "other-page" }
        if ambientShowing { return "ambient" }
        if scenePhase != .active { return "background" }
        if playbackGate.playerActive { return "player" }
        if network.networkUse.pausesAutomaticTrailers { return "data-saving mode=\(network.networkUse.mode.rawValue) cost=\(network.networkUse.cost)" }
        if !stillFocused() { return "focus" }
        if accountGeneration != account.credentialBoundaryGeneration ||
            owner?.stillOwnsCurrentContext(core: .shared) != true { return "owner" }
        return "ineligible"
    }
    #endif

    private struct Preview: View {
        @Environment(\.trailerIdle) private var idle
        let request: Request
        let height: CGFloat
        let fetchDefault: (@MainActor (TrailerAutoplay) async -> PosterTrailer.Preview?)?
        let stillFocused: @MainActor () -> Bool
        let onEnd: (@MainActor (Bool) -> Void)?
        @State private var source: (url: URL, audio: URL?, issuedAudio: URL?)?
        /// A whole trailer that could not play is not offered again, so each new attempt has one source fewer.
        @State private var attempt = 0

        var body: some View {
            ZStack {
                Color.clear
                if let source {
                    let isWhole = DirectTrailerSource.serves(source.url)
                    let failed = { @MainActor in
                        guard isWhole else {
                            return YouTubeDirectResolver.playbackFailed(video: source.url, audio: source.issuedAudio)
                        }
                        Task {
                            await DirectTrailerSource.shared.forget(source.url)
                            self.source = nil
                            attempt += 1
                        }
                    }
                    #if os(tvOS)
                    // A whole trailer that cannot play still has the cut clip behind it.
                    let ended: @MainActor (Bool) -> Void = { finished in if finished || !isWhole { onEnd?(finished) } }
                    TVInHeroTrailerView(url: source.url, audioSidecar: source.audio, volume: request.volume,
                                        allowSound: idle, timing: request.timing, isCurrent: isCurrent, playbackFailed: failed,
                                        onEnd: onEnd == nil ? nil : ended)
                    #else
                    InHeroTrailerView(url: source.url, height: height, audioSidecar: source.audio, volume: request.volume,
                                      allowSound: idle, timing: request.timing, isCurrent: isCurrent, playbackFailed: failed)
                    #endif
                }
            }
            .task(id: attempt) {
                await resolve()
                if source == nil, !Task.isCancelled, isCurrent() { onEnd?(false) }
            }
        }

        private func isCurrent() -> Bool {
            !ConnectivityMonitor.shared.networkUse.pausesAutomaticTrailers && stillFocused() && request.owner.stillOwnsCurrentContext(core: .shared)
                && PosterTrailerSession.permitted(.shared)
        }

        private func resolve() async {
            guard !Task.isCancelled, isCurrent(), !FullscreenPlaybackGate.shared.playerActive else { return }
            // TV Home already paid the same delay while its exact poster held focus.
            let wait = request.timing.beforeRequest(homeTV: false)
            if fetchDefault == nil, wait > .zero {
                do { try await Task.sleep(for: wait) } catch { return }
                guard !Task.isCancelled, isCurrent(), !FullscreenPlaybackGate.shared.playerActive else { return }
            }
            var fallback = request.defaultURL
            var yt = request.defaultYouTubeID
            var clip: DirectTrailerSource.Clip?
            if let fetchDefault {
                let preview = await fetchDefault(request.selection)
                clip = preview?.clip
                fallback = preview?.request?.playableURL
                yt = preview?.request?.directURL == nil ? preview?.request?.youTubeID : nil
            } else if request.selection.requiresSelection || fallback == nil {
                let videos = await TMDBClient.titleVideos(metaID: request.metaID, type: request.type, limit: .max)
                guard !Task.isCancelled, isCurrent(), !FullscreenPlaybackGate.shared.playerActive,
                      let selected = request.selection.selectedID(from: videos) else {
                    if !Task.isCancelled { VXProbe.log("trailer", "ambient selection unavailable") }
                    return
                }
                yt = selected
                fallback = TrailerRequest(title: "", youTubeID: selected, directURL: nil)
                    .nativeFullTrailerURL(languageCode: TMDBClient.trailerLanguageBaseCode)
            }
            guard isCurrent() else { return }
            guard !Task.isCancelled, !FullscreenPlaybackGate.shared.playerActive else { return }
            // An add-on's own file and a filtered pick stay as they are. Any other clip may be cut short.
            if fetchDefault == nil, !request.selection.requiresSelection, TrailerRequest.videoID(yt) != nil {
                clip = await DirectTrailerSource.shared.clip(id: request.metaID, type: request.type,
                                                             languages: TMDBClient.preferredTrailerLanguages, hasLocalized: false)
                guard isCurrent(), !Task.isCancelled, !FullscreenPlaybackGate.shared.playerActive else { return }
            }
            if let clip {
                VXProbe.log("trailer", "ambient source whole height=\(clip.height) seconds=\(Int(clip.seconds))")
                source = (clip.picture, request.volume == nil ? nil : clip.sound, clip.sound)
                return
            }
            guard let fallback else { return }
            let resolved: YouTubeDirectResolver.Resolved?
            if let id = TrailerRequest.videoID(yt) {
                resolved = await YouTubeDirectResolver.resolve(videoID: id, maxHeight: 1080)
            } else {
                resolved = nil
            }
            guard isCurrent() else { return }
            guard !Task.isCancelled, !FullscreenPlaybackGate.shared.playerActive else { return }
            VXProbe.log("trailer", "ambient source resolved sidecar=\(resolved?.audioURL != nil)")
            source = (resolved?.videoURL ?? fallback, request.volume == nil ? nil : resolved?.audioURL, resolved?.audioURL)
        }
    }
}

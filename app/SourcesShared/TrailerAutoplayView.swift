import SwiftUI

// Covered shells can stay mounted and continue receiving engine updates.
// Each presentation blocks only previews in the subtree beneath it.
private enum TrailerAutoplayCoveredKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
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
    var height: CGFloat = 0
    /// tvOS Home fetches its add-on metadata only after focus settles and only for Any.
    var fetchDefault: (@MainActor () async -> TrailerRequest?)?

    #if os(tvOS)
    @AppStorage("stremiox.trailerAutoplaySound") private var sound = true
    #else
    @AppStorage("stremiox.trailerAutoplaySound") private var sound = false
    #endif
    @AppStorage("stremiox.trailerAutoplayOrder") private var order = "any"
    @AppStorage("stremiox.trailerAutoplayTeasersOnly") private var teasersOnly = false
    @AppStorage("stremiox.playerVolume") private var playerVolume = 100.0
    @AppStorage("stremiox.playerMuted") private var playerMuted = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.trailerAutoplayCovered) private var covered
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.ambientShowing) private var ambientShowing
    @Environment(\.engineObservationActive) private var routeVisible
    @ObservedObject private var playbackGate = FullscreenPlaybackGate.shared
    @State private var appeared = false
    @State private var onScreen = false

    private struct Request: Hashable {
        let metaID: String
        let type: String
        let selection: TrailerAutoplay
        let volume: Double?
        let defaultURL: URL?
        let defaultYouTubeID: String?
    }

    private var request: Request? {
        guard appeared, onScreen, isEnabled, !covered,
              scenePhase == .active, routeVisible, !ambientShowing,
              !playbackGate.playerActive, !LiveTypes.contains(type),
              RemoteConfig.snapshot.isFeatureOn("trailers", default: true) else { return nil }
        let selection = TrailerAutoplay(order: .init(rawValue: order) ?? .any, teasersOnly: teasersOnly, sound: sound)
        guard selection.requiresSelection || defaultURL != nil || fetchDefault != nil else { return nil }
        return Request(metaID: metaID, type: type, selection: selection,
                       volume: selection.audioVolume(playerVolume, visible: onScreen, muted: playerMuted),
                       defaultURL: selection.requiresSelection ? nil : defaultURL,
                       defaultYouTubeID: selection.requiresSelection ? nil : defaultYouTubeID)
    }

    var body: some View {
        ZStack {
            Color.clear
            if let request {
                Preview(request: request, height: height, fetchDefault: fetchDefault)
                    .id(request)
                    .transition(.identity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { appeared = true }
        .onDisappear { appeared = false }
        .onGeometryChange(for: Bool.self) { proxy in
            let frame = proxy.frame(in: .global)
            guard !frame.isEmpty, frame.maxY > 0, frame.maxX > 0 else { return false }
            if #available(iOS 17, macOS 14, tvOS 17, *), let viewport = proxy.bounds(of: .scrollView) {
                return viewport.intersects(CGRect(origin: .zero, size: proxy.size))
            }
            return true
        } action: { visible in onScreen = visible }
    }

    private struct Preview: View {
        @Environment(\.trailerChromeReceded) private var receded
        let request: Request
        let height: CGFloat
        let fetchDefault: (@MainActor () async -> TrailerRequest?)?
        @State private var source: (url: URL, audio: URL?)?

        var body: some View {
            ZStack {
                Color.clear
                if let source {
                    #if os(tvOS)
                    TVInHeroTrailerView(url: source.url, audioSidecar: source.audio, volume: request.volume,
                                        allowSound: receded)
                    #else
                    InHeroTrailerView(url: source.url, height: height, audioSidecar: source.audio, volume: request.volume)
                    #endif
                }
            }
            .task { await resolve() }
        }

        private func resolve() async {
            guard !Task.isCancelled, !FullscreenPlaybackGate.shared.playerActive else { return }
            var fallback = request.defaultURL
            var yt = request.defaultYouTubeID
            if request.selection.requiresSelection {
                let videos = await TMDBClient.titleVideos(metaID: request.metaID, type: request.type, limit: .max)
                guard !Task.isCancelled, !FullscreenPlaybackGate.shared.playerActive,
                      let selected = request.selection.selectedID(from: videos) else { return }
                yt = selected
                fallback = TrailerRequest(title: "", youTubeID: selected, directURL: nil)
                    .nativeFullTrailerURL(languageCode: TMDBClient.trailerLanguageBaseCode)
            } else if let fetchDefault {
                let trailer = await fetchDefault()
                fallback = trailer?.playableURL
                yt = trailer?.directURL == nil ? trailer?.youTubeID : nil
            }
            guard !Task.isCancelled, !FullscreenPlaybackGate.shared.playerActive, let fallback else { return }
            let resolved: YouTubeDirectResolver.Resolved?
            if let id = TrailerRequest.videoID(yt) {
                resolved = await YouTubeDirectResolver.resolve(videoID: id, maxHeight: 1080)
            } else {
                resolved = nil
            }
            guard !Task.isCancelled, !FullscreenPlaybackGate.shared.playerActive else { return }
            source = (resolved?.videoURL ?? fallback, request.volume == nil ? nil : resolved?.audioURL)
        }
    }
}

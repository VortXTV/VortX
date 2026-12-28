import SwiftUI

// Host signatures for the isolated SwiftUI checks. Media and provider admission
// run against the production decoders and policy in LiveOnDemandTests.
extension CoreBridge {
    @MainActor func beginOnDemandLookup(type: String, id: String, provider: String,
                                        videoID: String?) -> (current: @MainActor () -> Bool, release: @MainActor () -> Void)? { nil }
    @MainActor func onDemandMovieUnclaimed(_ id: String) -> Bool { false }
    @MainActor func onDemandFrame(provider: String) -> VortxJSON? { nil }
    @MainActor func awaitCWPublication(deadline: ContinuousClock.Instant, isCurrent: @MainActor () -> Bool,
                                       ready: @MainActor () -> Bool) async -> Bool { false }
    @MainActor func loadEnginePlayer(for stream: CoreStream, sourceGroupID: String? = nil) -> Bool { false }
    @MainActor func unloadMeta() {}
}
enum StreamRanking {
    static func signature(_ stream: CoreStream) -> String { "" }
    static func passesUserFilters(_ stream: CoreStream) -> Bool { false }
}
enum PlaybackInstallation {
    static func token(for base: String, profile: String) -> String? { nil }
}
enum AppleCWCard {
    static func permitsPlaybackURL(_ url: URL) -> Bool { false }
    static func permitsMediaLocation(_ url: URL?, season: Int?, episode: Int?, filename: String?) -> Bool { false }
    static func permitsMedia(_ value: String?, season: Int?, episode: Int?, filename: String?) -> Bool { false }
}
extension PlaybackMeta {
    init(libraryId: String, videoId: String, type: String, name: String, poster: String?, season: Int?, episode: Int?) {
        self.init(type: type, libraryId: libraryId, videoId: videoId)
    }
}
#if os(tvOS)
extension PlaybackRequest {
    init(url: URL, title: String, meta: PlaybackMeta?, sourceHint: String, bingeGroup: String?, headers: [String: String]?,
         sourceStream: CoreStream, sourceAddon: String, sourceInstallation: String?, enginePlayerVideoId: String?,
         wasExplicitPick: Bool) { self.init(url: url, title: title, headers: headers) }
}
#else
final class StremioAccount: ObservableObject {}
extension iOSPlayerLaunch {
    init(url: URL, title: String, headers: [String: String]?, meta: PlaybackMeta?, qualityText: String, bingeGroup: String?,
         sourceStream: CoreStream, sourceAddon: String, sourceInstallation: String?, enginePlayerVideoId: String?,
         wasExplicitPick: Bool) { self.init(url: url, title: title, headers: headers) }
}
extension View {
    func iOSPlayerCover(_ launch: Binding<iOSPlayerLaunch?>, account: StremioAccount, core: CoreBridge) -> some View { self }
}
#endif

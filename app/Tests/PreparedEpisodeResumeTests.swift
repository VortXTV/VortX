// The runner appends the real player, profile and saved-episode methods.
import Foundation

private struct PlaybackMeta {
    let libraryId: String
    let videoId: String
    let usesSeriesLifecycle: Bool
}

@MainActor private final class CoreBridge {
    static let shared = CoreBridge()
    var usesNativeProfileState = true
    var cached: Double?
    var byTitle: Double?
    func engineResumeSeconds(for meta: PlaybackMeta) -> Double? { cached }
    func engineResumeSecondsByLibraryId(for meta: PlaybackMeta) -> Double? { byTitle }
}

@MainActor private final class ProfileStore {
    static let shared = ProfileStore()
    var activeUsesEngineHistory = false
    var watch: [String: (videoId: String?, timeOffsetMs: Int)] = [:]
}

@MainActor private struct Player {
    let core = CoreBridge.shared
    func resume(_ meta: PlaybackMeta) -> Double { localPreparedResumeOffset(for: meta) }
}

@main private enum PreparedEpisodeResumeTests {
    @MainActor static func main() {
        let core = CoreBridge.shared, profiles = ProfileStore.shared, player = Player()
        let episode = PlaybackMeta(libraryId: "show", videoId: "show:1:2", usesSeriesLifecycle: true)
        let other = PlaybackMeta(libraryId: "show", videoId: "show:1:3", usesSeriesLifecycle: true)
        let movie = PlaybackMeta(libraryId: "movie", videoId: "cut", usesSeriesLifecycle: false)
        profiles.watch = ["show": (episode.videoId, 74500), "movie": ("other-cut", 42000)]
        core.byTitle = 999
        var failures = 0
        func check(_ matched: Bool, _ scenario: String) {
            if !matched { print("FAIL \(scenario)"); failures += 1 }
        }
        for owner in [false, true] {
            profiles.activeUsesEngineHistory = owner
            core.cached = 120.001
            check(player.resume(episode) == 120.001, "current native position for engine-history=\(owner)")
            core.cached = 0
            check(player.resume(episode) == 0, "explicit finish for engine-history=\(owner)")
            core.cached = nil
            check(player.resume(episode) == 0, "missing native position for engine-history=\(owner)")
            check(profiles.resumeOffset(for: episode) == 0, "no previous overlay in native presentation")
        }
        core.usesNativeProfileState = false
        profiles.activeUsesEngineHistory = false
        core.cached = 120.001
        check(player.resume(episode) == 74.5, "legacy shared viewer uses own overlay")
        check(player.resume(other) == 0, "different legacy episode starts fresh")
        check(player.resume(movie) == 42, "legacy movie keeps title-level resume")
        profiles.activeUsesEngineHistory = true
        check(player.resume(episode) == 120.001, "legacy engine position")
        core.cached = nil
        check(player.resume(episode) == 999, "legacy engine title fallback")
        if failures > 0 { exit(1) }
        print("Prepared resume passed for native shared and owner positions, missing and finished values and legacy fallbacks")
    }
}

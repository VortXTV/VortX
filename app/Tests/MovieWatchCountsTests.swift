import Combine
import Foundation
import SwiftUI

// Inert owner, playback and storage ports. No credentials, player, network or system defaults.
private final class LocalValues: UserDefaults, @unchecked Sendable {
    var values: [String: Data] = [:]
    var writable = true
    var reads = 0
    override func dictionaryRepresentation() -> [String: Any] { values }
    override func data(forKey key: String) -> Data? { reads += 1; return values[key] }
    override func set(_ value: Any?, forKey key: String) { if writable { values[key] = value as? Data } }
    override func removeObject(forKey key: String) { if writable { values[key] = nil } }
}

enum PlaybackMutationTarget: Equatable {
    struct Binding: Equatable { let profileID: UUID; let generation: UUID }
    case native(Binding?)
}
struct PlaybackMeta {
    var libraryId = "fixture:movie"
    var videoId = "fixture:movie"
    var type = "movie"
    var season: Int?
    var episode: Int?
}
@MainActor final class RecommendationFeedback: ObservableObject {
    static let shared = RecommendationFeedback()
    struct Viewer: Equatable { let target: PlaybackMutationTarget; let stamp: String; let epoch: Int }
    private(set) var revision: UInt64 = 0
    @Published var viewer: Viewer? { didSet { revision &+= 1 } }
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var admitted: PlaybackMutationTarget?
    func isUnrestrictedActiveAdult(_ target: PlaybackMutationTarget) -> Bool { target == admitted }
}
@MainActor enum VortXSyncManager {
    static func suppressHousekeeping(_ action: @escaping @MainActor () -> Void) { action() }
}

@MainActor final class HomeCatalogueStore: ObservableObject {
    static let shared = HomeCatalogueStore()
    struct Layout { var watching = Options() }
    struct Options { enum Visibility { case hide, show }; var visibility = Visibility.show }
    @Published var layout = Layout()
}
@MainActor final class WatchedIndex: ObservableObject {
    static let shared = WatchedIndex()
    func filmMarks(for viewer: UUID) -> Set<String> { [] }
}
struct ChipButtonStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
enum Theme {
    enum Typography { static let label = Font.callout }
    enum Palette { static let textSecondary = Color.secondary; static let warn = Color.orange }
}

@main @MainActor enum MovieWatchCountsTests {
    static func main() {
        precondition(MovieWatchBadge.title("Film", count: nil) == "Film")
        precondition(MovieWatchBadge.title("Film", count: 2) == "Film, Watched 2 times on this device")
        let values = LocalValues()
        let store = MovieWatchCounts(defaults: values)
        let profile = UUID(), second = UUID()
        let target = PlaybackMutationTarget.native(.init(profileID: profile, generation: UUID()))
        let viewer = RecommendationFeedback.Viewer(target: target, stamp: "viewer-a", epoch: 1)
        let feedback = RecommendationFeedback.shared
        let core = CoreBridge.shared
        feedback.viewer = viewer
        core.admitted = target
        let movie = PlaybackMeta()
        func play(_ meta: PlaybackMeta = .init(), token: String = UUID().uuidString,
                  positions: [Int] = Array(0...96), finish: Bool = true, eligible: Bool = true,
                  beforeCompletion: () -> Void = {}) {
            let session = MovieWatchSession<Int>()
            for (i, position) in positions.enumerated() {
                session.observe(meta, target: target, token: token, owner: 1, seek: nil,
                                time: Double(i), position: Double(position), duration: 100,
                                rate: 1, eligible: eligible, store: store)
            }
            beforeCompletion()
            if finish {
                for _ in 0..<2 {
                    session.complete(meta, target: target, token: token, owner: 1, duration: 100,
                                     time: Double(positions.count), store: store)
                }
            }
        }
        func count(_ source: MovieWatchCounts? = nil) -> Int? {
            (source ?? store).projection(watched: [movie.libraryId], hidden: false)
                .count(type: movie.type, id: movie.libraryId)
        }

        precondition(!store.enabled(for: viewer))
        play()
        precondition(values.values.isEmpty, "default-off consent created history")
        values.writable = false
        precondition(!store.setEnabled(true, for: viewer))
        values.writable = true
        precondition(store.setEnabled(true, for: viewer))
        let empty = values.values
        play(positions: [0, 1, 2, 98, 99, 100])
        play(positions: Array(80...100))
        play(positions: Array(0...83) + [99, 100])
        play(positions: Array(0...40) + Array(0...40) + Array(81...100))
        play(finish: false)
        play(eligible: false)
        play(.init(type: "series"))
        play(.init(episode: 1))
        play(.init(videoId: "fixture:movie:1:1"))
        play(.init(libraryId: "invalid/id", videoId: "invalid/id"))
        play(token: "missing")
        play { core.admitted = nil }
        core.admitted = target
        play { feedback.viewer = nil }
        feedback.viewer = viewer
        precondition(values.values == empty && count() == nil, "progress, seeks or stale owner became a play")
        // Individually small seek echoes still cannot cover a movie in two
        // seconds, even if the actual tail then meets the watched dwell.
        let burst = MovieWatchSession<Int>()
        let burstID = UUID().uuidString
        for i in 0...186 {
            let fast = i <= 180
            burst.observe(movie, target: target, token: burstID, owner: 1,
                seek: nil, time: fast ? Double(i) / 100 : Double(i - 178),
                position: fast ? Double(i) / 2 : Double(i - 90), duration: 100,
                rate: 1, eligible: true, store: store)
        }
        burst.complete(movie, target: target, token: burstID, owner: 1, duration: 100, time: 9, store: store)
        if values.values != empty {
            print("FAIL burst positions with a real tail became a full play")
            exit(1)
        }
        let changedDuration = MovieWatchSession<Int>()
        let interrupted = UUID().uuidString
        for i in 0...90 {
            let prior = i < 82
            changedDuration.observe(movie, target: target, token: interrupted, owner: prior ? 1 : 2,
                seek: nil, time: Double(i), position: Double(prior ? i : i + 9), duration: prior ? 200 : 100,
                rate: 1, eligible: true, store: store)
        }
        changedDuration.complete(movie, target: target, token: interrupted, owner: 2,
                                 duration: 100, time: 91, store: store)
        if values.values != empty {
            print("FAIL a new, shorter source borrowed the previous source’s viewing time")
            exit(1)
        }
        let token = UUID().uuidString
        play(token: token)
        play(token: token)
        precondition(count() == nil, "duplicate playback produced a rewatch")
        play()
        precondition(count() == 2)
        let persisted = String(decoding: values.values.first!.value, as: UTF8.self)
        precondition(!persisted.contains(movie.libraryId) && !persisted.contains(token))
        let restored = MovieWatchCounts(defaults: values)
        precondition(count(restored) == 2, "local relaunch lost count")
        let snapshot = store.projection(watched: [movie.libraryId], hidden: false)
        let reads = values.reads
        for _ in 0..<10_000 {
            precondition(snapshot.count(type: "movie", id: movie.libraryId) == 2)
        }
        precondition(values.reads == reads, "poster looked up persisted history")
        precondition(snapshot.count(type: "series", id: movie.libraryId) == nil)
        precondition(snapshot.count(type: "movie", id: movie.libraryId, privateArtwork: true) == nil)
        precondition(store.projection(watched: [], hidden: false).count(type: "movie", id: movie.libraryId) == nil)
        precondition(store.projection(watched: [movie.libraryId], hidden: true).count(type: "movie", id: movie.libraryId) == nil)
        core.admitted = nil
        precondition(count() == nil && !store.setEnabled(false, for: viewer))
        core.admitted = target
        let other = PlaybackMutationTarget.native(.init(profileID: second, generation: UUID()))
        let otherViewer = RecommendationFeedback.Viewer(target: other, stamp: "viewer-b", epoch: 2)
        feedback.viewer = otherViewer
        core.admitted = other
        precondition(count() == nil && !store.setEnabled(false, for: viewer))
        if snapshot.count(type: "movie", id: movie.libraryId) != nil {
            print("FAIL retained projection exposed movie counts after a viewer change")
            exit(1)
        }
        precondition(store.setEnabled(true, for: otherViewer))
        precondition(values.values.count == 2)
        feedback.viewer = viewer
        core.admitted = target
        store.reconcile(retaining: [profile])
        precondition(values.values.count == 1 && count() == 2)
        store.install(profileID: profile, stamp: "replacement")
        precondition(values.values.isEmpty && count() == nil)
        precondition(store.setEnabled(true, for: viewer))
        play { precondition(store.setEnabled(false, for: viewer) && store.setEnabled(true, for: viewer)) }
        play()
        precondition(count() == nil, "old consent resurrected")
        play()
        precondition(count() == 2)
        let retained = store.projection(watched: [movie.libraryId], hidden: false)
        precondition(store.setEnabled(false, for: viewer) && values.values.isEmpty)
        precondition(retained.count(type: "movie", id: movie.libraryId) == nil)
        precondition(store.setEnabled(true, for: viewer))
        let key = values.values.first!.key
        values.values[key] = Data("invalid".utf8)
        precondition(!store.enabled(for: viewer) && count() == nil)
        store.reconcile(retaining: [])
        precondition(values.values.isEmpty)
        print("PASS local movie counts, consent, playback coverage, presentation, viewer replacement and erasure")
    }
}

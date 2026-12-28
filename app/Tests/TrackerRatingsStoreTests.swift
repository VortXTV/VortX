import Foundation
import os

// Compile with the production viewers, changes, rating stores and models. Only storage,
// provider sessions and service responses are synthetic. No installed account or services are used.
struct TraktSessionID: Codable, Sendable, Equatable { var id = UUID() }
struct SIMKLSessionID: Codable, Sendable, Equatable { var id = UUID() }
enum TraktAuthBoundary {
    static func observe(key: String, _ observer: @escaping @Sendable (TraktSessionID?) -> Void) {}
}
enum SIMKLAuthBoundary {
    static func observe(key: String, _ observer: @escaping @Sendable (SIMKLSessionID?) -> Void) {}
}
struct TraktAuth {
    static let shared = Self()
    func hasCurrentAccess(for session: TraktSessionID) async -> Bool {
        Harness.state.withLock { !$0.expired && $0.trakt == session }
    }
    static let isConfigured = true
    static var storedSessionID: TraktSessionID? { Harness.state.withLock { $0.trakt } }
}
struct SIMKLAuth {
    static let shared = Self()
    func hasCurrentAccess(for session: SIMKLSessionID) async -> Bool {
        Harness.state.withLock { !$0.expired && $0.simkl == session }
    }
    static let isConfigured = true
    static var storedSessionID: SIMKLSessionID? { Harness.state.withLock { $0.simkl } }
}
enum TraktAuthError: Error { case sessionChanged }
enum AuthenticatedHTTPTransportError: Error { case requestNotSent, invalidResponse }
enum TraktPlaybackRetry { @TaskLocal static var profileID: UUID? }
struct TrackerCheckInReceipt: Sendable { func valid() -> Bool { true } }
struct PrivateExternalSyncStorage {
    let key: String
    static func live(provider: String, file: String, legacyFiles: [String]) throws -> Self { .init(key: provider) }
    func reset() throws { Harness.state.withLock { $0.files[key] = nil } }
    func load() throws -> Data? { Harness.state.withLock { $0.files[key] } }
    func save(_ data: Data) throws {
        try Harness.state.withLock { state in
            guard !state.blocked else { throw CancellationError() }
            state.files[key] = data
        }
    }
}
enum ExternalSyncToggle {
    static let traktRatings = "t-ratings", traktScrobble = "t-play", traktCheckin = "t-checkin", traktWatchlist = "t-list"
    static let simklRatings = "s-ratings", simklScrobble = "s-play", simklWatchlist = "s-list"
    static func isOn(_ key: String, default enabled: Bool = true) -> Bool {
        Harness.state.withLock { !$0.off.contains(key) && (enabled || key == traktCheckin) }
    }
}
struct TrackerPermission: Equatable, Sendable {
    let key: String, id: Int
    init(_ key: String) { self.key = key; id = Harness.state.withLock { $0.permissions[key, default: 0] } }
}
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    struct Profile { let id: UUID; var usesEngineHistory = true; var isKids = false }
    var active: Profile? = .init(id: UUID())
    var needsPicker = false
    var pinLocked = false
    func pickerPresentation() -> (pinChallenge: Bool?, idle: Bool) { (pinLocked ? true : nil, true) }
    func nativePreferenceProjectionMatches(_ target: PlaybackMutationTarget) -> Bool { true }
}
enum PlaybackMutationTarget: Equatable, Sendable {
    enum Core { case shared }
    struct Binding: Equatable, Sendable { let profileID: UUID }
    case native(Binding?)
    @MainActor static func capture(core: Core) -> Self { .native(ProfileStore.shared.active.map { Binding(profileID: $0.id) }) }
}
enum ExternalProviderSession: Equatable, Sendable { case trakt(TraktSessionID), simkl(SIMKLSessionID) }
enum Harness {
    enum Mode { case confirmed, uncertain, offline, changeSession, paused }
    struct DataState: Sendable {
        var trakt: TraktSessionID? = .init()
        var simkl: SIMKLSessionID? = .init()
        var files: [String: Data] = [:]
        var blocked = false
        var expired = false
        var off: Set<String> = []
        var permissions: [String: Int] = [:]
        var mode = Mode.confirmed
        var calls: [String] = []
        var read: [TraktRatingEntry] = []
        var paused: CheckedContinuation<Void, Never>?
    }
    static let state = OSAllocatedUnfairLock(initialState: DataState())
    static var calls: [String] { state.withLock { $0.calls } }
    static func respond(_ action: String) async throws {
        let mode = state.withLock { state in
            precondition(state.files[action.hasPrefix("T") ? "Trakt" : "SIMKL"] != nil)
            state.calls.append(action)
            return state.mode
        }
        switch mode {
        case .confirmed: return
        case .uncertain: throw AuthenticatedHTTPTransportError.invalidResponse
        case .offline: throw AuthenticatedHTTPTransportError.requestNotSent
        case .changeSession: state.withLock { $0.trakt = nil }
        case .paused: await withCheckedContinuation { continuation in state.withLock { $0.paused = continuation } }
        }
    }
}
#if !TRACKER_SERVICE_TESTS
enum TraktCollectionType { case movies, shows }
struct TraktService: Sendable {
    static let shared = Self()
    func addRatings(_ items: TraktRatingItems, expectedSession: TraktSessionID) async throws -> Int {
        precondition(TraktAuth.storedSessionID == expectedSession)
        try await Harness.respond(items.shows?.first?.seasons == nil ? "T.rate" : "T.episode")
        return 1
    }
    func removeRatings(_ items: TraktRatingItems, expectedSession: TraktSessionID) async throws -> Int {
        try await Harness.respond("T.clear"); return 1
    }
    func ratings(type: TraktCollectionType, expectedSession: TraktSessionID) async throws -> [TraktRatingEntry] {
        Harness.state.withLock { $0.read }
    }
}
struct SIMKLService: Sendable {
    static let shared = Self()
    func addRatings(_ items: SIMKLRatingItems, expectedSession: SIMKLSessionID) async throws -> Int {
        precondition(SIMKLAuth.storedSessionID == expectedSession)
        try await Harness.respond("S.rate"); return 1
    }
    func removeRatings(_ items: SIMKLRatingItems, expectedSession: SIMKLSessionID) async throws -> Int {
        try await Harness.respond("S.clear"); return 1
    }
    func addToWatchlist(_ items: SIMKLSyncItems, expectedSession: SIMKLSessionID) async throws -> Int {
        guard let show = items.shows?.first, items.shows?.count == 1, show.seasons == nil,
              show.to == "dropped", items.movies == nil else { throw CancellationError() }
        try await Harness.respond("S.drop"); return 1
    }
    func ratings(expectedSession: SIMKLSessionID) async throws -> SIMKLRatingsResponse {
        .init(movies: [], shows: [], anime: [])
    }
    func list(type: SIMKLListType, status: SIMKLListStatus, expectedSession: SIMKLSessionID) async throws -> [SIMKLListEntry] {
        precondition(status == .dropped)
        return []
    }
}

@main struct TrackerRatingsStoreTests {
    @MainActor static func main() async throws {
        let film = TrackerRatingTarget(catalogID: "tmdb:movie:123", type: "movie")!
        let show = TrackerRatingTarget(catalogID: "tmdb:tv:123", type: "series")!
        let episode = TrackerRatingTarget(catalogID: "tmdb:tv:123", type: "series", season: 2, episode: 1)!
        let t = TrackerDestination.capture(.trakt)!
        let s = TrackerDestination.capture(.simkl)!
        let drop = TrackerDestination.capture(.simkl, drop: true)!
        let original = ProfileStore.shared.active!
        let add = TrackerLibrarySelection.capture(id: "tt0000123", type: "movie", removing: false)
        let remove = TrackerLibrarySelection.capture(id: "tt0000123", type: "movie", removing: true)
        precondition(add.trakt != nil && add.simkl != nil && remove.trakt != nil && remove.simkl == nil)
        precondition(TrackerLibrarySelection.capture(id: "tt0000123", type: "movie", removing: false, localOnly: true).routes.isEmpty)
        precondition(TrackerLibrarySelection.capture(id: "tmdb:tv:1", type: "movie", removing: false).routes.isEmpty)
        Harness.state.withLock { $0.permissions[ExternalSyncToggle.traktWatchlist] = 1 }
        precondition(add.routes["trakt"]?.isCurrent() == false && add.routes["simkl"]?.isCurrent() == true)
        let prior = SIMKLAuth.storedSessionID
        Harness.state.withLock { $0.simkl = .init() }
        precondition(!s.current && !drop.current && t.current)
        Harness.state.withLock { $0.simkl = prior }
        ProfileStore.shared.active = .init(id: UUID())
        let stale = await t.submit(film, .rate(4))
        precondition(stale == .unavailable && Harness.calls.isEmpty)
        ProfileStore.shared.active = .init(id: original.id, isKids: true)
        precondition(TrackerDestination.capture(.trakt) == nil)
        ProfileStore.shared.active = original
        ProfileStore.shared.pinLocked = true
        precondition(TrackerDestination.capture(.simkl) == nil)
        ProfileStore.shared.pinLocked = false
        Harness.state.withLock { $0.off.insert(ExternalSyncToggle.traktRatings); $0.permissions[ExternalSyncToggle.traktRatings] = 1 }
        precondition(TrackerDestination.capture(.trakt) == nil && TrackerDestination.capture(.simkl) == s)
        Harness.state.withLock { $0.off = [] }
        let retired = await t.submit(film, .rate(7))
        precondition(retired == .unavailable && Harness.calls.isEmpty)
        let trakt = TrackerDestination.capture(.trakt)!
        let denied = await s.submit(episode, .rate(7))
        let unrelated = await s.submit(show, .drop)
        precondition(denied == .unavailable && unrelated == .unavailable && Harness.calls.isEmpty)
        Harness.state.withLock { $0.expired = true }
        let expiredEpisode = await trakt.submit(episode, .rate(7))
        let expiredDrop = await drop.submit(show, .drop)
        guard expiredEpisode == .unavailable, expiredDrop == .unavailable, Harness.calls.isEmpty,
              trakt.entry(episode) == nil, drop.entry(show) == nil else {
            print("Expired token must not dispatch or hold an unattempted change")
            exit(1)
        }
        Harness.state.withLock { $0.expired = false }
        Harness.state.withLock { $0.blocked = true }
        let refused = await trakt.submit(film, .rate(7))
        precondition(refused == .unavailable && Harness.calls.isEmpty)
        Harness.state.withLock { $0.blocked = false }
        let movie = await trakt.submit(film, .rate(7))
        let scored = await trakt.submit(episode, .rate(8))
        let simkl = await s.submit(film, .rate(4))
        let dropped = await drop.submit(show, .drop)
        precondition([movie, scored, simkl, dropped].allSatisfy { $0 == .confirmed })
        precondition(trakt.entry(film)?.rating == 7 && trakt.entry(episode)?.rating == 8 && trakt.entry(show) == nil)
        precondition(s.entry(film)?.rating == 4 && s.entry(show) == nil && drop.entry(show)?.pushed == true)
        precondition(Harness.calls == ["T.rate", "T.episode", "S.rate", "S.drop"])
        let droppedBefore = drop.entry(show)
        let repeated = await drop.submit(show, .drop, replacing: droppedBefore)
        let stalePrompt = await drop.submit(show, .drop, replacing: droppedBefore)
        precondition(repeated == .confirmed && stalePrompt == .unavailable && Harness.calls.filter { $0 == "S.drop" }.count == 2)
        Harness.state.withLock { $0.mode = .offline }
        let unsent = await trakt.submit(show, .rate(6))
        precondition(unsent == .pending && trakt.counts.pending == 1 && s.counts.pending == 0)
        let firstReview = trakt.entry(show)?.editID
        let stillOffline = await trakt.submit(show, .rate(6), retry: true, expectedEdit: firstReview)
        let reviewID = trakt.entry(show)?.editID
        let staleRetry = await trakt.submit(show, .rate(6), retry: true, expectedEdit: firstReview)
        guard stillOffline == .pending, firstReview != reviewID, staleRetry == .unavailable else {
            print("An unsent retry must consume its single-use approval")
            exit(1)
        }
        ProfileStore.shared.active = .init(id: UUID())
        precondition(trakt.entry(show) == nil && trakt.counts.pending == 0)
        let wrongViewer = await trakt.submit(show, .rate(6), retry: true, expectedEdit: reviewID)
        precondition(wrongViewer == .unavailable)
        ProfileStore.shared.active = original
        Harness.state.withLock { $0.mode = .paused }
        let retry = Task { await trakt.submit(show, .rate(6), retry: true, expectedEdit: reviewID) }
        while Harness.state.withLock({ $0.paused == nil }) { await Task.yield() }
        let duplicate = await trakt.submit(show, .rate(6), retry: true, expectedEdit: reviewID)
        let simultaneous = await trakt.submit(show, .rate(3))
        precondition(duplicate == .unavailable && simultaneous == .unavailable)
        Harness.state.withLock { $0.paused?.resume(); $0.paused = nil }
        let result = await retry.value
        precondition(result == .confirmed && trakt.counts.pending == 0)
        Harness.state.withLock { $0.mode = .uncertain }
        let unsure = await s.submit(film, .remove, replacing: s.entry(film))
        precondition(unsure == .uncertain && s.counts.uncertain == 1 && trakt.counts.uncertain == 0)
        let blind = await s.submit(film, .remove, retry: true)
        precondition(blind == .unavailable && Harness.calls.filter { $0 == "S.clear" }.count == 1)
        let interrupted = await trakt.submit(film, .rate(9), replacing: trakt.entry(film))
        guard let pending = trakt.entry(film), let edit = pending.editID else { throw CancellationError() }
        precondition(interrupted == .uncertain && !pending.pushed)
        let before = Harness.calls
        let missing = await trakt.reconcile(film, edit: edit)
        precondition(missing == .uncertain && trakt.counts.uncertain == 1)
        let stamp = TraktRatedAt.string(from: pending.ratedAt)
        let wrong = TraktRatingEntry(rating: 9, ratedAt: stamp, type: "movie", movie: .init(ids: .init(tmdb: 124)), show: nil)
        let positive = TraktRatingEntry(rating: 9, ratedAt: stamp, type: "movie", movie: .init(ids: .init(tmdb: 123)), show: nil)
        for rows in [[wrong], [positive, positive]] {
            Harness.state.withLock { $0.read = rows }
            let unresolved = await trakt.reconcile(film, edit: edit)
            precondition(unresolved == .uncertain)
        }
        Harness.state.withLock { $0.read = [positive] }
        let settled = await trakt.reconcile(film, edit: edit)
        precondition(settled == .confirmed && trakt.counts.uncertain == 0 && Harness.calls == before)
        Harness.state.withLock { $0.mode = .changeSession }
        let lost = await trakt.submit(film, .rate(10), replacing: trakt.entry(film))
        precondition(lost != .confirmed && trakt.entry(film) == nil && TrackerDestination.capture(.trakt) == nil)
        precondition(s.counts.uncertain == 1 && TrackerDestination.capture(.simkl) == s)
        print("PASS scoped rating, episode and drop writes, protected persistence, profile/token loss, consent, races and holds")
    }
}
#endif

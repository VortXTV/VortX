import Foundation
import os

/// A protected mirror owned by a single credential session. Reading or reconnecting cannot replay edits.
final class TraktRatingsStore: Sendable {
    static let shared = TraktRatingsStore()
    static let changedNote = Notification.Name("vortx.trakt.ratings.changed")
    private struct State: Sendable {
        var core = SIMKLRatingsCore()
        var generation = 0
        var stateSessionID: TraktSessionID?
        var blocked = false
    }
    private let cache: OSAllocatedUnfairLock<State>

    private struct PersistedSnapshot: Codable {
        let sessionID: TraktSessionID
        let entries: [String: SIMKLRatingsCore.RatingEntry]
    }

    private static let storage = try? PrivateExternalSyncStorage.live(
        provider: "Trakt", file: "ratings.json", legacyFiles: ["trakt-ratings-shadow.json"]
    )

    private init() {
        let initialSession = TraktAuth.storedSessionID
        var state = State(stateSessionID: initialSession)
        if let sessionID = initialSession, let storage = Self.storage {
            do {
                if let data = try storage.load() {
                    let snapshot = try JSONDecoder().decode(PersistedSnapshot.self, from: data)
                    if snapshot.sessionID == sessionID {
                        state.core = SIMKLRatingsCore(entries: snapshot.entries)
                    } else {
                        try storage.reset()
                    }
                }
            } catch {
                // A temporarily unreadable protected file must not be overwritten with an empty projection.
                state.blocked = true
            }
        }
        cache = OSAllocatedUnfairLock(initialState: state)
        TraktAuthBoundary.observe(key: "trakt-ratings-store") { [weak self] sessionID in
            self?.reset(to: sessionID)
        }
        let currentSession = TraktAuth.storedSessionID
        if currentSession != initialSession { reset(to: currentSession) }
    }

    func entry(_ item: TrackerRatingTarget, profile: UUID, sessionID currentSession: TraktSessionID,
               drop: Bool = false) -> SIMKLRatingsCore.RatingEntry? {
        cache.withLock { state in
            guard state.stateSessionID == currentSession, TraktAuth.storedSessionID == currentSession else { return nil }
            return state.core.entry(item, profile: profile, drop: drop)
        }
    }

    func counts(profile: UUID, sessionID: TraktSessionID, drop: Bool = false) -> TrackerDestination.Counts {
        cache.withLock { state in
            guard !state.blocked, Self.storage != nil, state.stateSessionID == sessionID,
                  TraktAuth.storedSessionID == sessionID else { return .init(unavailable: true) }
            return state.core.counts(profile: profile, drop: drop)
        }
    }

    @MainActor func submit(_ change: TrackerChange, owner: TrackerDestination, sessionID: TraktSessionID,
                           retry: Bool, expectedEdit: UUID?,
                           replacing: SIMKLRatingsCore.RatingEntry?) async -> TrackerDestination.Outcome {
        guard owner.current, owner.session == .trakt(sessionID), change.service == .trakt,
              owner.drop == (change.action == .drop) else { return .unavailable }
        let claim: (SIMKLRatingsCore.RatingEntry, Int)? = cache.withLock { state in
            guard state.stateSessionID == sessionID, TraktAuth.storedSessionID == sessionID else { return nil }
            var staged = state
            guard let edit = staged.core.claim(change, profile: owner.viewer.profileID, retry: retry,
                                               expectedEdit: expectedEdit, replacing: replacing),
                  Self.persistLocked(staged) else { return nil }
            state = staged
            return (edit, state.generation)
        }
        guard let (entry, generation) = claim else { return .unavailable }
        notifyChanged()
        let delivered: Bool
        do {
            guard owner.current else { throw AuthenticatedHTTPTransportError.requestNotSent }
            try await TrackerViewer.$origin.withValue(owner.viewer) {
                try await TrackerDestination.$attempt.withValue(.init(change: change, date: entry.ratedAt)) {
                    guard let items = change.traktItems(at: entry.ratedAt) else { throw CancellationError() }
                    if change.action == .remove {
                        _ = try await TraktService.shared.removeRatings(items, expectedSession: sessionID)
                    } else {
                        _ = try await TraktService.shared.addRatings(items, expectedSession: sessionID)
                    }
                }
            }
            delivered = true
        } catch AuthenticatedHTTPTransportError.requestNotSent {
            delivered = false
        } catch {
            return .uncertain
        }
        return complete(entry, delivered: delivered, owner: owner, sessionID: sessionID, generation: generation)
    }

    @MainActor func complete(_ entry: SIMKLRatingsCore.RatingEntry, delivered: Bool, owner: TrackerDestination,
                             sessionID: TraktSessionID, generation: Int? = nil) -> TrackerDestination.Outcome {
        guard owner.current, owner.session == .trakt(sessionID), owner.viewer.profileID == entry.profileID else { return .uncertain }
        let saved = cache.withLock { state in
            guard generation == nil || state.generation == generation, state.stateSessionID == sessionID,
                  TraktAuth.storedSessionID == sessionID else { return false }
            var updated = state
            guard updated.core.replace(entry, pushed: delivered, unsent: delivered ? nil : true) != nil,
                  Self.persistLocked(updated) else { return false }
            state = updated
            return true
        }
        if saved { notifyChanged() }
        return saved ? (delivered ? .confirmed : .pending) : .uncertain
    }

    var currentContext: (generation: Int, sessionID: TraktSessionID?) {
        cache.withLock { ($0.generation, $0.stateSessionID) }
    }

    @discardableResult
    func merge(entries rows: [TraktRatingEntry], isSeries: Bool, gen: Int, sessionID: TraktSessionID) -> Bool {
        let remote: [SIMKLRatingsCore.RemoteRating] = rows.compactMap { row in
            guard row.type == (isSeries ? "show" : "movie"),
                  isSeries ? row.movie == nil : row.show == nil,
                  let ids = isSeries ? row.show?.ids : row.movie?.ids else { return nil }
            return .init(imdb: ids.imdb, tmdb: ids.tmdb, isSeries: isSeries, rating: row.rating,
                         ratedAt: row.ratedAt.flatMap(TraktRatedAt.date(from:)))
        }
        return cache.withLock { state in
            guard state.generation == gen, state.stateSessionID == sessionID,
                  TraktAuth.storedSessionID == sessionID else { return false }
            var updated = state
            let result = updated.core.merge(remote)
            guard result.dirty, Self.persistLocked(updated) else { return false }
            state = updated
            return result.valueChanged
        }
    }

    func reset() { reset(to: TraktAuth.storedSessionID) }

    private func reset(to sessionID: TraktSessionID?) {
        cache.withLock { state in
            state = State(generation: state.generation &+ 1, stateSessionID: sessionID)
            try? Self.storage?.reset()
        }
        notifyChanged()
    }

    private func notifyChanged() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changedNote, object: nil) }
    }

    private static func persistLocked(_ state: State) -> Bool {
        guard !state.blocked, let storage, let sessionID = state.stateSessionID,
              TraktAuth.storedSessionID == sessionID else { return false }
        let snapshot = PersistedSnapshot(sessionID: sessionID, entries: state.core.entries)
        do {
            try storage.save(JSONEncoder().encode(snapshot))
            return true
        } catch {
            return false
        }
    }
}

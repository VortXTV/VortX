import Foundation
import os

/// A protected mirror owned by a single credential session. Reading or reconnecting cannot replay edits.
final class SIMKLRatingsStore: Sendable {
    static let shared = SIMKLRatingsStore()
    static let changedNote = Notification.Name("vortx.simkl.ratings.changed")
    private struct State: Sendable {
        var core = SIMKLRatingsCore()
        var generation = 0
        var stateSessionID: SIMKLSessionID?
        var blocked = false
        var lastRefresh: Date?
        var refreshing = false
    }
    private let lock: OSAllocatedUnfairLock<State>

    private struct PersistedSnapshot: Codable {
        let sessionID: SIMKLSessionID
        let entries: [String: SIMKLRatingsCore.RatingEntry]
    }

    private static let storage = try? PrivateExternalSyncStorage.live(
        provider: "SIMKL", file: "ratings.json", legacyFiles: ["simkl-ratings-shadow.json"]
    )

    private init() {
        let initialSession = SIMKLAuth.storedSessionID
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
        lock = OSAllocatedUnfairLock(initialState: state)
        SIMKLAuthBoundary.observe(key: "simkl-ratings-store") { [weak self] sessionID in
            self?.reset(to: sessionID)
        }
        let currentSession = SIMKLAuth.storedSessionID
        if currentSession != initialSession { reset(to: currentSession) }
    }

    func entry(_ item: TrackerRatingTarget, profile: UUID, sessionID currentSession: SIMKLSessionID,
               drop: Bool = false) -> SIMKLRatingsCore.RatingEntry? {
        lock.withLock { state in
            guard state.stateSessionID == currentSession, SIMKLAuth.storedSessionID == currentSession else { return nil }
            return state.core.entry(item, profile: profile, drop: drop)
        }
    }

    func counts(profile: UUID, sessionID: SIMKLSessionID, drop: Bool = false) -> TrackerDestination.Counts {
        lock.withLock { state in
            guard !state.blocked, Self.storage != nil, state.stateSessionID == sessionID,
                  SIMKLAuth.storedSessionID == sessionID else { return .init(unavailable: true) }
            return state.core.counts(profile: profile, drop: drop)
        }
    }

    @MainActor func submit(_ change: TrackerChange, owner: TrackerDestination, sessionID: SIMKLSessionID,
                           retry: Bool, expectedEdit: UUID?,
                           replacing: SIMKLRatingsCore.RatingEntry?) async -> TrackerDestination.Outcome {
        guard owner.current, owner.session == .simkl(sessionID), change.service == .simkl,
              owner.drop == (change.action == .drop) else { return .unavailable }
        let claim: (SIMKLRatingsCore.RatingEntry, Int)? = lock.withLock { state in
            guard state.stateSessionID == sessionID, SIMKLAuth.storedSessionID == sessionID else { return nil }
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
                    if let items = change.dropItems {
                        _ = try await SIMKLService.shared.addToWatchlist(items, expectedSession: sessionID)
                    } else if let items = change.simklItems(at: entry.ratedAt) {
                        if change.action == .remove {
                            _ = try await SIMKLService.shared.removeRatings(items, expectedSession: sessionID)
                        } else {
                            _ = try await SIMKLService.shared.addRatings(items, expectedSession: sessionID)
                        }
                    } else {
                        throw CancellationError()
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
                             sessionID: SIMKLSessionID, generation: Int? = nil) -> TrackerDestination.Outcome {
        guard owner.current, owner.session == .simkl(sessionID), owner.viewer.profileID == entry.profileID else { return .uncertain }
        let saved = lock.withLock { state in
            guard generation == nil || state.generation == generation, state.stateSessionID == sessionID,
                  SIMKLAuth.storedSessionID == sessionID else { return false }
            var updated = state
            guard updated.core.replace(entry, pushed: delivered, unsent: delivered ? nil : true) != nil,
                  Self.persistLocked(updated) else { return false }
            state = updated
            return true
        }
        if saved { notifyChanged() }
        return saved ? (delivered ? .confirmed : .pending) : .uncertain
    }

    /// Passive refresh is additive. It never attempts a previous write.
    func refreshIfStale() {
        guard SIMKLAuth.isConfigured, ExternalSyncToggle.isOn(ExternalSyncToggle.simklRatings),
              let sessionID = SIMKLAuth.storedSessionID else { return }
        let generation: Int? = lock.withLock { state in
            guard state.stateSessionID == sessionID, !state.refreshing, !state.blocked,
                  SIMKLAuth.storedSessionID == sessionID else { return nil }
            if let last = state.lastRefresh, Date().timeIntervalSince(last) < 300 { return nil }
            state.refreshing = true
            return state.generation
        }
        guard let generation else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { self.finishRefresh(gen: generation, sessionID: sessionID) }
            guard SIMKLAuth.storedSessionID == sessionID else { return }
            await self.pull(gen: generation, sessionID: sessionID)
        }
    }

    private func finishRefresh(gen: Int, sessionID: SIMKLSessionID) {
        lock.withLock { state in
            guard state.generation == gen else { return }
            state.refreshing = false
            // Only stamp when no disconnect happened mid-refresh, matching the other SIMKL refreshers.
            if state.generation == gen,
               state.stateSessionID == sessionID,
               SIMKLAuth.storedSessionID == sessionID {
                state.lastRefresh = Date()
            }
        }
    }

    /// Force an immediate convergence past the throttle (on connect / toggle-on). Mirrors the other refreshers.
    func refreshNow() {
        let inFlight = lock.withLock { state in
            if !state.refreshing { state.lastRefresh = nil }
            return state.refreshing
        }
        if !inFlight { refreshIfStale() }
    }

    /// Pull `POST /sync/ratings` and fold every row through the core. A failed / empty pull contributes nothing
    /// (rule 2): the read-back only reaches `merge` on a decoded 200.
    private func pull(gen: Int, sessionID: SIMKLSessionID) async {
        guard let response = try? await SIMKLService.shared.ratings(
            expectedSession: sessionID
        ) else { return }
        let rows = SIMKLRatingsCore.remoteRatings(from: response)
        guard !rows.isEmpty else { return }
        let changed = lock.withLock { state in
            guard gen == state.generation,
                  state.stateSessionID == sessionID,
                  SIMKLAuth.storedSessionID == sessionID else { return false }
            var updated = state
            let result = updated.core.merge(rows)
            guard result.dirty, Self.persistLocked(updated) else { return false }
            state = updated
            return result.valueChanged
        }
        if changed { notifyChanged() }
    }

    func reset() { reset(to: SIMKLAuth.storedSessionID) }

    private func reset(to sessionID: SIMKLSessionID?) {
        lock.withLock { state in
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
              SIMKLAuth.storedSessionID == sessionID else { return false }
        let snapshot = PersistedSnapshot(sessionID: sessionID, entries: state.core.entries)
        do {
            try storage.save(JSONEncoder().encode(snapshot))
            return true
        } catch {
            return false
        }
    }
}

import Foundation

/// Capture this value at presentation. Every subsequent tap, read and transfer must still own it.
struct TrackerDestination: Equatable, Sendable {
    enum Outcome: Equatable, Sendable { case confirmed, pending, uncertain, unavailable }
    struct Counts: Equatable, Sendable {
        var pending = 0
        var uncertain = 0
        var unavailable = false
    }
    struct Attempt: Sendable {
        let change: TrackerChange
        let date: Date
    }
    @TaskLocal static var attempt: Attempt?

    let session: ExternalProviderSession
    let viewer: TrackerViewer
    let drop: Bool
    var service: TrackerChange.Service {
        switch session { case .trakt: return .trakt; case .simkl: return .simkl }
    }

    @MainActor static func capture(_ service: TrackerChange.Service, drop: Bool = false,
                                   forReview: Bool = false) -> Self? {
        let key: String
        let session: ExternalProviderSession
        switch service {
        case .trakt:
            guard !drop, TraktAuth.isConfigured, let id = TraktAuth.storedSessionID else { return nil }
            session = .trakt(id)
            key = ExternalSyncToggle.traktRatings
        case .simkl:
            guard SIMKLAuth.isConfigured, let id = SIMKLAuth.storedSessionID else { return nil }
            session = .simkl(id)
            key = drop ? ExternalSyncToggle.simklWatchlist : ExternalSyncToggle.simklRatings
        }
        guard forReview || ExternalSyncToggle.isOn(key),
              let viewer = TrackerViewer.capture(key) else { return nil }
        return Self(session: session, viewer: viewer, drop: drop)
    }

    @MainActor var current: Bool {
        !Task.isCancelled && Self.capture(service, drop: drop) == self
    }

    @MainActor func entry(_ item: TrackerRatingTarget) -> SIMKLRatingsCore.RatingEntry? {
        guard current else { return nil }
        switch session {
        case .trakt(let id): return TraktRatingsStore.shared.entry(item, profile: viewer.profileID, sessionID: id)
        case .simkl(let id): return SIMKLRatingsStore.shared.entry(item, profile: viewer.profileID, sessionID: id, drop: drop)
        }
    }

    @MainActor var counts: Counts {
        guard Self.capture(service, drop: drop, forReview: true) == self else { return Counts() }
        switch session {
        case .trakt(let id): return TraktRatingsStore.shared.counts(profile: viewer.profileID, sessionID: id)
        case .simkl(let id): return SIMKLRatingsStore.shared.counts(profile: viewer.profileID, sessionID: id, drop: drop)
        }
    }

    @MainActor func submit(_ item: TrackerRatingTarget, _ action: TrackerChange.Action,
                           retry: Bool = false, expectedEdit: UUID? = nil,
                           replacing: SIMKLRatingsCore.RatingEntry? = nil) async -> Outcome {
        guard current, drop == (action == .drop), let change = TrackerChange(service, item, action) else { return .unavailable }
        switch session {
        case .trakt(let id):
            guard await TraktAuth.shared.hasCurrentAccess(for: id), current else { return .unavailable }
            return await TraktRatingsStore.shared.submit(change, owner: self, sessionID: id,
                retry: retry, expectedEdit: expectedEdit, replacing: replacing)
        case .simkl(let id):
            guard await SIMKLAuth.shared.hasCurrentAccess(for: id), current else { return .unavailable }
            return await SIMKLRatingsStore.shared.submit(change, owner: self, sessionID: id,
                retry: retry, expectedEdit: expectedEdit, replacing: replacing)
        }
    }
}

extension SIMKLRatingsCore {
    func entry(_ item: TrackerRatingTarget, profile: UUID, drop: Bool) -> RatingEntry? {
        guard let row = entry(imdb: item.imdb, tmdb: item.tmdb, isSeries: item.isSeries,
                              season: item.season, episode: item.episode, drop: drop),
              row.profileID == profile || (row.profileID == nil && row.pushed) else { return nil }
        return row
    }

    func counts(profile: UUID, drop: Bool) -> TrackerDestination.Counts {
        var result = TrackerDestination.Counts()
        for row in entries.values where !row.pushed && row.profileID == profile && (row.dropped == true) == drop {
            if row.unsent == true && row.editID != nil { result.pending += 1 } else { result.uncertain += 1 }
        }
        return result
    }

    /// Persist an uncertain claim before any suspension. Only a proven non-send can reopen it.
    mutating func claim(_ change: TrackerChange, profile: UUID, retry: Bool, expectedEdit: UUID?,
                        replacing: RatingEntry?) -> RatingEntry? {
        let item = change.target
        let drop = change.action == .drop
        let existing = entry(item, profile: profile, drop: drop)
        if retry {
            guard let existing, existing.unsent == true, existing.editID == expectedEdit,
                  existing.rating == change.score, existing.sentIMDb == (item.imdb != nil) else { return nil }
            return replace(existing, pushed: false, unsent: nil)
        }
        // A prior confirmation is historical. A fresh action can replace it once, after a new review.
        guard expectedEdit == nil, existing == replacing, existing?.pushed != false,
              change.action != .remove || existing?.rating != nil else { return nil }
        return write(rating: change.score, imdb: item.imdb, tmdb: item.tmdb, isSeries: item.isSeries,
                     season: item.season, episode: item.episode, profileID: profile, drop: drop)
    }
}

extension TrackerDestination {
    /// Absence, a different score, a duplicate or a partial read cannot release a hold.
    /// There is no episode read or positive receipt for a missing rating in the current clients.
    @MainActor func reconcile(_ target: TrackerRatingTarget, edit: UUID) async -> Outcome {
        guard current, !target.isEpisode, let original = entry(target), original.editID == edit,
              !original.pushed, original.unsent != true, original.rating != nil || drop else { return .unavailable }
        func matches(_ imdb: String?, _ tmdb: Int?) -> Bool {
            if let expected = original.imdb, let imdb, imdb != expected { return false }
            if let expected = original.tmdb, let tmdb, tmdb != expected { return false }
            if original.sentIMDb == true { return imdb != nil && imdb == original.imdb }
            return tmdb != nil && tmdb == original.tmdb
        }
        do {
            return try await TrackerViewer.$origin.withValue(viewer) {
                switch session {
                case .trakt(let id):
                    let rows = try await TraktService.shared.ratings(type: target.isSeries ? .shows : .movies,
                                                                     expectedSession: id)
                    let found = rows.filter {
                        let ids = target.isSeries ? $0.show?.ids : $0.movie?.ids
                        return matches(ids?.imdb, ids?.tmdb)
                    }
                    guard current, found.count == 1, let row = found.first,
                          row.type == (target.isSeries ? "show" : "movie"),
                          target.isSeries ? row.movie == nil : row.show == nil,
                          row.rating == original.rating,
                          row.ratedAt == TraktRatedAt.string(from: original.ratedAt) else { return .uncertain }
                    return TraktRatingsStore.shared.complete(original, delivered: true, owner: self, sessionID: id)
                case .simkl(let id):
                    if drop {
                        let rows = try await SIMKLService.shared.list(type: .shows, status: .dropped, expectedSession: id)
                        guard current, rows.filter({ $0.type == "series" && matches($0.imdb, $0.tmdb) }).count == 1
                        else { return .uncertain }
                    } else {
                        let response = try await SIMKLService.shared.ratings(expectedSession: id)
                        let found = SIMKLRatingsCore.remoteRatings(from: response).filter {
                            $0.isSeries == target.isSeries && matches($0.imdb, $0.tmdb)
                        }
                        guard current, found.count == 1, let row = found.first, row.rating == original.rating,
                              let date = row.ratedAt,
                              SIMKLRatedAt.string(from: date) == SIMKLRatedAt.string(from: original.ratedAt)
                        else { return .uncertain }
                    }
                    return SIMKLRatingsStore.shared.complete(original, delivered: true, owner: self, sessionID: id)
                }
            }
        } catch {
            return .uncertain
        }
    }
}

/// The local library checkpoint can suspend. Carry only the destinations displayed before that checkpoint.
struct TrackerLibrarySelection: Equatable, Sendable {
    let id: String
    let type: String
    let removing: Bool
    let profileID: UUID?
    let target: PlaybackMutationTarget
    let localOnly: Bool
    let trakt: TraktSessionID?
    let simkl: SIMKLSessionID?
    let routes: [String: TrackerViewer]
    @TaskLocal static var intent: Self?

    @MainActor static func capture(id: String, type: String, removing: Bool, localOnly: Bool = false) -> Self {
        var routes: [String: TrackerViewer] = [:]
        var trakt: TraktSessionID?
        var simkl: SIMKLSessionID?
        if !localOnly, let viewer = TrackerViewer.capture(), TrackerRatingTarget(catalogID: id, type: type) != nil {
            if TraktAuth.isConfigured, ExternalSyncToggle.isOn(ExternalSyncToggle.traktWatchlist),
               let session = TraktAuth.storedSessionID {
                trakt = session
                routes["trakt"] = viewer.scoped(to: ExternalSyncToggle.traktWatchlist)
            }
            if !removing, SIMKLAuth.isConfigured, ExternalSyncToggle.isOn(ExternalSyncToggle.simklWatchlist),
               let session = SIMKLAuth.storedSessionID {
                simkl = session
                routes["simkl"] = viewer.scoped(to: ExternalSyncToggle.simklWatchlist)
            }
        }
        return Self(id: id, type: type, removing: removing, profileID: ProfileStore.shared.active?.id,
                    target: .capture(core: .shared), localOnly: localOnly, trakt: trakt, simkl: simkl, routes: routes)
    }
}

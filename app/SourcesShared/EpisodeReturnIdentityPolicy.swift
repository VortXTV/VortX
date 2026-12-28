import Foundation

/// Selects the episode a detail page should show after playback closes.
///
/// The first-frame identity is the physical truth: it names the media the player actually rendered. Engine
/// Continue Watching is the fallback because its asynchronous persistence can still name the prior episode at
/// the exact dismissal boundary. A committed identity from another series, or one absent from the current
/// episode inventory, is never allowed to move this page.
enum EpisodeReturnIdentityPolicy {
    static func resolve(
        libraryID: String,
        isVideoAvailable: (String) -> Bool,
        committedLibraryID: String?,
        committedVideoID: String?,
        engineVideoID: String?,
        attemptedLibraryID: String? = nil,
        attemptedVideoID: String? = nil
    ) -> String? {
        if committedLibraryID == libraryID,
           let committedVideoID,
           isVideoAvailable(committedVideoID) {
            return committedVideoID
        }
        if attemptedLibraryID == libraryID,
           let attemptedVideoID,
           isVideoAvailable(attemptedVideoID) {
            return attemptedVideoID
        }
        if let engineVideoID, isVideoAvailable(engineVideoID) {
            return engineVideoID
        }
        return nil
    }
}

/// Lifecycle for one playback-close receipt. A commit belongs to the exact active request, becomes readable
/// only when that request closes, and is cleared when any newer request begins. This lets both mounted detail
/// surfaces observe the same close without turning the receipt into process-lifetime navigation state.
struct EpisodeReturnReceiptState<RequestID: Equatable, Meta> {
    private(set) var activeRequestID: RequestID?
    private var activeCommit: (requestID: RequestID, meta: Meta)?
    private(set) var closedReceipt: (requestID: RequestID, meta: Meta)?
    private var activeAttempt: (requestID: RequestID, meta: Meta?)?
    private(set) var closedAttempt: (requestID: RequestID, meta: Meta?)?

    mutating func begin(requestID: RequestID) {
        activeRequestID = requestID
        activeCommit = nil
        activeAttempt = nil
        closedReceipt = nil
        closedAttempt = nil
    }

    @discardableResult
    mutating func record(_ meta: Meta, requestID: RequestID) -> Bool {
        guard activeRequestID == requestID else { return false }
        activeCommit = (requestID, meta)
        return true
    }

    /// Records the request's launch metadata as a close-scoped fallback. This is deliberately separate from
    /// `record`: an attempted request is not evidence that a first frame rendered and must never enter watch,
    /// progress, or scrobble persistence. The request-id fence keeps an old close callback from naming a newer
    /// request's target.
    @discardableResult
    mutating func recordAttempt(_ meta: Meta?, requestID: RequestID) -> Bool {
        guard activeRequestID == requestID else { return false }
        activeAttempt = (requestID, meta)
        return true
    }

    @discardableResult
    mutating func close(requestID: RequestID) -> Meta? {
        guard activeRequestID == requestID else { return nil }
        activeRequestID = nil
        if let activeCommit, activeCommit.requestID == requestID {
            closedReceipt = activeCommit
        } else {
            closedReceipt = nil
        }
        if let activeAttempt, activeAttempt.requestID == requestID {
            closedAttempt = activeAttempt
        } else {
            closedAttempt = nil
        }
        activeCommit = nil
        activeAttempt = nil
        return closedReceipt?.meta
    }
}

/// A separate, explicit destination for manual source selection. This never changes the episode
/// credited with playback and never carries a URL, a resume time, or an autoplay intent.
struct FailedEpisodeSourceTarget: Equatable {
    struct Row: Equatable {
        let id: String
        let season: Int?
        let episode: Int?
    }

    let titleID: String
    let video: Row

    static func failure(resolution: String?, issued: String?, preparedLaunch: String?, current: String,
                        hasAlternates: @autoclosure () -> Bool) -> String? {
        if let resolution, let issued, resolution != issued { return nil }
        if let incoming = resolution ?? issued { return incoming }
        return preparedLaunch == current && !hasAlternates() ? current : nil
    }

    init?(titleID: String, videoID: String, rows: [Row], attempted: [Row] = []) {
        guard !titleID.isEmpty, !videoID.isEmpty else { return nil }
        // A prepared direct launch can fail before any inventory arrives. Once there is an
        // inventory, the attempted episode must exist in it, even with an opaque provider ID.
        var inventory = rows
        if inventory.isEmpty, let first = attempted.first { inventory = [first] }
        guard let match = inventory.firstIndex(where: { $0.id == videoID }) else { return nil }
        var row = inventory[match]
        for evidence in attempted {
            guard evidence.id == row.id,
                  row.season == nil || evidence.season == nil || row.season == evidence.season,
                  row.episode == nil || evidence.episode == nil || row.episode == evidence.episode else { return nil }
            row = Row(id: videoID, season: row.season ?? evidence.season, episode: row.episode ?? evidence.episode)
        }
        self.titleID = titleID
        video = row
        inventory[match] = row
        guard index(in: inventory) != nil else { return nil }
    }

    /// The same episode must still exist exactly once in the destination catalog. A provider can
    /// use an opaque video ID, so synthesizing it from the season and episode is unsafe.
    func index(in rows: [Row]) -> Int? {
        guard let index = rows.firstIndex(where: { $0.id == video.id }) else { return nil }
        let row = rows[index]
        guard video.season == nil || video.season == row.season,
              video.episode == nil || video.episode == row.episode else { return nil }
        for (offset, peer) in rows.enumerated() where offset != index {
            if peer.id == row.id { return nil }
            if let season = row.season, let episode = row.episode,
               peer.season == season && peer.episode == episode { return nil }
        }
        return index
    }
}

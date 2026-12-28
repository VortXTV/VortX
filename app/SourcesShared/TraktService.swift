import Foundation

/// Typed async client for the authenticated Trakt.tv data endpoints used by VortX.
///
/// This is the service layer. It is wired into playback + library through `ExternalScrobbleProvider`
/// (the Trakt provider) and `ScrobbleCoordinator`, and into the rails via `TraktRailsModel`. It depends on
/// `TraktAuth` for a live bearer token and on the `TraktModels` types, nothing else (Foundation + Keychain).
///
/// Endpoints covered (https://trakt.docs.apiary.io):
///   - Scrobble:  POST /scrobble/start, /scrobble/pause, /scrobble/stop   (player progress -> Trakt)
///   - Watchlist: POST /sync/watchlist, POST /sync/watchlist/remove, GET /sync/watchlist
///   - History:   POST /sync/history (mark watched), POST /sync/history/remove
///   - Collection: GET /sync/collection
///   - Ratings:   POST /sync/ratings, POST /sync/ratings/remove, GET /sync/ratings/{type}
///
/// NOTE ON SCOPES: Trakt's device-code flow grants the token every scope the application is registered
/// for; the app sends no `scope` parameter anywhere (see `TraktAuth`), so ratings needs no auth change.
///
/// An actor so the shared instance is safe to call from anywhere (player thread, library actions)
/// without external locking. Explicit actions use only the existing access token.
actor TraktService {
    static let shared = TraktService(auth: .shared)

    private let auth: TraktAuth
    private let transport: AuthenticatedHTTPTransport

    init(auth: TraktAuth, transport: AuthenticatedHTTPTransport = .shared) {
        self.auth = auth
        self.transport = transport
    }

    // MARK: - Scrobble (player progress)

    /// Call when playback starts or resumes. `progress` is 0...100. Trakt marks the item as
    /// "watching" and auto-expires it after the remaining runtime, so there is no need to repeat
    /// this for the same item while it keeps playing.
    @discardableResult
    func scrobbleStart(
        item: TraktScrobbleItem,
        progress: Double,
        expectedSession: TraktSessionID
    ) async throws -> TraktScrobbleResponse {
        try await scrobble(
            path: "/scrobble/start",
            item: item,
            progress: progress,
            expectedSession: expectedSession
        )
    }

    /// Call when playback pauses. Trakt saves the progress so the item can resume later.
    @discardableResult
    func scrobblePause(
        item: TraktScrobbleItem,
        progress: Double,
        expectedSession: TraktSessionID
    ) async throws -> TraktScrobbleResponse {
        try await scrobble(
            path: "/scrobble/pause",
            item: item,
            progress: progress,
            expectedSession: expectedSession
        )
    }

    /// Call when playback stops or finishes. Above 80% progress Trakt records a watch (action
    /// `.scrobble`, with a history `id`); between 1% and 79% it records a pause. Below 1% Trakt
    /// answers HTTP 422 and the call throws `.ignored`.
    @discardableResult
    func scrobbleStop(
        item: TraktScrobbleItem,
        progress: Double,
        expectedSession: TraktSessionID,
        beforeDispatch: (@Sendable () throws -> Void)? = nil
    ) async throws -> TraktScrobbleResponse {
        try await scrobble(
            path: "/scrobble/stop",
            item: item,
            progress: progress,
            expectedSession: expectedSession,
            beforeDispatch: beforeDispatch
        )
    }

    private func scrobble(
        path: String,
        item: TraktScrobbleItem,
        progress: Double,
        expectedSession: TraktSessionID,
        beforeDispatch: (@Sendable () throws -> Void)? = nil
    ) async throws -> TraktScrobbleResponse {
        let body = ScrobbleBody(item: item, progress: clampProgress(progress))
        let (data, status) = try await sendSessionBound(
            path: path,
            method: "POST",
            body: body,
            expectedSession: expectedSession,
            beforeDispatch: beforeDispatch
        )
        if status == 422 { throw TraktServiceError.ignored }
        try expectSuccess(status)
        if beforeDispatch != nil, (try? OwnerHistoryExactJSON.Object(data)) == nil { throw TraktServiceError.decoding }
        return try decode(TraktScrobbleResponse.self, from: data)
    }

    // MARK: - Watchlist (library "want to watch")

    /// Add movies/shows/episodes to the user's Trakt watchlist (`POST /sync/watchlist`).
    /// The captured account identity is held through the provider write.
    @discardableResult
    func addToWatchlist(
        _ items: TraktSyncItems,
        expectedSession: TraktSessionID
    ) async throws -> TraktSyncResponse {
        try await syncWrite(
            path: "/sync/watchlist",
            items: items,
            expectedSession: expectedSession
        )
    }

    /// Remove items from the watchlist (`POST /sync/watchlist/remove`).
    /// The captured account identity is held through the provider write.
    @discardableResult
    func removeFromWatchlist(
        _ items: TraktSyncItems,
        expectedSession: TraktSessionID
    ) async throws -> TraktSyncResponse {
        try await syncWrite(
            path: "/sync/watchlist/remove",
            items: items,
            expectedSession: expectedSession
        )
    }

    /// The user's full watchlist (`GET /sync/watchlist`).
    func watchlist(expectedSession: TraktSessionID) async throws -> [TraktWatchlistEntry] {
        let (data, status) = try await sendSessionBoundRead(
            path: "/sync/watchlist",
            expectedSession: expectedSession
        )
        try expectSuccess(status)
        return try decode([TraktWatchlistEntry].self, from: data)
    }

    // MARK: - History (mark watched)

    /// Mark items watched by adding them to history (`POST /sync/history`). Pass `watchedAt` to
    /// backdate; the default lets Trakt stamp "now".
    @discardableResult
    func markWatched(
        _ items: TraktSyncItems,
        expectedSession: TraktSessionID
    ) async throws -> TraktSyncResponse {
        try await syncWrite(
            path: "/sync/history",
            items: items,
            expectedSession: expectedSession
        )
    }

    /// Remove items from watch history (`POST /sync/history/remove`).
    @discardableResult
    func removeFromHistory(
        _ items: TraktSyncItems,
        expectedSession: TraktSessionID
    ) async throws -> TraktSyncResponse {
        try await syncWrite(
            path: "/sync/history/remove",
            items: items,
            expectedSession: expectedSession
        )
    }

    // MARK: - Collection (library "owned")

    /// The user's collection (`GET /sync/collection`). `type` is "movies" or "shows".
    func collection(
        type: TraktCollectionType,
        expectedSession: TraktSessionID
    ) async throws -> [TraktCollectionEntry] {
        let (data, status) = try await sendSessionBoundRead(
            path: "/sync/collection/\(type.rawValue)",
            expectedSession: expectedSession
        )
        try expectSuccess(status)
        return try decode([TraktCollectionEntry].self, from: data)
    }

    private func syncWrite(
        path: String,
        items: TraktSyncItems,
        expectedSession: TraktSessionID
    ) async throws -> TraktSyncResponse {
        let (data, status) = try await sendSessionBound(
            path: path,
            method: "POST",
            body: items,
            expectedSession: expectedSession
        )
        try expectSuccess(status)
        return try decode(TraktSyncResponse.self, from: data)
    }

    // MARK: - Ratings (the 1...10 score the user gave a title)

    /// Set ratings (`POST /sync/ratings`). Trakt treats a re-post of the same title as an UPDATE, so
    /// there is no separate edit call. Pass `ratedAt` on each item to preserve when the user actually
    /// rated. The captured account identity is held through the provider write.
    @discardableResult
    func addRatings(
        _ items: TraktRatingItems,
        expectedSession: TraktSessionID
    ) async throws -> TraktSyncResponse {
        try await ratingsWrite(
            path: "/sync/ratings",
            items: items,
            expectedSession: expectedSession
        )
    }

    /// Clear ratings (`POST /sync/ratings/remove`). The ids alone identify the title; the `rating`
    /// value is not required. The captured account identity is held through the provider write.
    @discardableResult
    func removeRatings(
        _ items: TraktRatingItems,
        expectedSession: TraktSessionID
    ) async throws -> TraktSyncResponse {
        try await ratingsWrite(
            path: "/sync/ratings/remove",
            items: items,
            expectedSession: expectedSession
        )
    }

    /// The user's ratings (`GET /sync/ratings/{type}`). `type` is "movies" or "shows".
    ///
    /// READ-ONLY MIRROR: this is the wire for the local shadow's convergence pass, never an authority.
    /// `TraktRatingsStore` decides what (if anything) a returned row is allowed to change; see the
    /// merge rules there. In particular a title's ABSENCE from this response means nothing and must
    /// never be read as "the user cleared it".
    func ratings(
        type: TraktCollectionType,
        expectedSession: TraktSessionID
    ) async throws -> [TraktRatingEntry] {
        let (data, status) = try await sendSessionBoundRead(
            path: "/sync/ratings/\(type.rawValue)",
            expectedSession: expectedSession
        )
        try expectSuccess(status)
        if TrackerViewer.origin != nil {
            guard status == 200, (try? OwnerHistoryExactJSON.array(data)) != nil else { throw TraktServiceError.decoding }
        }
        return try decode([TraktRatingEntry].self, from: data)
    }

    private func ratingsWrite(
        path: String,
        items: TraktRatingItems,
        expectedSession: TraktSessionID
    ) async throws -> TraktSyncResponse {
        guard let attempt = TrackerDestination.attempt,
              attempt.change.traktItems(at: attempt.date) == items,
              (attempt.change.action == .remove) == (path == "/sync/ratings/remove") else {
            throw TraktServiceError.badURL
        }
        let (data, status) = try await sendSessionBound(
            path: path,
            method: "POST",
            body: items,
            expectedSession: expectedSession
        )
        try expectSuccess(status)
        guard attempt.change.confirms(status, data) else { throw TraktServiceError.decoding }
        return try decode(TraktSyncResponse.self, from: data)
    }

    // MARK: - Check-in (watching somewhere that is not VortX)

    /// Announce on Trakt that the user is watching this RIGHT NOW, somewhere VortX cannot see: a cinema,
    /// someone else's TV, a broadcast (`POST /checkin`). Purely a user-initiated statement about the
    /// outside world; nothing in VortX's own playback path ever calls this (in-app plays are already
    /// covered end to end by the scrobble endpoints above, which own every play we can actually observe).
    ///
    /// Trakt keeps ONE watching slot per account, shared with the live scrobble. When something already
    /// holds it Trakt answers HTTP 409 rather than overwriting, and the body carries the `expires_at` of
    /// the incumbent. That is surfaced as `.alreadyCheckedIn(expiresAt:)` instead of a bare failure so
    /// the caller can name what is in the way. This call NEVER evicts the incumbent on its own: the slot
    /// may hold a live scrobble of a real play on another device, and silently killing it would destroy a
    /// record of something the user genuinely watched. Eviction is `cancelCheckIn()`, and only a person
    /// gets to ask for it.
    @discardableResult
    func checkIn(
        item: TraktScrobbleItem,
        expectedSession: TraktSessionID
    ) async throws -> TraktCheckinResponse {
        let (data, status) = try await sendSessionBound(
            path: "/checkin",
            method: "POST",
            body: CheckinBody(item: item),
            expectedSession: expectedSession
        )
        if status == 201 || status == 409 {
            guard (try? OwnerHistoryExactJSON.Object(data)) != nil else { throw TraktServiceError.decoding }
        }
        if status == 409 {
            // Only a still-live conflict can authorize the destructive replacement prompt.
            guard let conflict = try? AuthenticatedHTTPTransport.decodeJSON(TraktCheckinConflict.self, from: data),
                  let until = TraktDate.parse(conflict.expiresAt), until > Date() else {
                throw TraktServiceError.decoding
            }
            throw TraktServiceError.alreadyCheckedIn(expiresAt: until)
        }
        try expectSuccess(status)
        let receipt = try decode(TraktCheckinResponse.self, from: data)
        // A positive, matching check-in is required before we can offer to end it.
        guard status == 201, let id = receipt.id, id > 0, TraktDate.parse(receipt.watchedAt) != nil,
              Self.matches(receipt, item: item) else { throw TraktServiceError.decoding }
        return receipt
    }

    private static func matches(_ receipt: TraktCheckinResponse, item: TraktScrobbleItem) -> Bool {
        func identifies(_ actual: TraktIDs?, _ target: TraktIDs) -> Bool {
            guard let actual, target.imdb != nil || target.tmdb != nil || target.trakt != nil else { return false }
            return (target.imdb == nil || target.imdb == actual.imdb) &&
                (target.tmdb == nil || target.tmdb == actual.tmdb) &&
                (target.trakt == nil || target.trakt == actual.trakt)
        }
        switch item {
        case .movie(let movie):
            return receipt.show == nil && receipt.episode == nil && identifies(receipt.movie?.ids, movie.ids)
        case .episodeInShow(let show, let episode):
            return receipt.movie == nil && identifies(receipt.show?.ids, show.ids) &&
                receipt.episode?.season == episode.season && receipt.episode?.number == episode.number
        case .episode(let episode):
            guard let ids = episode.ids else { return false }
            return receipt.movie == nil && identifies(receipt.episode?.ids, ids)
        }
    }

    /// Delete the account's active check-in (`DELETE /checkin`, HTTP 204 on success). Trakt answers 404
    /// when nothing is checked in; that is treated as SUCCESS, because the caller's intent ("leave no
    /// active check-in") already holds and surfacing an error for it would only invite a pointless retry.
    func cancelCheckIn(expectedSession: TraktSessionID) async throws {
        let (_, status) = try await sendSessionBound(
            path: "/checkin",
            method: "DELETE",
            expectedSession: expectedSession
        )
        if status == 404 { return }
        try expectSuccess(status)
    }

    /// Read-only per-show next-episode evidence. The caller retains its exact Home intent and
    /// native eligibility authority; this never changes local or remote watched/progress state.
    func nextEpisodeProgress(
        show: TraktShow, expectedSession: TraktSessionID, now: Date = Date()
    ) async throws -> TraktNextEpisodeProgress.Result {
        try Task.checkCancellation()
        guard let id = show.ids.trakt, id > 0 else { throw TraktNextEpisodeProgress.Failure.invalidShow }
        do {
            let (data, status) = try await sendSessionBoundRead(
                path: "/shows/\(id)/progress/watched?hidden=false&specials=false&include_stats=false",
                expectedSession: expectedSession,
                maxResponseBytes: TraktNextEpisodeProgress.maximumResponseBytes
            )
            try Task.checkCancellation()
            try expectSuccess(status)
            let result = try await TraktNextEpisodeProgress.decode(data, show: show, now: now)
            try Task.checkCancellation()
            guard await auth.sessionID == expectedSession else { throw TraktAuthError.sessionChanged }
            return result
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    // MARK: - HTTP plumbing

    /// Exact-session read. Account replacement may proceed while the request is in flight, but its
    /// response is rejected before publication if the session no longer matches.
    private func sendSessionBoundRead(
        path: String,
        expectedSession: TraktSessionID,
        maxResponseBytes: Int = AuthenticatedHTTPTransport.snapshotResponseLimit
    ) async throws -> (Data, Int) {
        try Task.checkCancellation()
        guard let url = URL(string: TraktAuth.apiBase + path) else { throw TraktServiceError.badURL }
        let health = ServiceHealthHistory.shared.begin(.trakt)
        let owner = TrackerViewer.origin
        let token = try await auth.validToken(for: expectedSession, allowRefresh: owner == nil)
        try Task.checkCancellation()
        if let owner, !(await owner.isCurrent()) { throw TraktAuthError.sessionChanged }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2", forHTTPHeaderField: "trakt-api-version")
        request.setValue(TraktAuth.clientID, forHTTPHeaderField: "trakt-api-key")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let timing = health?.startingNow()
        let result = try await perform(
            request, timing: timing,
            maxResponseBytes: maxResponseBytes
        )
        let received = ContinuousClock.now
        try Task.checkCancellation()
        guard await auth.sessionID == expectedSession else { throw TraktAuthError.sessionChanged }
        ServiceHealthHistory.shared.finish(timing, result.1 == 420 ? .rateLimited : .http(result.1), at: received)
        if result.1 == 401 {
            await auth.signOut(ifCurrent: expectedSession, rejectedToken: token)
        }
        return result
    }

    /// Final lifecycle and retry write boundary. The auth actor keeps `expectedSession` and its bearer
    /// leased until the authenticated transport returns, so credentials cannot switch in the validation-to-use gap.
    private func sendSessionBound<Body: Encodable>(
        path: String,
        method: String,
        body: Body,
        expectedSession: TraktSessionID,
        beforeDispatch: (@Sendable () throws -> Void)? = nil
    ) async throws -> (Data, Int) {
        try await sendSessionBound(
            path: path,
            method: method,
            bodyData: try JSONEncoder().encode(body),
            expectedSession: expectedSession,
            beforeDispatch: beforeDispatch
        )
    }

    private func sendSessionBound(
        path: String,
        method: String,
        expectedSession: TraktSessionID
    ) async throws -> (Data, Int) {
        try await sendSessionBound(
            path: path,
            method: method,
            bodyData: nil,
            expectedSession: expectedSession
        )
    }

    private func sendSessionBound(
        path: String,
        method: String,
        bodyData: Data?,
        expectedSession: TraktSessionID,
        beforeDispatch: (@Sendable () throws -> Void)? = nil
    ) async throws -> (Data, Int) {
        let transport = transport
        let health = ServiceHealthHistory.shared.begin(.trakt)
        let viewer = try await TrackerViewer.traktWrite(path: path, method: method)
        let playback = path.hasPrefix("/scrobble/")
        let rating = path == "/sync/ratings" || path == "/sync/ratings/remove"
        let result: (Data, Int, String?) = try await auth.performSessionBoundWrite(
            expectedSession: expectedSession, allowRefresh: playback && TraktPlaybackRetry.profileID == nil
        ) { token in
            guard let url = URL(string: TraktAuth.apiBase + path) else {
                throw TraktServiceError.badURL
            }
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = 20
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("2", forHTTPHeaderField: "trakt-api-version")
            request.setValue(TraktAuth.clientID, forHTTPHeaderField: "trakt-api-key")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.httpBody = bodyData
            if let viewer {
                guard try await TrackerViewer.traktWrite(path: path, method: method) == viewer else { throw TraktAuthError.sessionChanged }
            }
            try beforeDispatch?()
            // The durable claim can wait for a storage flush. A viewer change during
            // that wait is a known non-send, unlike a lost response after dispatch.
            if beforeDispatch != nil {
                guard let viewer, (try? await TrackerViewer.traktWrite(path: path, method: method)) == viewer else {
                    throw AuthenticatedHTTPTransportError.requestNotSent
                }
            }
            let timing = health?.startingNow()
            do {
                let response = try await transport.send(
                    request,
                    allowedHosts: ["api.trakt.tv"],
                    maxResponseBytes: AuthenticatedHTTPTransport.controlResponseLimit,
                    reportNotSent: beforeDispatch != nil || rating
                )
                ServiceHealthHistory.shared.finish(timing, response.statusCode == 420 ? .rateLimited : .http(response.statusCode))
                return (response.data, response.statusCode, response.statusCode == 401 ? token : nil)
            } catch AuthenticatedHTTPTransportError.requestNotSent {
                throw AuthenticatedHTTPTransportError.requestNotSent
            } catch {
                ServiceHealthHistory.shared.finish(timing, .transport(error))
                throw TraktServiceError.transport("Trakt request failed.")
            }
        }
        // Release the write lease before entering the credential boundary.
        if let rejectedToken = result.2 {
            await auth.signOut(ifCurrent: expectedSession, rejectedToken: rejectedToken)
        }
        return (result.0, result.1)
    }

    private func perform(
        _ request: URLRequest, timing: ServiceHealthHistory.Request?,
        maxResponseBytes: Int
    ) async throws -> (Data, Int) {
        do {
            let response = try await transport.send(
                request,
                allowedHosts: ["api.trakt.tv"],
                maxResponseBytes: maxResponseBytes
            )
            return (response.data, response.statusCode)
        } catch {
            ServiceHealthHistory.shared.finish(timing, .transport(error))
            throw TraktServiceError.transport("Trakt request failed.")
        }
    }

    private func expectSuccess(_ status: Int) throws {
        switch status {
        case 200..<300: return
        case 401: throw TraktServiceError.unauthorized
        case 420, 429: throw TraktServiceError.rateLimited
        default: throw TraktServiceError.server(status: status)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try AuthenticatedHTTPTransport.decodeJSON(type, from: data) }
        catch { throw TraktServiceError.decoding }
    }

    /// Trakt rejects progress outside 0...100; keep it in range.
    private func clampProgress(_ value: Double) -> Double { min(max(value, 0), 100) }
}

// MARK: - Scrobble item

/// A scrobble target: a movie, an episode by its own id, or an episode anchored to its show. Encodes
/// to the `{ movie: {...} }` / `{ episode: {...}, show: {...} }` shape Trakt's scrobble endpoints take.
enum TraktScrobbleItem: Sendable, Encodable {
    case movie(TraktMovie)
    case episode(TraktEpisode)
    case episodeInShow(show: TraktShow, episode: TraktEpisode)

    private enum CodingKeys: String, CodingKey { case movie, episode, show }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .movie(let movie):
            try c.encode(movie, forKey: .movie)
        case .episode(let episode):
            try c.encode(episode, forKey: .episode)
        case .episodeInShow(let show, let episode):
            try c.encode(show, forKey: .show)
            try c.encode(episode, forKey: .episode)
        }
    }
}

/// Body for the scrobble endpoints: the item flattened in with a `progress` field.
private struct ScrobbleBody: Encodable {
    let item: TraktScrobbleItem
    let progress: Double

    enum CodingKeys: String, CodingKey { case movie, episode, show, progress }

    func encode(to encoder: Encoder) throws {
        // Flatten the item's keys (movie/episode/show) to the top level alongside progress.
        try item.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(progress, forKey: .progress)
    }
}

/// Body for `POST /checkin`: the item's own keys (`movie`, or `episode` + `show`) at the top level,
/// the same shape the scrobble endpoints take, so `TraktScrobbleItem` is reused rather than cloned.
///
/// No `sharing` field is sent, ON PURPOSE. Trakt then applies the sharing settings the user chose on
/// their OWN Trakt account. VortX has no business overriding someone's privacy choice about where their
/// viewing is broadcast from a button press over here.
private struct CheckinBody: Encodable {
    let item: TraktScrobbleItem

    func encode(to encoder: Encoder) throws { try item.encode(to: encoder) }
}

/// Collection type selector for `GET /sync/collection/{type}`.
enum TraktCollectionType: String, Sendable {
    case movies
    case shows
}

/// Typed errors for the Trakt data calls.
enum TraktServiceError: LocalizedError, Sendable, Equatable {
    case badURL
    case unauthorized
    case rateLimited
    case ignored          // scrobble below 1% progress (HTTP 422)
    /// `POST /checkin` hit the account's one occupied watching slot (HTTP 409). `expiresAt` is when the
    /// incumbent frees it, when Trakt told us (nil if the body was unreadable).
    case alreadyCheckedIn(expiresAt: Date?)
    case server(status: Int)
    case transport(String)
    case decoding

    var errorDescription: String? {
        switch self {
        case .badURL: return "The Trakt service URL is invalid."
        case .unauthorized: return "Trakt could not authorize this request. Try again, or reconnect if you're signed out."
        case .rateLimited: return "Trakt is rate limiting requests. Please try again shortly."
        case .ignored: return "Too little was watched to record on Trakt."
        // Deliberately time-less: the expiry reads as a wall-clock time only after formatting in the
        // user's locale, which is the presenting view's job (this layer has no locale context).
        case .alreadyCheckedIn: return "Trakt already shows you as watching something."
        case .server(let status): return "Trakt returned an error (HTTP \(status))."
        case .transport(let message): return message
        case .decoding: return "Could not read the response from Trakt."
        }
    }
}

// MARK: - Wiring notes (where this is integrated)
//
// 1. Player progress -> scrobble. In the libmpv player core (`Sources/Player/`), where playback
//    state transitions are already observed (the same place that feeds Continue Watching /
//    `reportProgress`), call:
//       - on play/resume:  `await TraktService.shared.scrobbleStart(
//                              item: item, progress: progress, expectedSession: sessionID)`
//       - on pause:        `await TraktService.shared.scrobblePause(
//                              item: item, progress: progress, expectedSession: sessionID)`
//       - on stop/finish:  `await TraktService.shared.scrobbleStop(
//                              item: item, progress: progress, expectedSession: sessionID)`
//    Build the `TraktScrobbleItem` from the playing meta's imdb id:
//       movie:   `.movie(TraktMovie(ids: .imdb(imdbID)))`
//       episode: `.episodeInShow(show: TraktShow(ids: .imdb(showImdbID)),
//                                episode: TraktEpisode(season: s, number: e))`
//    `progress` is the 0...100 percentage the player already computes for resume points.
//    Capture `TraktAuth.storedSessionID` before any await and pass that value through the final write.
//    Also fire only for the MAIN profile (mirror `ProfileStore.activeUsesEngineHistory`) so overlay
//    profiles never push to a shared Trakt account.
//
// 2. Library add -> watchlist. Where the app adds a title to the library (the DetailView "add" action
//    that dispatches the engine `AddToLibrary`), also call, behind the sign-in gate:
//       `try? await TraktService.shared.addToWatchlist(
//            TraktSyncItems(movies: [TraktMovie(ids: .imdb(imdbID))]),
//            expectedSession: sessionID)`
//    For a series use `shows:` instead. Mirror the library "remove" action to `removeFromWatchlist`.
//    Marking an episode/movie watched can call `markWatched(_:expectedSession:)`.
//
// 3. "Connect Trakt" Settings entry. Add a row to the settings/account surface (alongside the
//    existing Stremio sign-in and sync rows in `SyncSettingsView` / the iOS settings screen):
//       - Show "Connect Trakt" when `await TraktAuth.shared.isSignedIn == false`.
//       - On tap: `let code = try await TraktAuth.shared.requestDeviceCode()`, present
//         `code.userCode` + `code.verificationURL` (a QR of the URL fits the existing link-login UI
//         in `LinkLoginView`), then `try await TraktAuth.shared.pollForToken(
//             session: code.session, interval: code.interval, expiresIn: code.expiresIn)`.
//       - When signed in, show "Disconnect Trakt" -> `await TraktAuth.shared.revokeAndSignOut()`.
//    Gate the whole row on `TraktAuth.isConfigured` so it stays hidden until the public client ID is
//    provisioned.

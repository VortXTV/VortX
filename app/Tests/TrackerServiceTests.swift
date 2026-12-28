import Foundation
import os

// Compile with TRACKER_SERVICE_TESTS, TrackerRatingsStoreTests' in-memory dependencies,
// and the production clients. This transport only consumes the explicitly supplied replies.
protocol SIMKLContinueWatchingTransport {}
struct ServiceHealthHistory {
    static let shared = Self()
    enum Provider { case trakt, simkl }
    enum Result { case rateLimited, http(Int), transport(Error) }
    struct Request { func startingNow() -> Self { self } }
    @TaskLocal static var batch: Bool = false
    func begin(_ provider: Provider) -> Request? { nil }
    func batchPermit() -> Bool { true }
    func finish(_ request: Request?, _ result: Result, at: ContinuousClock.Instant = .now) {}
}

extension TraktAuth {
    static let apiBase = "https://trakt.invalid", clientID = "fixture"
    var sessionID: TraktSessionID? { get async { Self.storedSessionID } }
    func validToken(for session: TraktSessionID, allowRefresh: Bool = true) async throws -> String {
        guard session == Self.storedSessionID, !allowRefresh else { throw TraktAuthError.sessionChanged }
        return "fixture"
    }
    func performSessionBoundWrite<Result: Sendable>(
        expectedSession: TraktSessionID, allowRefresh: Bool = true,
        _ operation: @escaping @Sendable (String) async throws -> Result
    ) async throws -> Result {
        try await operation(validToken(for: expectedSession, allowRefresh: allowRefresh))
    }
    func signOut(ifCurrent: TraktSessionID, rejectedToken: String) async { preconditionFailure("Unexpected invalidation") }
}

extension SIMKLAuth {
    static let apiBase = "https://simkl.invalid", clientID = "fixture", userAgent = "fixture"
    static let requiredQueryItems: [URLQueryItem] = []
    var sessionID: SIMKLSessionID? { get async { Self.storedSessionID } }
    func validToken(for session: SIMKLSessionID) async throws -> String {
        guard session == Self.storedSessionID else { throw SIMKLError.sessionChanged }
        return "fixture"
    }
    func performSessionBoundWrite<Result: Sendable>(
        expectedSession: SIMKLSessionID, _ operation: @escaping @Sendable (String) async throws -> Result
    ) async throws -> Result {
        try await operation(validToken(for: expectedSession))
    }
    func signOut(ifCurrent session: SIMKLSessionID) async {
        Harness.state.withLock { if $0.simkl == session { $0.simkl = nil } }
    }
}

struct AuthenticatedHTTPTransport: Sendable {
    static let shared = Self()
    static let snapshotResponseLimit = 100_000, controlResponseLimit = 10_000
    struct Response: Sendable { let data: Data; let statusCode: Int }
    struct Step: Sendable {
        let path: String
        let code: Int
        let body: String
        init(_ path: String, _ code: Int, _ body: String = "") { self.path = path; self.code = code; self.body = body }
    }
    static let replies = OSAllocatedUnfairLock(initialState: [Step]())
    static func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
    func send(_ request: URLRequest, allowedHosts: [String], maxResponseBytes: Int, reportNotSent: Bool = false) async throws -> Response {
        let next = Self.replies.withLock { $0.removeFirst() }
        precondition(request.url?.path == next.path && request.url?.host?.hasSuffix(".invalid") == true)
        precondition(request.httpMethod == "POST")
        if next.path == "/checkin" {
            precondition(TrackerViewer.origin != nil)
        } else if request.httpBody != nil {
            precondition(reportNotSent && TrackerViewer.origin != nil && TrackerDestination.attempt != nil)
        }
        if next.code == 0 { throw AuthenticatedHTTPTransportError.requestNotSent }
        return Response(data: Data(next.body.utf8), statusCode: next.code)
    }
}

@main struct TrackerServiceTests {
    @MainActor static func main() async throws {
        let trakt = TrackerDestination.capture(.trakt)!
        let drop = TrackerDestination.capture(.simkl, drop: true)!
        let rate = TrackerDestination.capture(.simkl)!
        let series = TrackerRatingTarget(catalogID: "tt0000123", type: "series")!
        let episode = TrackerRatingTarget(catalogID: "tt0000123", type: "series", season: 1, episode: 4)!
        let other = TrackerRatingTarget(catalogID: "tmdb:tv:123", type: "series")!
        let film = TrackerRatingTarget(catalogID: "tmdb:movie:123", type: "movie")!
        AuthenticatedHTTPTransport.replies.withLock {
            $0 = [
                .init("/sync/ratings", 0),
                .init("/sync/ratings", 201, #"{"added":{"movies":0,"shows":0,"episodes":1},"not_found":{"episodes":[],"shows":[],"movies":[]}}"#),
                .init("/sync/add-to-list", 201, #"{"added":{"movies":[],"shows":[{"type":"show","to":"dropped","ids":{"imdb":"tt0000123"}}]},"not_found":{"movies":[],"shows":[]}}"#),
                .init("/sync/add-to-list", 403),
                .init("/sync/ratings", 201, "{}")
            ]
        }
        let offline = await trakt.submit(episode, .rate(7))
        precondition(offline == .pending)
        let resumed = await trakt.submit(episode, .rate(7), retry: true, expectedEdit: trakt.entry(episode)?.editID)
        precondition(resumed == .confirmed)
        let confirmed = await drop.submit(series, .drop)
        precondition(confirmed == .confirmed)
        let rejected = await drop.submit(other, .drop)
        precondition(rejected == .uncertain && drop.current && drop.counts.uncertain == 1)
        let missing = await rate.submit(film, .rate(6))
        precondition(missing == .uncertain)
        let entry = rate.entry(film)!
        let stamp = SIMKLRatedAt.string(from: entry.ratedAt)
        let row = #"{"movies":[{"user_rating":6,"user_rated_at":"\#(stamp)","movie":{"ids":{"tmdb":123}}}]}"#
        AuthenticatedHTTPTransport.replies.withLock {
            precondition($0.isEmpty)
            for animeStatus in [503, 206, 200] {
                $0 += [.init("/sync/ratings/movies", 200, row), .init("/sync/ratings/shows", 200),
                       .init("/sync/ratings/anime", animeStatus)]
            }
        }
        let partial = await rate.reconcile(film, edit: entry.editID!)
        precondition(partial == .uncertain && rate.counts.uncertain == 1)
        let incomplete = await rate.reconcile(film, edit: entry.editID!)
        guard incomplete == .uncertain else { print("A partial content response must not release a hold"); exit(1) }
        let readBack = await rate.reconcile(film, edit: entry.editID!)
        precondition(readBack == .confirmed && rate.counts.uncertain == 0)
        precondition(AuthenticatedHTTPTransport.replies.withLock { $0.isEmpty })
        AuthenticatedHTTPTransport.replies.withLock {
            $0 = [
                .init("/checkin", 201, #"{}"#),
                .init("/checkin", 201, #"{"id":14,"watched_at":"2026-12-10T18:30:45Z","movie":{"ids":{"tmdb":123,"tmdb":999}}}"#),
                .init("/checkin", 201, #"{"id":14,"movie":{"ids":{"tmdb":123}}}"#),
                .init("/checkin", 201, #"{"id":14,"watched_at":"2026-12-10T18:30:45Z","movie":{"ids":{"tmdb":999}}}"#),
                .init("/checkin", 201, #"{"id":14,"watched_at":"2026-12-10T18:30:45Z","movie":{"ids":{"tmdb":123}}}"#)
            ]
        }
        let checkIn = TrackerViewer.capture(ExternalSyncToggle.traktCheckin)!
        let original = TraktAuth.storedSessionID!
        for expected in [false, false, false, false, true] {
            let result = try? await TrackerViewer.$origin.withValue(checkIn) {
                try await TraktService.shared.checkIn(item: .movie(.init(ids: .init(tmdb: 123))), expectedSession: original)
            }
            guard (result != nil) == expected else { print("Missing or mismatched check-in receipt"); exit(1) }
        }
        precondition(AuthenticatedHTTPTransport.replies.withLock { $0.isEmpty })
        let future = ISO8601DateFormatter().string(from: Date().addingTimeInterval(300))
        AuthenticatedHTTPTransport.replies.withLock {
            $0 = [.init("/checkin", 409, "{}"), .init("/checkin", 409, #"{"expires_at":"2001-01-01T00:00:00Z"}"#),
                  .init("/checkin", 409, #"{"expires_at":"\#(future)","expires_at":"2001-01-01T00:00:00Z"}"#),
                  .init("/checkin", 409, #"{"expires_at":"\#(future)"}"#)]
        }
        for mayReplace in [false, false, false, true] {
            do {
                _ = try await TrackerViewer.$origin.withValue(checkIn) {
                    try await TraktService.shared.checkIn(item: .movie(.init(ids: .init(tmdb: 123))), expectedSession: original)
                }
                preconditionFailure("A conflict cannot grant a successful check-in")
            } catch TraktServiceError.alreadyCheckedIn(let expires) {
                guard mayReplace, expires != nil else { print("An expired or missing conflict cannot authorize replacement"); exit(1) }
            } catch TraktServiceError.decoding {
                precondition(!mayReplace)
            }
        }
        precondition(AuthenticatedHTTPTransport.replies.withLock { $0.isEmpty })
        print("PASS production clients, no refresh, episode retry, SIMKL drops, 403, partial reads, check-in receipts and replacement authority")
    }
}

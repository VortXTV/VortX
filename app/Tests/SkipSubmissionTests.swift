// Standalone harness. Every submission uses a synthetic transport and fixed provider settings.
import Foundation
import os

struct PlaybackMeta {}
struct PlayerLoadToken: Equatable { let id: Int }
struct CredentialScopeRegistry {
    static let shared = CredentialScopeRegistry()
    typealias Capture = Int
    private let generation = OSAllocatedUnfairLock(initialState: 0)
    func capture() -> Capture { generation.withLock { $0 } }
    func isCurrent(_ capture: Capture) -> Bool { generation.withLock { $0 == capture } }
    func retire() { generation.withLock { $0 += 1 } }
}
enum ApiKeys {
    static func skipDBKey() -> String? { nil }
    static func customSkipKey() -> String? { nil }
}
enum CustomSkipProvider { static func baseURL() -> String? { nil } }
enum VortXEdgeAuth {
    static func sign(_ request: inout URLRequest) { request.setValue("signed", forHTTPHeaderField: "X-Stub") }
}
enum SkipTimestampService {
    static func vortxCacheKey(imdbId: String, season: Int?, episode: Int?, durationSeconds: Double) -> String { "test" }
}
actor SkipTimestampStore {
    static let shared = SkipTimestampStore()
    private var retired = Set<String>()
    func invalidate(for key: String) { retired.insert(key) }
    func drained() -> Set<String> {
        defer { retired.removeAll() }
        return retired
    }
}

@main struct SkipSubmissionTests {
    @MainActor static func main() async throws {
        typealias Client = SkipDBClient
        let editor = Client.Editor(meta: PlaybackMeta(), load: .init(id: 1), session: "first", sourceGeneration: 0, episodeGeneration: 0)
        precondition(editor.owns(load: .init(id: 1), session: "first", sourceGeneration: 0, episodeGeneration: 0))
        precondition(!editor.owns(load: .init(id: 2), session: "first", sourceGeneration: 0, episodeGeneration: 0))
        precondition(!editor.owns(load: .init(id: 1), session: "second", sourceGeneration: 0, episodeGeneration: 0))
        precondition(!editor.owns(load: .init(id: 1), session: "first", sourceGeneration: 1, episodeGeneration: 0))
        precondition(!editor.owns(load: .init(id: 1), session: "first", sourceGeneration: 0, episodeGeneration: 1))
        CredentialScopeRegistry.shared.retire()
        CredentialScopeRegistry.shared.retire() // signing back into the same account must not revive this edit
        precondition(!editor.owns(load: .init(id: 1), session: "first", sourceGeneration: 0, episodeGeneration: 0))
        let all = Client.Destinations(communityKey: "community-test", customBase: "https://mirror.invalid", customKey: "mirror-test")
        let none = Client.Destinations.configured()
        let film = SkipEditPolicy.Submission(mediaType: "movie", imdbId: "tt1234567", videoId: "tt1234567", saved: false, declaredSeason: nil, episode: nil,
                                             kind: "intro", startSeconds: 1, endSeconds: 21, durationMs: nil)
        let episode = SkipEditPolicy.Submission(mediaType: "series", imdbId: film.imdbId, videoId: "tt1234567:0:1", saved: false, declaredSeason: 0, episode: 1,
                                                kind: "recap", startSeconds: 0, endSeconds: 20, durationMs: 20_000)
        func mounted(_ video: String, season: Int?, episode: Int? = 1, type: String = "series",
                     saved: Bool = false, witness: SkipEditPolicy.CatalogueEpisode? = nil) -> SkipEditPolicy.Submission {
            .init(mediaType: type, imdbId: film.imdbId, videoId: video, saved: saved, declaredSeason: season, episode: episode,
                  kind: "intro", startSeconds: 1, endSeconds: 21, durationMs: nil, catalogueEpisode: witness)
        }
        let inferred = mounted("tt1234567:0:1", season: nil)
        precondition(inferred.season == 0 && inferred.issue == nil)
        precondition(mounted("tt1234567:2:1", season: 2).issue == nil)
        typealias Row = (id: String, season: Int?, episode: Int?)
        let row: Row = ("opaque", 2, 1)
        let other: Row = ("other", 1, 3)
        func catalogue(_ rows: [Row], seriesId: String? = "tt1234567") -> SkipEditPolicy.CatalogueEpisode? {
            SkipEditPolicy.CatalogueEpisode(seriesId: seriesId, videoId: row.id, rows: rows) { $0 }
        }
        let unique = catalogue([other, row])
        let online = mounted(row.id, season: 2, witness: unique)
        precondition(online.issue == nil && online.retainsCatalogueEpisode(online))
        precondition(catalogue([row, row]) == nil && catalogue([row, ("opaque", 3, 1)]) == nil)
        precondition(catalogue([("opaque", nil, 1), row]) == nil && catalogue([row, ("opaque", 2, nil)]) == nil)
        precondition(catalogue([other]) == nil && catalogue([row], seriesId: nil) == nil)
        func refreshed(_ id: String, type: String = "series", launch: [Row] = []) -> SkipEditPolicy.Submission {
            let source = SkipEditPolicy.CatalogueEpisode(seriesId: film.imdbId, videoId: row.id, rows: launch,
                                                        refreshed: (id, type, [row])) { $0 }
            return mounted(row.id, season: 2, witness: source)
        }
        precondition(refreshed(film.imdbId).issue == nil)
        let foreign = refreshed("tt7654321")
        precondition(foreign.issue != nil && refreshed(film.imdbId, type: "movie").issue != nil)
        precondition(refreshed("tt7654321", launch: [row]).issue != nil)
        let duplicateRows = mounted(row.id, season: 2, witness: catalogue([row, row]))
        precondition(!online.retainsCatalogueEpisode(duplicateRows))
        var checks = 0
        let expired = await Client.submit(online, to: none, current: {
            checks += 1
            return online.retainsCatalogueEpisode(checks == 1 ? online : foreign)
        }, configured: { none }) { _ in fatalError("Changed catalogue reached the transport") }
        precondition(expired.receipts.map(\.outcome) == [.cancelled])
        let sent = await Client.submit(online, to: none, current: { true }, configured: { none }) { request in
            let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            precondition(json["imdb_id"] as? String == "tt1234567" && json["season"] as? Int == 2)
            precondition(json["episode"] as? Int == 1 && !String(decoding: request.httpBody!, as: UTF8.self).contains("opaque"))
            return (201, Data(#"{"status":"approved"}"#.utf8))
        }
        precondition(sent.receipts.map(\.outcome) == [.approved])
        precondition(mounted("tt1234567:2:1", season: 2, saved: true).issue == nil)
        precondition(mounted("tt1234567:0:1", season: nil, saved: true).issue == nil)
        for draft in [
            mounted("opaque", season: 2), duplicateRows, foreign, mounted("opaque", season: 2, saved: true, witness: unique),
            mounted("opaque", season: 2, witness: catalogue([row], seriesId: "tt7654321")),
            mounted("opaque", season: 3, witness: unique), mounted("opaque", season: 2, episode: 2, witness: unique),
            mounted("other", season: 2, witness: unique), mounted("tt1234567:2:2", season: 2, saved: true),
            mounted("tt1234567:1:1", season: nil), mounted("tt1234567:0:2", season: nil),
            mounted("tt7654321:0:1", season: nil), mounted("opaque", season: nil),
            mounted("tt1234567:1:1", season: 0), mounted("opaque", season: 0),
            mounted("tt1234567:0:1", season: 1), mounted("tt1234567:1:2", season: 1),
            mounted("tt7654321:1:1", season: 1), mounted("tt1234567", season: 1),
            mounted("tt1234567:1:1:2", season: 1), mounted(" ", season: 1),
            mounted("tt1234567:1:1", season: nil, episode: nil, type: "movie")
        ] {
            let refused = await Client.submit(draft, to: all, current: { true }, configured: { all }) { _ in
                fatalError("An unverified title reached the transport")
            }
            precondition(refused.receipts.map(\.outcome) == [.invalid, .invalid, .invalid])
        }
        precondition(all.summary(for: film) == "Send to VortX · Community · Custom")
        precondition(none.summary(for: film) == "Send to VortX")
        let duplicate = Client.Destinations(communityKey: "community-test", customBase: "https://API.SKIPDB.TV:443/", customKey: nil)
        precondition(duplicate.enabled == [.primary, .community])
        let changed = Client.Destinations(communityKey: "other-test", customBase: "https://other.invalid", customKey: nil)
        let revoked = await Client.submit(film, to: all, current: { true }, configured: { changed }) { request in
            precondition(request.url!.host == "skip.vortx.tv")
            return (403, Data())
        }
        precondition(revoked.receipts.map(\.outcome) == [.rejected, .cancelled, .cancelled])
        let keyless = Client.Destinations(communityKey: nil, customBase: "https://mirror.invalid", customKey: nil)
        let optional = await Client.submit(episode, to: keyless, current: { true }, configured: { keyless }) { request in
            precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
            let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            precondition(json["season"] as? Int == 0 && json["episode"] as? Int == 1)
            if request.url!.host == "skip.vortx.tv" { return (429, Data()) }
            precondition(request.url!.host == "mirror.invalid")
            return (201, Data(#"{"status":"approved"}"#.utf8))
        }
        precondition(optional.receipts.map(\.outcome) == [.limited, .approved] && !optional.stored)
        let approvedMirror = SkipDBLookup(imdbId: episode.imdbId, season: 0, episode: 1,
            durationSeconds: 20, customBase: keyless.customBase)!.cacheKey
        guard await SkipTimestampStore.shared.drained() == [approvedMirror] else {
            print("FAIL approved mirror retained its stale episode despite the primary being rate limited")
            exit(1)
        }
        let publicFilm = SkipDBLookup(imdbId: film.imdbId, season: nil, episode: nil, durationSeconds: 0)!.cacheKey
        let customFilm = SkipDBLookup(imdbId: film.imdbId, season: nil, episode: nil,
            durationSeconds: 0, customBase: all.customBase)!.cacheKey
        for mask in 0..<8 {
            var sent: [String: Int] = [:]
            let result = await Client.submit(film, to: all, current: { true }, configured: { all }) { request in
                let host = request.url!.host!
                sent[host, default: 0] += 1
                let index = ["skip.vortx.tv", "api.skipdb.tv", "mirror.invalid"].firstIndex(of: host)!
                precondition(request.httpMethod == "POST")
                precondition(request.value(forHTTPHeaderField: "Authorization") == [nil, "Bearer community-test", "Bearer mirror-test"][index])
                precondition(request.value(forHTTPHeaderField: "X-Stub") == (index == 0 ? "signed" : nil))
                let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                precondition(Set(json.keys) == ["imdb_id", "segment_type", "start_ms", "end_ms"])
                precondition(json["start_ms"] as? Int == 1000 && json["end_ms"] as? Int == 21000)
                return mask & (1 << index) != 0 ? (201, Data(#"{"ok":true}"#.utf8)) : (403, Data(#"{"error":"test-private"}"#.utf8))
            }
            precondition(sent.count == 3 && sent.values.allSatisfy { $0 == 1 })
            let expected = ["test", publicFilm, customFilm].enumerated().compactMap { (i, key) in
                mask & (1 << i) != 0 ? key : nil
            }
            let retired = await SkipTimestampStore.shared.drained()
            precondition(retired == Set(expected))
            precondition(result.stored == (mask & 1 != 0) && result.receipts.count == 3)
            for (i, receipt) in result.receipts.enumerated() {
                precondition(receipt.outcome == (mask & (1 << i) != 0 ? .submitted : .rejected))
            }
            precondition(!result.message.contains("test-") && !result.message.contains("tt1234567"))
        }
        // A configured public mirror has a distinct read key, even though the POST is deduplicated.
        let rounded = await Client.submit(episode, to: duplicate, current: { true }, lookupDuration: 19.9996,
                                          configured: { duplicate }) { request in
            if request.url!.host == "skip.vortx.tv" { return (429, Data()) }
            return (409, Data(#"{"status":"already_approved"}"#.utf8))
        }
        precondition(rounded.receipts.map(\.outcome) == [.limited, .duplicate])
        let alias = SkipDBLookup(imdbId: episode.imdbId, season: 0, episode: 1, durationSeconds: 19.9996,
                                 customBase: duplicate.customBase)!.cacheKey
        let aliasKeys = await SkipTimestampStore.shared.drained()
        precondition(aliasKeys == ["skipdb:v3:tt1234567:0:1:19:20000", alias])
        let testCases: [(Int, String, Client.Outcome)] = [
            (201, #"{"status":"pending"}"#, .pending), (200, #"{"status":"approved"}"#, .approved),
            (409, #"{"status":"already_approved"}"#, .duplicate), (409, #"{"error":"hidden","conflicting_segment_id":17}"#, .conflict),
            (409, "unknown", .rejected), (200, #"{"error":"private"}"#, .rejected),
            (422, "private", .invalid), (429, "private", .limited), (307, "", .rejected),
            (200, #"{"ok":false}"#, .rejected), (200, "not JSON", .uncertain), (202, "", .pending)
        ]
        for (status, body, expected) in testCases {
            let report = await Client.submit(episode, to: none, current: { true }, configured: { all }) { request in
                let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                precondition(json["season"] as? Int == 0 && json["episode"] as? Int == 1 && json["duration_ms"] as? Int == 20000)
                return (status, Data(body.utf8))
            }
            precondition(report.receipts.map(\.outcome) == [expected])
            precondition(report.stored == (expected == .approved))
        }
        let mixed = await Client.submit(episode, to: all, current: { true }, configured: {
            .init(communityKey: "community-test", customBase: nil, customKey: nil)
        }) { request in
            if request.url!.host == "skip.vortx.tv" { return (204, Data()) }
            precondition(request.url!.host == "api.skipdb.tv")
            throw URLError(.timedOut)
        }
        precondition(mixed.stored && mixed.receipts.map(\.outcome) == [.submitted, .uncertain, .cancelled])
        let retired = await Client.submit(film, to: all, current: {
            editor.owns(load: .init(id: 1), session: "first", sourceGeneration: 0, episodeGeneration: 0)
        }, configured: { all }) { _ in fatalError("retired editor sent a request") }
        precondition(retired.receipts.map(\.outcome) == [.cancelled, .cancelled, .cancelled])
        let invalid = SkipEditPolicy.Submission(mediaType: "movie", imdbId: film.imdbId, videoId: film.imdbId, saved: false, declaredSeason: nil, episode: nil,
                                                kind: "recap", startSeconds: 1, endSeconds: 21, durationMs: nil)
        let rejected = await Client.submit(invalid, to: all, current: { true }, configured: { all }) { _ in fatalError("invalid editor sent a request") }
        precondition(rejected.receipts.map(\.outcome) == [.invalid, .invalid, .invalid])
        let short = SkipEditPolicy.Submission(mediaType: "movie", imdbId: film.imdbId, videoId: film.imdbId, saved: false, declaredSeason: nil, episode: nil,
                                              kind: "intro", startSeconds: 1, endSeconds: 3, durationMs: nil)
        let partial = await Client.submit(short, to: all, current: { true }, configured: { all }) { request in
            precondition(request.url!.host == "skip.vortx.tv")
            return (200, Data(#"{"ok":true}"#.utf8))
        }
        precondition(partial.receipts.map(\.outcome) == [.submitted, .invalid, .invalid])
        precondition(!all.summary(for: short).hasPrefix("Send to VortX · Community"))
        let url = URL(string: "https://provider.invalid")!
        var redirect = URLRequest(url: URL(string: "https://other.invalid")!)
        redirect.httpBody = Data("synthetic".utf8)
        redirect.setValue("Bearer secret-test", forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: url) // suspended, never resumed
        let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: nil)!
        let refused: Bool = await withCheckedContinuation { continuation in
            Client.NoRedirect().urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: redirect) {
                continuation.resume(returning: $0 == nil)
            }
        }
        session.invalidateAndCancel()
        precondition(refused)
        print("PASS skip submission, all 8 destination combinations, response mapping, ownership, payloads and redirects")
    }
}

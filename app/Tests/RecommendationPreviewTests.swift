import Foundation

// The model script supplies the production recommendation methods, identity rules and card type.
// A lower-ranked alias has to start its preview to release the higher-ranked provider lookup.
private actor Requests {
    static let shared = Requests()
    private var waiting: CheckedContinuation<Void, Never>?
    private var timedOut = false
    private var external: [Int] = []
    private var previews: [String] = []
    private var stages: Set<String> = []
    private var cancelled: Set<String> = []

    func stall(_ stage: String) async {
        stages.insert(stage)
        do { try await Task.sleep(for: .seconds(5)) }
        catch { if Task.isCancelled { cancelled.insert(stage) } }
    }

    func verifyCancellation(_ task: Task<[MetaPreview], Never>) async {
        let both: Set<String> = ["preview", "identity"]
        for _ in 0..<300 {
            if stages == both { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        let result = await task.value
        precondition(stages == both && cancelled == both && result.isEmpty)
    }

    func resolve(_ id: Int) async {
        external.append(id)
        if id == 2 && !previews.contains("tt1000002") && !timedOut {
            await withCheckedContinuation { waiting = $0 }
        }
    }

    func preview(_ id: String) {
        previews.append(id)
        if id == "tt1000002" {
            waiting?.resume()
            waiting = nil
        }
    }

    func expire() {
        timedOut = true
        waiting?.resume()
        waiting = nil
    }

    func verify() {
        precondition(!timedOut, "A verified preview waited for every external ID")
        precondition(external.sorted() == [1, 2, 3, 5, 6, 7, 8, 9, 10, 11, 12])
        precondition(previews.sorted() == [1, 2, 3, 7, 8, 9, 12].map { "tt\(1_000_000 + $0)" })
    }
}

enum ApiKeys {
    static func effectiveTMDBKey() -> String { "fixture" }
}

enum TMDBClient {
    static func get(_ path: String, current: @MainActor @Sendable () -> Bool) async -> [String: Any]? {
        guard !Task.isCancelled, await current() else { return nil }
        switch path {
        case "/find/tt9000001?external_source=imdb_id&api_key=fixture":
            let seed: [String: Any] = ["id": 80, "media_type": "movie", "original_language": "ko"]
            return ["movie_results": [seed]]
        case "/movie/80/recommendations?api_key=fixture":
            let rows: [[String: Any]] = [14, 1, 2, 3, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13].map { id in
                ["id": id, "original_language": id == 2 || id == 3 ? "ko" : "en",
                 "media_type": id == 4 ? "tv" : "movie", "adult": id == 14]
            }
            return ["results": rows]
        case "/find/tt9000003?external_source=imdb_id&api_key=fixture":
            return ["movie_results": [["id": 82]]]
        case "/movie/82/recommendations?api_key=fixture":
            return ["results": [["id": 21], ["id": 22]]]
        case "/movie/21/external_ids?api_key=fixture":
            return ["id": 21, "imdb_id": "tt1000021"]
        case "/movie/22/external_ids?api_key=fixture":
            await Requests.shared.stall("identity")
            return ["id": 22, "imdb_id": "tt1000022"]
        case "/find/tt9000002?external_source=imdb_id&api_key=fixture":
            let seed: [String: Any] = ["id": 81, "media_type": "tv"]
            return ["tv_results": [seed]]
        case "/tv/81/recommendations?api_key=fixture":
            let title: [String: Any] = ["id": 20, "media_type": "tv"]
            return ["results": [title]]
        case "/tv/20/external_ids?api_key=fixture":
            return ["id": 20, "imdb_id": "tt1000020"]
        default:
            let parts = path.split(separator: "/")
            guard parts.count == 3, parts[0] == "movie", let id = Int(parts[1]),
                  parts[2] == "external_ids?api_key=fixture" else { fatalError("Unexpected fixture route") }
            await Requests.shared.resolve(id)
            if id == 11 { return nil }
            let imdb = id == 6 ? "tt0000000" : "tt\(1_000_000 + (id == 10 ? 2 : id))"
            return ["id": id == 5 ? 99 : id, "imdb_id": imdb]
        }
    }
}

struct AddonClient {
    static let cinemeta = "fixture"
    @MainActor static var currentViewer = true

    func meta(base: String, type: String, id: String,
              current: @MainActor @Sendable () -> Bool) async throws -> MetaPreview {
        precondition(base == Self.cinemeta)
        guard await current() else { throw CancellationError() }
        await Requests.shared.preview(id)
        if id == "tt1000021" { await Requests.shared.stall("preview") }
        if id == "tt1000020" {
            precondition(type == "series")
            await MainActor.run { Self.currentViewer = false }
        }
        if id == "tt1000012" {
            return try JSONDecoder().decode(MetaPreview.self, from: Data(
                #"{"id":"tt1000012","type":"movie","name":"Film","adult":true,"poster":"/tt1000012.jpg"}"#.utf8))
        }
        return MetaPreview(id: id == "tt1000007" ? "tt3000007" : id,
                           type: id == "tt1000008" ? "series" : type,
                           name: id == "tt1000009" ? "  " : id, poster: "/\(id).jpg",
                           posterShape: nil, popularity: nil)
    }
}

@main
enum RecommendationPreviewTests {
    @MainActor static func main() async {
        // This timer only breaks the dependency cycle in the old two-stage implementation.
        let watchdog = Task {
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            await Requests.shared.expire()
        }
        let cards = await AddonClient.tmdbSimilar(type: "movie", imdbID: "tt9000001")
        watchdog.cancel()
        await Requests.shared.verify()
        precondition(cards.map(\.id) == ["tt1000002", "tt1000003", "tt1000001"])
        precondition(cards.allSatisfy { $0.type == "movie" && $0.poster == "/\($0.id).jpg" })

        let interrupted = Task { await AddonClient.tmdbSimilar(type: "movie", imdbID: "tt9000003") }
        await Requests.shared.verifyCancellation(interrupted)
        print("Cancelling a recommendation row retires both in-flight steps")

        let retired = await AddonClient.tmdbSimilar(type: "series", imdbID: "tt9000002",
                                                   current: { AddonClient.currentViewer })
        precondition(!AddonClient.currentViewer && retired.isEmpty)
        print("Verified overlapping preview work, rank, identity, lookup bounds and viewer retirement")
    }
}

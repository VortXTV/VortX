import Combine
import Foundation

struct RandomPickUIAccess {
    @MainActor static var active = true
    @MainActor static func capture(profiles: ProfileStore, core: CoreBridge) -> Self? { active ? .init() : nil }
    @MainActor func isNavigationCurrent(profiles: ProfileStore, core: CoreBridge) -> Bool { Self.active }
}

extension CoreBridge {
    struct Request { let metaID: String }
    struct Details {
        struct Selection {
            struct Path { let type = "movie"; var resource = "meta" }
            var liveProvider: String?
            var metaPath = Path()
        }
        struct Meta {
            struct Hints { var defaultVideoId: String?; var hasScheduledVideos: Bool? }
            var id = "tt1000002", type = "movie"
            var cast = ["Kai Field"], genres = ["Drama"]
            var behaviorHints: Hints? = .init()
        }
        var selected: Selection? = .init()
        var selectedMetaID: String? = "tt1000002"
        var meta: Meta? = .init()
    }
    static var slot: Details? = .init()
    var currentMetaLoadTarget: Request? { .init(metaID: "tt1000002") }
    var metaDetails: Details? { Self.slot }

    static var playback: VortxJSON?
    func nativePlaybackSnapshot() -> VortxJSON? { Self.playback }
}

@MainActor final class RecommendationFeedback {
    static let shared = RecommendationFeedback()
    struct Viewer: Equatable { var epoch = UUID() }
    struct Mask {
        let denied: Set<String>
        func allows(type: String, id: String) -> Bool { !denied.contains(type + ":" + id) }
    }
    var viewer: Viewer? = .init()
    var revision: UInt64 = 0
    var mask: Mask? = .init(denied: [])
}

extension CatalogPrefsStore {
    static var territory: String?
    static func regionOverride() -> String? { territory }
}

@MainActor enum CastMatchAdmissionTests {
    static func run() async throws {
        let profiles = ProfileStore.shared, core = CoreBridge.shared, store = HomeCatalogueStore.shared
        let profile = profiles.active!.id, namespace = UUID().uuidString
        core.binding = .init(profileID: profile, sessionGeneration: UUID(), credential: .init(namespace: namespace))
        defer { store.purge(account: namespace, profileID: profile) }
        let id = "source|movie|row"
        let raw = #"{"selected":{"extra":[]},"catalogs":[[{"request":{"base":"source","path":{"resource":"catalog","id":"row","type":"movie","extra":[]}},"content":{"type":"Ready"},"pageGeneration":"p"}]]}"#
        let value = try JSONDecoder().decode(VortxJSON.self, from: Data(raw.utf8))
        let receipt = VortxNativeCoreFacade.ChangeReceipt(values: ["board": value])
        let card = CastMatchesTests.preview("tt1000001", ["Kai Field"])
        core.boardRows = [.init(pageGeneration: "p", id: id, title: "Example", type: "movie", items: [card], engineIndex: 0)]
        let feedback = RecommendationFeedback.shared
        let viewer = feedback.viewer!
        func visit() -> CastMatchVisit? { CastMatchVisit.capture(for: viewer) }
        precondition(visit() == nil)
        core.homeCatalogueAdmitted = true
        core.publish(receipt)
        func openSeed() -> CastMatchRoute? {
            CastMatchRoute.capture(viewer: viewer, id: "tmdb:movie:720", requestID: "tt1000002", type: "movie")
        }
        let picked = openSeed()!
        precondition(picked.seed.ids.contains("tmdb:720") && picked.seed.genres == ["Drama"])
        CoreBridge.slot?.meta?.id = "tt1000003"
        precondition(openSeed() == nil && picked.current, "accepted selection survives the child taking the slot")
        CoreBridge.slot = .init()
        CoreBridge.slot?.selected?.liveProvider = "live"
        precondition(openSeed() == nil)
        CoreBridge.slot = .init()
        CoreBridge.slot?.selected?.metaPath.resource = "stream"
        precondition(openSeed() == nil, "a stream is not a title")
        CoreBridge.slot = .init()
        CoreBridge.slot?.meta?.behaviorHints?.defaultVideoId = "tt1000004"
        precondition(openSeed() == nil, "contradictory IMDb aliases")
        CoreBridge.slot = .init()
        feedback.mask = .init(denied: ["movie:tmdb:720"])
        precondition(!picked.current && openSeed() == nil)
        feedback.mask = .init(denied: [])
        RandomPickUIAccess.active = false
        precondition(!picked.current && openSeed() == nil)
        RandomPickUIAccess.active = true
        let original = visit()!
        precondition(original.rows.count == 1)
        let seed = CastMatches.Title(type: "movie", ids: ["tt1000002"], cast: [.init("Kai Field")])
        func projection() async -> [String]? {
            await visit()?.project(seed: seed, details: [])?.hits.map(\.route)
        }
        let admitted = await projection()
        precondition(admitted == ["tt1000001"])
        let results = await original.project(seed: seed, details: [])!
        let selected = results.hits.first!
        precondition(original.card(for: selected)?.id == "tt1000001")
        CatalogPrefsStore.territory = "GB"
        let uk = visit()!
        CatalogPrefsStore.territory = "FR"
        precondition(visit()?.key != uk.key && uk.card(for: selected) == nil)
        CatalogPrefsStore.territory = nil
        let backup = core.boardRows
        let deniedCopy = CastMatchesTests.preview("imdb:tt1000001", links: [["category": "hidden", "name": "true"]])
        core.boardRows = [.init(pageGeneration: "p", id: id, title: "Example", type: "movie",
                                items: [card, deniedCopy], engineIndex: 0)]
        precondition(visit()?.card(for: selected) == nil, "a late veto must invalidate the same published route")
        core.boardRows = backup
        feedback.mask = .init(denied: ["movie:imdb:tt1000001"])
        let denied = await projection()
        precondition(denied == [] && visit()?.card(for: selected) == nil)
        feedback.mask = .init(denied: [])
        let cancelled = Task { await projection() }
        cancelled.cancel()
        let afterCancel = await cancelled.value
        precondition(afterCancel?.isEmpty != false)
        core.boardRows[0].pageGeneration = "retired"
        precondition(visit()?.rows.isEmpty == true && visit()?.card(for: selected) == nil)
        core.boardRows[0].pageGeneration = "p"
        core.current?.registryGeneration = UUID()
        precondition(visit() == nil)
        core.current = receipt
        profiles.needsPicker = true
        precondition(visit() == nil)
        profiles.needsPicker = false
        profiles.active?.isKids = true
        precondition(visit() == nil)
        profiles.active?.isKids = false
        HomeRailPreferences.hidden = true
        precondition(visit() == nil)
        HomeRailPreferences.hidden = false
        CatalogPrefsStore.hiddenRows = [id]
        precondition(visit()?.rows.isEmpty == true)
        CatalogPrefsStore.hiddenRows = []
        ProfileStore.disabled = ["source"]
        precondition(visit()?.rows.isEmpty == true)
        ProfileStore.disabled = []
        core.addons[0].manifest.catalogs[0].permitsHome = false
        precondition(visit()?.rows.isEmpty == true)
        core.addons[0].manifest.catalogs[0].permitsHome = true
        let owner = store.owner!
        var layout = store.layout
        let folder = layout.createFolder("Group")!
        layout.place(HomeCatalogueLayout.catalogue(id), in: folder)
        precondition(store.save(layout, for: owner))
        precondition(visit()?.rows.isEmpty == true)
        var window = HomeCatalogueWindow()
        window.open(folder)
        store.show(window, replacing: .init(), for: owner, revision: store.revision)
        precondition(visit()?.rows.count == 1)
        layout.watching.visibility = .hide
        precondition(store.save(layout, for: owner))
        precondition(visit()?.key.history != nil)
        let unavailable = await projection()
        precondition(unavailable == nil)
        CoreBridge.playback = .object(["history": .array([.object(["metaId": .string("imdb:tt1000001"),
            "type": .string("movie"), "watched": .bool(true), "name": .string("Example"),
            "updatedAt": .integer(1)])]), "continueWatching": .array([])])
        let watched = await projection()
        precondition(watched == [])
        feedback.revision += 1
        precondition(visit()?.key != original.key)
        feedback.mask = nil
        precondition(visit() == nil)
        feedback.mask = .init(denied: [])
        feedback.viewer = nil
        precondition(visit() == nil)
        feedback.viewer = .init()
        precondition(visit() == nil, "a profile round trip cannot adopt another viewer's selection")
    }
}

// Feed only static synthetic dictionaries through the real TMDB credit mapper.
enum ApiKeys {
    static func effectiveTMDBKey() -> String { "" }
}

extension TMDBClient {
    static func get(_ path: String) async -> [String: Any]? {
        if path.hasPrefix("/find/tt1000004") { return ["movie_results": [["id": 95, "media_type": "tv"]]] }
        if path.hasPrefix("/find/tt1000002") { return ["movie_results": [["id": 74], ["id": 78]]] }
        if path.hasPrefix("/find/tt1000003") { return ["movie_results": [["id": 79]]] }
        if path.hasPrefix("/movie/79/") { return ["id": 80, "cast": [["name": "Kai Field", "id": 8]]] }
        if path.hasPrefix("/find/") { return ["movie_results": [["id": 74]]] }
        return ["cast": [["name": "A Missing"], ["name": "B False", "id": true],
                         ["name": "C Real", "id": 8], ["name": "D Invalid", "id": -42],
                         ["name": "E Director", "job": "Director"], ["name": "F Writer", "department": "Writing"]]]
    }
}

@MainActor extension CastMatchAdmissionTests {
    static func evidence() async {
        let ambiguous = await TMDBClient.credits(imdbID: "tt1000002", type: "movie")
        let contradictory = await TMDBClient.credits(imdbID: "tt1000003", type: "movie")
        let wrongType = await TMDBClient.credits(imdbID: "tt1000004", type: "movie")
        precondition(ambiguous == nil && contradictory == nil && wrongType == nil, "Never borrow another title's cast")
        let viewer = RecommendationFeedback.shared.viewer!
        let result = await TMDBClient.credits(imdbID: "tt1000001", type: "movie")!
        precondition(result.tmdbID == 74 && result.cast.map(\.id) == [-1, -2, 8, -4])
        CastMatchCredits.remember(result, type: "movie", imdb: "tt1000001", for: viewer)
        let titles = CastMatchCredits.read(for: viewer)
        precondition(titles.count == 1 && titles[0].ids == ["tt1000001", "tmdb:74"])
        precondition(titles[0].cast.compactMap(\.person) == [8])
        CastMatchCredits.remember(result, type: "movie", imdb: "tt9000021", for: viewer)
        precondition(CastMatchCredits.read(for: viewer).first?.ids.first == "tt1000001",
                     "a response contradicting the offline title mapping is not trusted")
        RecommendationFeedback.shared.viewer = .init()
        CastMatchCredits.remember(result, type: "movie", imdb: "tt1000001", for: viewer)
        precondition(CastMatchCredits.read(for: viewer).isEmpty)
        precondition(CastMatchCredits.read(for: RecommendationFeedback.shared.viewer!).isEmpty)
    }
}

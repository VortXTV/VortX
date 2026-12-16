// Standalone fixture. Every provider, account and preference suite here is isolated from the app.
import Foundation

@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var generation = UUID()
}

enum PlaybackMutationTarget: Equatable {
    struct Binding: Equatable {
        let profileID: UUID
        let credential: CredentialScopeRegistry.Capture
        let generation: UUID
    }
    case native(Binding?)
    @MainActor static func capture(core: CoreBridge) -> Self {
        .native(ProfileStore.shared.active.map {
            .init(profileID: $0.id, credential: CredentialScopeRegistry.shared.capture(), generation: core.generation)
        })
    }
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { self == .capture(core: core) }
}

@MainActor final class CredentialScopeRegistry {
    struct Capture: Equatable { let namespace: String }
    static let shared = CredentialScopeRegistry()
    var account = "one"
    func capture() -> Capture { .init(namespace: account) }
    func isCurrent(_ capture: Capture) -> Bool { capture == self.capture() }
}

@MainActor final class ProfileStore {
    struct Profile { var id = UUID(); var isKids = false }
    static let shared = ProfileStore()
    var active: Profile? = Profile()
    var needsPicker = false
    static func activeIsKids() -> Bool { shared.active?.isKids == true }
}

enum HomeRail { case topPicks, becauseYouWatched, forYou }
@MainActor final class HomeRailPreferences {
    static let shared = HomeRailPreferences()
    var hidden: Set<HomeRail> = []
    func isHidden(_ rail: HomeRail) -> Bool { hidden.contains(rail) }
}

enum ApiKeys { static func tmdbKey() -> String? { "fixture" } }
struct MetaPreview: Equatable, Sendable {
    let id: String
    let type: String
    let name: String
    var poster: String?
    var posterShape: String?
    var popularity: Double?
}
struct CuratedCollection { let id: String; let title: String; let items: [MetaPreview] }
struct CoreCWItem {
    struct State { var flaggedWatched = 0; var timesWatched = 0; var lastWatched: String? }
    var id: String
    var type = "movie"
    var name = "Title"
    var progress = 1
    var isWatched = false
    var state = State()
    var temp: Bool?
    var removed: Bool?
}
enum DetailMetaRecoveryPolicy {
    enum Shape { case imdb, tmdb, tvdb, kitsu, unsupported }
    static func catalogIDShape(_ id: String) -> Shape { id.hasPrefix("tt") ? .imdb : .unsupported }
}
@MainActor enum TMDBClient {
    static func imdbID(forCatalogID id: String, type: String,
                       recommendation: (@MainActor @Sendable () -> Bool)? = nil) async -> String? {
        recommendation?() == true ? id : nil
    }
}
@MainActor enum AddonClient {
    static var calls = 0
    static var held: CheckedContinuation<Void, Never>?
    static var hold = false
    static let items = [MetaPreview(id: "tt2222222", type: "movie", name: "Two"),
                        MetaPreview(id: "tt3333333", type: "movie", name: "Three")]
    static func tmdbSimilar(type: String, imdbID: String,
                            current: @escaping @MainActor @Sendable () -> Bool = { true }) async -> [MetaPreview] {
        guard current() else { return [] }
        calls += 1
        if hold { await withCheckedContinuation { held = $0 } }
        return items
    }
}
@MainActor enum RemoteConfig {
    struct Snapshot { func isFeatureOn(_ key: String, default value: Bool) -> Bool { value } }
    static let snapshot = Snapshot()
}
#if !VORTX_HOME_NATIVE
enum SourcePolicy {
    static func resolve(action: String, input: [String: Any]) -> OwnerHistoryExactJSON.Object? {
        fatalError("Home trial must be off by default")
    }
}

#endif

@main enum HomeTasteTests {
    @MainActor static func wait(_ check: () -> Bool) async {
        for _ in 0..<5000 {
            if check() { return }
            await Task.yield()
        }
        preconditionFailure("provider fixture did not settle")
    }

    @MainActor static func main() async {
        let profiles = ProfileStore.shared
        let profile = profiles.active!
        let top = TopPicksModel()
        let watched = BecauseYouWatchedModel()
        let source = CoreCWItem(id: "tt1111111")
        func refresh() {
            top.refresh(profileID: profile.id, cw: [source], library: [], ownerKey: "a")
            watched.refresh(profileID: profile.id, cw: [source], library: [], ownerKey: "a", usesEngineHistory: false)
        }
        refresh()
        for _ in 0..<100 { await Task.yield() }
        precondition(AddonClient.calls == 0 && top.items.isEmpty && watched.rail == nil,
                     "a fresh viewer sent unapproved history to a provider")
        let taste = HomeTaste.shared
        let viewer = taste.viewer!
        taste.setEnabled(true, for: viewer)
        defer { taste.setEnabled(false, for: viewer) }
        refresh()
        await wait { top.items.count == 2 && watched.rail != nil }
        let suggestions = taste.visible(top: top.items, watched: watched.rail, interests: [AddonClient.items[1]],
                                       order: [.becauseYouWatched, .topPicks])
        precondition(suggestions.top.isEmpty && suggestions.watched?.items.first?.name == "Three")
        precondition(top.currentItems(profileID: profile.id, ownerKey: "wrong").isEmpty)
        precondition(watched.currentRail(profileID: profile.id, ownerKey: "wrong") == nil)
        let another = ProfileStore.Profile()
        profiles.active = another
        taste.setEnabled(true, for: viewer)
        precondition(!taste.enabled(taste.viewer!))
        precondition(top.currentItems(profileID: profile.id, ownerKey: "a").isEmpty)
        precondition(watched.currentRail(profileID: profile.id, ownerKey: "a") == nil)
        profiles.active = profile
        CredentialScopeRegistry.shared.account = "two"
        precondition(!taste.enabled(taste.viewer!))
        CredentialScopeRegistry.shared.account = "one"
        profiles.active?.isKids = true
        precondition(taste.viewer == nil)
        refresh()
        precondition(top.items.isEmpty && watched.rail == nil)
        profiles.active = profile
        precondition(taste.enabled(viewer))
        profiles.needsPicker = true
        precondition(taste.viewer == nil)
        profiles.needsPicker = false
        HomeRailPreferences.shared.hidden = [.becauseYouWatched]
        AddonClient.hold = true
        let previous = AddonClient.calls
        refresh()
        await wait { AddonClient.held != nil }
        precondition(AddonClient.calls == previous + 1)
        taste.setEnabled(false, for: viewer)
        AddonClient.held?.resume()
        AddonClient.held = nil
        AddonClient.hold = false
        for _ in 0..<100 { await Task.yield() }
        precondition(watched.rail == nil && top.items.isEmpty)
        taste.setEnabled(true, for: viewer)
        HomeRailPreferences.shared.hidden = [.topPicks]
        refresh()
        await wait { watched.rail != nil }
        precondition(top.items.isEmpty)
        let consent = taste.permit(.becauseYouWatched, profile: profile.id)!
        let prior = CoreBridge.shared.generation
        CoreBridge.shared.generation = UUID()
        precondition(!consent.current() && watched.currentRail(profileID: profile.id, ownerKey: "a") == nil)
        CoreBridge.shared.generation = prior
        for text in [#"{"rows":[{"slot":0,"items":[1.0]}]}"#, #"{"rows":[{"slot":-1,"items":[]}]}"#,
                     #"{"rows":[{"slot":0,"items":[1],"debug":true}]}"#, #"{"rows":[],"rows":[]}"#] {
            precondition((try? HomeTaste.decode(Data(text.utf8))) == nil)
        }
        print("PASS private by default, viewer and account, child and selection, late revocation, hidden rows and malformed slots")
        #if VORTX_HOME_NATIVE
        let rows = HomeProjection.suggestions(top: ["a", "b"], watched: ["a", nil, nil], watchedFirst: false, favourites: ["b"])
        var exact: [HomeProjection.Selection]?
        let result = HomeProjection.project(viewerEligible: true, tasteEnabled: true, excluded: [],
                                            rows: rows, trial: true) { request in
            exact = HomeTaste.query(request)
            return exact
        }
        precondition(exact == result && result.map(\.items) == [[1,0], [1,2]])
        print("PASS native Home selection via stateless runtime")
        #endif
    }
}

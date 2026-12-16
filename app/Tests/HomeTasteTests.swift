// Standalone fixture. Every provider, account and preference suite here is isolated from the app.
import Combine
import Foundation
import os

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
    @Published var activeID: UUID?
    @Published var profiles: [Profile] = []
    @Published var pickedThisLaunch = true
    var active: Profile? = Profile() {
        didSet {
            activeID = active?.id
            profiles = active.map { [$0] } ?? []
        }
    }
    private var manualPicker = false
    var needsPicker: Bool {
        get { !pickedThisLaunch && (manualPicker || profiles.count > 1) }
        set { manualPicker = newValue; pickedThisLaunch = !newValue }
    }
    static func activeIsKids() -> Bool { shared.active?.isKids == true }
}

enum HomeRail: String { case topPicks, becauseYouWatched, forYou, editorialCollections }
@MainActor final class HomeRailPreferences {
    static let shared = HomeRailPreferences()
    @Published var hidden: Set<String> = []
    func isHidden(_ rail: HomeRail) -> Bool { hidden.contains(rail.rawValue) }
}

@MainActor final class ApiKeys {
    static let shared = ApiKeys()
    @Published var tmdb = "fixture"
    static func tmdbKey() -> String? { shared.tmdb.isEmpty ? nil : shared.tmdb }
}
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
        if imdbID == "tt5555555" { return [MetaPreview(id: "tt1111111", type: "movie", name: "Owned")] }
        return items
    }
}
@MainActor enum RemoteConfig {
    struct Snapshot {
        var homeProjection: Bool?
        func isFeatureOn(_ key: String, default value: Bool) -> Bool {
            precondition(key == "homeProjection")
            return homeProjection ?? value
        }
    }
    static var snapshot = Snapshot()
}
#if !VORTX_HOME_NATIVE
enum SourcePolicy {
    static let calls = OSAllocatedUnfairLock(initialState: 0)
    static func resolve(action: String, input: [String: Any]) -> OwnerHistoryExactJSON.Object? {
        precondition(action == "homeProjection")
        let text = String(decoding: try! JSONSerialization.data(withJSONObject: input), as: UTF8.self)
        precondition(!text.contains("tt2222222") && !text.contains("movie") && !text.contains("Two"))
        calls.withLock { $0 += 1 }
        return nil // Unavailable engine must keep the host result.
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
        func localRows() -> [MetaPreview] {
            taste.visible(top: AddonClient.items, watched: nil, interests: [], order: [.topPicks]).top
        }
        precondition(localRows().isEmpty)
        func disabled(_ input: [String: Any]) -> [HomeProjection.Selection]? {
            preconditionFailure("disallowed Home query")
        }
        let denied = HomeProjection.suggestions(top: ["a"], watched: ["b"], watchedFirst: false, favourites: []).rows
        let explicit = HomeProjection.Row(false, 1, [.init(1)])
        precondition(HomeProjection.project(viewerEligible: true, tasteEnabled: false, excluded: [],
                     rows: denied + [explicit], trial: true, query: disabled) == [.init(2, [0])])
        precondition(HomeProjection.project(viewerEligible: true, tasteEnabled: true, excluded: [1,2],
                     rows: denied, trial: true, query: disabled).isEmpty)
        taste.setEnabled(true, for: viewer)
        defer { taste.setEnabled(false, for: viewer) }
        #if !VORTX_HOME_NATIVE
        precondition(SourcePolicy.calls.withLock { $0 } == 0)
        for _ in 0..<5 { precondition(localRows() == AddonClient.items) }
        precondition(SourcePolicy.calls.withLock { $0 } == 1, "one default projection per unchanged Home")
        RemoteConfig.snapshot.homeProjection = false
        precondition(localRows() == AddonClient.items)
        precondition(SourcePolicy.calls.withLock { $0 } == 1, "explicit false must win")
        RemoteConfig.snapshot.homeProjection = nil
        precondition(localRows() == AddonClient.items)
        precondition(SourcePolicy.calls.withLock { $0 } == 2, "a flag change must retire the cached selection")
        HomeRailPreferences.shared.hidden = [HomeRail.topPicks.rawValue]
        precondition(localRows().isEmpty)
        HomeRailPreferences.shared.hidden = []
        profiles.needsPicker = true
        precondition(localRows().isEmpty)
        profiles.needsPicker = false
        precondition(SourcePolicy.calls.withLock { $0 } == 2)
        #endif
        refresh()
        await wait { top.items.count == 2 && watched.rail != nil }
        let suggestions = taste.visible(top: top.items, watched: watched.rail, interests: [AddonClient.items[1]],
                                       order: [.becauseYouWatched, .topPicks, .forYou])
        precondition(suggestions.top.isEmpty && suggestions.watched?.items == [AddonClient.items[0]],
                     "the same visible For You card won a personal suggestion slot")
        let movie = AddonClient.items[0]
        let series = MetaPreview(id: movie.id, type: "series", name: movie.name)
        let custom = MetaPreview(id: "custom:1", type: "movie", name: movie.name)
        let zero = MetaPreview(id: "tt0000000", type: "movie", name: movie.name)
        let candidates = [movie, series, custom, custom, zero]
        func pinned(_ items: [MetaPreview]) -> [MetaPreview] {
            taste.visible(top: candidates, watched: nil, interests: items, order: [.forYou, .topPicks]).top
        }
        precondition(pinned([]) == candidates)
        precondition(pinned([movie, movie, custom, zero]) == Array(candidates.dropFirst()))
        precondition(pinned([series]) == [movie, custom, custom, zero])
        precondition(pinned([]) == candidates)
        precondition(taste.visible(top: [movie], watched: nil, interests: [movie], order: [.forYou, .topPicks]).top.isEmpty)
        let full = (1...21).map { MetaPreview(id: "tt" + String(1000000 + $0), type: "movie", name: String($0)) }
        precondition(taste.visible(top: full, watched: nil, interests: [full[0]], order: [.forYou, .topPicks]).top == Array(full.dropFirst()))
        let collection = CuratedCollection(id: "new", title: "New", items: [movie])
        func withEditorial(_ order: [HomeRail]) -> [MetaPreview] {
            taste.visible(top: candidates, watched: nil, interests: [], editorial: [collection], order: order).top
        }
        let phone: [HomeRail] = [.forYou, .topPicks, .editorialCollections]
        precondition(withEditorial(phone) == Array(candidates.dropFirst()))
        precondition(withEditorial([.forYou, .topPicks]) == candidates)
        HomeRailPreferences.shared.hidden = [HomeRail.editorialCollections.rawValue, HomeRail.forYou.rawValue]
        precondition(withEditorial(phone) == candidates && pinned([movie]) == candidates)
        HomeRailPreferences.shared.hidden = []
        precondition(withEditorial(phone) == Array(candidates.dropFirst()))
        precondition(collection.items == [movie] && AddonClient.items == top.items)
        let deduplicated = taste.visible(top: [AddonClient.items[0]], watched: watched.rail, interests: [],
                                         order: [.topPicks, .becauseYouWatched])
        precondition(deduplicated.watched?.title == "Because You Watched", "the named seed's card was dropped")
        precondition(top.currentItems(profileID: profile.id, ownerKey: "wrong").isEmpty)
        precondition(watched.currentRail(profileID: profile.id, ownerKey: "wrong") == nil)
        func rejectRetired(_ name: String, mutation: () -> Void) {
            let stamp = taste.permit(.topPicks, profile: profile.id)!
            mutation()
            precondition(!stamp.current(), "Replay of retired " + name)
        }
        rejectRetired("visibility") {
            HomeRailPreferences.shared.hidden = [HomeRail.topPicks.rawValue]
            HomeRailPreferences.shared.hidden = []
        }
        rejectRetired("key") { ApiKeys.shared.tmdb = ""; ApiKeys.shared.tmdb = "fixture" }
        rejectRetired("picker") { profiles.needsPicker = true; profiles.needsPicker = false }
        rejectRetired("kids") { profiles.active?.isKids = true; profiles.active = profile }
        profiles.pickedThisLaunch = false
        rejectRetired("cold-launch roster") {
            profiles.profiles = [profile, ProfileStore.Profile()]
            precondition(taste.viewer == nil)
            profiles.profiles = [profile]
        }
        profiles.pickedThisLaunch = true
        let earlier = CoreCWItem(id: "tt5555555", name: "Wrong")
        watched.refresh(profileID: profile.id, cw: [earlier, source], library: [], ownerKey: "a", usesEngineHistory: false)
        await wait { watched.rail != nil }
        precondition(watched.rail?.title == "Because you watched Title", "first seed had no admissible suggestions")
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
        HomeRailPreferences.shared.hidden = [HomeRail.becauseYouWatched.rawValue]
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
        AddonClient.hold = true
        refresh()
        await wait { AddonClient.held != nil }
        ApiKeys.shared.tmdb = ""
        ApiKeys.shared.tmdb = "fixture"
        AddonClient.held?.resume()
        AddonClient.held = nil
        AddonClient.hold = false
        for _ in 0..<100 { await Task.yield() }
        precondition(top.items.isEmpty, "restoring a key admitted a stale reply")
        refresh()
        await wait { top.items.count == 2 }
        HomeRailPreferences.shared.hidden = [HomeRail.topPicks.rawValue]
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
        let rows = HomeProjection.suggestions(top: ["a", "b"], watched: ["a", nil, nil], watchedFirst: false, favourites: ["b"]).rows
        var exact: [HomeProjection.Selection]?
        let result = HomeProjection.project(viewerEligible: true, tasteEnabled: true, excluded: [],
                                            rows: rows, trial: true) { request in
            exact = HomeTaste.query(request)
            return exact
        }
        precondition(exact == result && result.map(\.items) == [[1,0], [1,2]])
        let pair = (0..<2).map { row in
            let candidates = (0..<20).map { slot in
                let id = slot == 1 ? UInt32(0) : UInt32(row * 13 + slot + 1)
                return HomeProjection.Item(id, UInt16(slot % 3), slot != 8)
            }
            return HomeProjection.Row(true, 16, candidates)
        }
        let exclusions: Set<UInt32> = [0, 3, 14]
        let expected = HomeProjection.project(viewerEligible: true, tasteEnabled: true, excluded: exclusions,
                                              rows: pair, trial: false, query: disabled)
        var samples: [UInt64] = []
        for _ in 0..<100 {
            exact = nil
            let start = DispatchTime.now().uptimeNanoseconds
            let selected = HomeProjection.project(viewerEligible: true, tasteEnabled: true, excluded: exclusions,
                                                  rows: pair, trial: true) { input in
                exact = HomeTaste.query(input)
                return exact
            }
            samples.append((DispatchTime.now().uptimeNanoseconds - start) / 1_000)
            precondition(exact == expected && selected == expected)
        }
        samples.sort()
        print("Home native 40 candidates, 100 uncached calls in us, median=\(samples[49]) p95=\(samples[94])")
        print("PASS native Home selection via stateless runtime")
        #endif
    }
}

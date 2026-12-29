import Foundation

struct FocusedHero: Equatable {
    let id: String
    let type: String
    var title: String { "Example" }
}
@MainActor final class PlayerPresenter {
    var request: UUID?
    var requestGeneration = UUID()
}

struct CoreMetaItem: Decodable {
    let id, type: String
    let indicatesLive: Bool
    let hasTrailer: Bool
    struct Stream { let indicatesLive: Bool; let declaredType: String? }
    var trailerStreams: [Stream]? { nil }
}
extension LiveStationPrivacy {
    static func permitsPreview(_ item: CoreMetaItem, endpoint: URL) -> Bool { !item.indicatesLive }
}
enum LiveTypes { static func contains(_ value: String) -> Bool { false } }
struct TrailerRequest {
    let title: String
    let youTubeID: String?
    let directURL: URL?
    static func videoID(_ key: String?) -> String? { key }
    static func from(meta: CoreMetaItem, explicit: Bool) -> TrailerRequest? {
        precondition(!explicit, "Home must not enable manual-only trailer links")
        return meta.hasTrailer ? .init(title: "Demo", youTubeID: "abcdefghijk", directURL: nil) : nil
    }
}

/// A delayed provider completion can still arrive after a registry change.
@MainActor enum AddonURLGuard {
    enum Scope { case publicNetwork }
    enum Context { case xperienceCatalog }
    struct Response { let data: Data; let finalURL: URL }
    static var calls: [URL] = []
    static var suspended: () -> Void = {}
    static var id = "tt1234567"
    static var live = false
    static var hasTrailer = true
    static func fetch(_ url: URL, context: Context, timeout: TimeInterval, followRedirects: Bool,
                      beforeSend: @MainActor @Sendable () -> Bool) async throws -> Response {
        precondition(url.host?.hasSuffix(".invalid") == true && !followRedirects && beforeSend())
        precondition(timeout > 0 && timeout <= 2)
        calls.append(url)
        await Task.yield()
        suspended()
        let payload = #"{"meta":{"type":"movie","id":"\#(id)","indicatesLive":\#(live),"hasTrailer":\#(hasTrailer)}}"#
        return Response(data: Data(payload.utf8), finalURL: url)
    }
    static func validate(_ url: URL, access: Scope) async -> String? { nil }
}

@main enum TVPreviewFocusTests {
    @MainActor static func checkProviders() async {
        let clock = ManualClock()
        let presenter = PlayerPresenter(), model = HomeHeroTrailerModel(clock: clock)
        let hero = FocusedHero(id: "tt1234567", type: "movie")
        let generation = presenter.requestGeneration
        model.updatePresentation(presenter, generation: generation)
        model.updateFocus(.init(id: hero.id, type: hero.type))
        model.focusChanged(to: hero)
        await settle()
        clock.advance(by: .seconds(3))
        await settle()
        let first = CoreBridge.Descriptor(baseUrl: "https://first.invalid")
        let next = CoreBridge.Descriptor(baseUrl: "https://second.invalid")
        let mock = AddonURLGuard.self
        let registry = CoreBridge.shared
        let key = ProfileAddonPreferencesPolicy.identity(first.baseUrl)
        func lookup() async -> Bool {
            await model.fetchTrailer(for: hero, generation: generation) != nil
        }
        registry.addons = [first, first]
        ProfileStore.disabled = [key]
        let disabled = await lookup()
        precondition(!disabled && mock.calls.isEmpty, "an IMDb title must not inject an absent or disabled endpoint")
        ProfileStore.disabled = []
        mock.id = "tt7654321"
        let wrongTitle = await lookup()
        precondition(!wrongTitle && mock.calls.count == 1, "deduplicate and reject another title")
        mock.id = hero.id
        mock.suspended = { registry.addons = [next, next] }
        let swapped = await lookup()
        precondition(!swapped && mock.calls.count == 2, "same-count replacement invalidates an old response")
        mock.suspended = {}
        let accepted = await lookup()
        precondition(accepted && mock.calls.last?.host == "second.invalid" && model.sourceStillCurrent())
        LiveStationPrivacy.shared.revision = UUID()
        precondition(!model.sourceStillCurrent(), "a new locked member revokes a resolved preview")
        let fresh = await lookup()
        precondition(fresh && model.sourceStillCurrent(), "a freshly admitted preview can recover")
        registry.addons = [first]
        precondition(!model.sourceStillCurrent(), "late video resolution must not restore a revoked provider")
        mock.suspended = { ProfileStore.disabled = [key] }
        let revoked = await lookup()
        precondition(!revoked && mock.calls.count == 5)
        mock.suspended = {}
        ProfileStore.disabled = []
        mock.hasTrailer = false
        TMDBClient.videos = [.init(key: "wrongABCDEF", name: "Sneak peek", kind: "Clip")]
        let clipsOnly = await lookup()
        precondition(!clipsOnly, "a clip cannot fill an empty poster preview")
        TMDBClient.videos.append(.init(key: "abcdefghijk", name: "Official Teaser", kind: "Trailer"))
        let sparse = await lookup()
        precondition(sparse, "an eligible, matched title with no trailer can use the catalogue pick")
        mock.hasTrailer = true
        let filtered = TrailerAutoplay(order: .latest, teasersOnly: true)
        TMDBClient.videos = [.init(key: "teaser12345", name: "Official Teaser", kind: "Trailer")]
        let preferred = await model.fetchTrailer(for: hero, generation: generation, selection: filtered)
        precondition(preferred?.youTubeID == "teaser12345", "the requested filter wins over the add-on default")
        let calls = TMDBClient.requests
        mock.live = true
        let denied = await model.fetchTrailer(for: hero, generation: generation, selection: filtered)
        precondition(denied == nil && calls == TMDBClient.requests, "filtered live posters cannot trigger an external lookup")
        let live = await lookup()
        precondition(!live, "a live programme cannot fall through to a trailer search")
        mock.live = false
        mock.id = "tt7654321"
        let unrelated = await lookup()
        precondition(!unrelated, "a mismatched reply cannot grant a catalogue fallback")
        mock.id = hero.id
        mock.suspended = { registry.viewer = UUID() }
        let changedViewer = await lookup()
        precondition(!changedViewer, "a response must not follow the next viewer")
        mock.suspended = {}
        model.privacyChanged()
        await settle()
        precondition(model.settledHero(for: generation) == nil)
        clock.advance(by: .seconds(3))
        await settle()
        precondition(model.settledHero(for: generation) == hero, "a current focus can settle again after revocation")
        print("TV Home guarded providers, sparse metadata, disabled, live, focus and viewer replacement passed")
    }


    @MainActor static func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @MainActor static func main() async {
        let clock = ManualClock()
        let presenter = PlayerPresenter()
        let generation = presenter.requestGeneration
        let model = HomeHeroTrailerModel(clock: clock)
        let seat = TrailerFocus()
        seat.onChange = model.updateFocus
        let a = FocusedHero(id: "a", type: "movie")
        let b = FocusedHero(id: "a", type: "series")
        model.focusChanged(to: a)
        model.updatePresentation(presenter, generation: generation)
        await settle()
        precondition(clock.pendingSleeps == 0, "a seeded backdrop has no focused poster")
        let first = seat.enter(.init(id: "a", type: "movie"))
        await settle()
        precondition(clock.pendingSleeps == 1)
        clock.advance(by: .milliseconds(2999))
        await settle()
        precondition(model.settledHero(for: generation) == nil)
        let second = seat.enter(.init(id: "a", type: "series"))
        seat.leave(first)
        precondition(!seat.owns(first, title: .init(id: "a", type: "movie")))
        precondition(!seat.owns(second, title: .init(id: "a", type: "movie")))
        precondition(seat.owns(second, title: .init(id: "a", type: "series")))
        model.focusChanged(to: b)
        await settle()
        clock.advance(by: .milliseconds(1))
        await settle()
        precondition(model.settledHero(for: generation) == nil, "the old movie deadline is obsolete")
        clock.advance(by: .milliseconds(2999))
        await settle()
        precondition(model.settledHero(for: generation) == b)
        seat.leave(second)
        precondition(model.settledHero(for: generation) == nil, "an action or private row cannot keep the movie alive")
        model.updateTiming(TrailerTiming("1"))
        _ = seat.enter(.init(id: "a", type: "series"))
        await settle()
        clock.advance(by: .milliseconds(999))
        await settle()
        precondition(model.settledHero(for: generation) == nil)
        model.updatePresentation(presenter, generation: nil)
        clock.advance(by: .seconds(10))
        await settle()
        precondition(model.settledHero(for: generation) == nil && clock.pendingSleeps == 0)
        presenter.requestGeneration = UUID()
        model.updatePresentation(presenter, generation: presenter.requestGeneration)
        await settle()
        clock.advance(by: .seconds(1))
        await settle()
        precondition(model.settledHero(for: presenter.requestGeneration) == b)
        precondition(model.settledHero(for: generation) == nil)
        model.updateTiming(TrailerTiming("10"))
        await settle()
        presenter.request = UUID()
        clock.advance(by: .seconds(10))
        await settle()
        precondition(model.settledHero(for: presenter.requestGeneration) == nil)
        await checkProviders()
        print("TV Home live poster, type, focus departure, delay change, cover and route clocks passed")
    }
}

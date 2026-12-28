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
}
extension LiveStationPrivacy {
    static func permitsPreview(_ item: CoreMetaItem, endpoint: URL) -> Bool { !item.indicatesLive }
}
struct TrailerRequest {
    static func from(meta: CoreMetaItem) -> TrailerRequest? { TrailerRequest() }
}

/// A delayed provider completion can still arrive after a registry change.
@MainActor final class URLSession {
    static let shared = URLSession()
    var calls: [URL] = []
    var suspended: () -> Void = {}
    var id = "tt1234567"
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        precondition(url.host?.hasSuffix(".invalid") == true && request.cachePolicy == .returnCacheDataElseLoad)
        calls.append(url)
        await Task.yield()
        suspended()
        let payload = #"{"meta":{"type":"movie","id":"\#(id)","indicatesLive":false}}"#
        return (Data(payload.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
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
        let mock = URLSession.shared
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
        print("TV Home disabled, duplicate, mismatched, replaced and revoked metadata providers passed")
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

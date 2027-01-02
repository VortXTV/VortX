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
    let direct: Bool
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
        if meta.direct {
            return .init(title: "Demo", youTubeID: nil, directURL: URL(string: "https://media.fixture.invalid/trailer.mp4"))
        }
        return meta.hasTrailer ? .init(title: "Demo", youTubeID: "abcdefghijk", directURL: nil) : nil
    }
}

/// Keep the lines a TV log would carry.
@MainActor enum VXProbe {
    static var lines: [String] = []
    static func log(_ category: StaticString, _ message: @autoclosure () -> String) { lines.append(message()) }
}

/// Capture Home's real offer without a group, a file or a transfer.
@MainActor enum TopShelfPreviews {
    static var offers: [PosterTrailer] = []
    static var latestTicket: UUID?
    static var media: URL?
    static func cancel(_ ticket: UUID) {
        precondition(latestTicket == ticket)
        latestTicket = nil
    }
    static func offer(_ trailer: TrailerRequest, for title: PosterTrailer, sources: [URL],
                      stillFocused: @escaping @MainActor @Sendable () -> Bool) -> UUID? {
        precondition(stillFocused() && sources == PosterTrailerSession.sources(title) && !sources.isEmpty)
        offers.append(title)
        guard let direct = trailer.directURL else { return nil }
        media = direct
        latestTicket = UUID()
        return latestTicket
    }
}

/// The title's own public pages, without a request.
@MainActor final class DirectTrailerSource {
    struct Clip { let picture: URL }
    static let shared = DirectTrailerSource()
    var clip: Clip?
    var asked: [String] = []
    func clip(id: String, type: String, languages: [String], hasLocalized: Bool) async -> Clip? {
        guard !Task.isCancelled else { return nil }
        precondition(!AddonURLGuard.calls.isEmpty, "a provider confirms the title first")
        asked.append("\(type) \(id)")
        return clip
    }
}

/// Main queue waits that end only when a test moves time on.
@MainActor final class ManualTimer {
    private var now = Duration.zero
    private var waits: [(deadline: Duration, work: DispatchWorkItem)] = []
    private(set) var started = 0
    var pendingSleeps: Int { waits.filter { !$0.work.isCancelled }.count }

    func start(after delay: Duration, _ action: @escaping @MainActor () -> Void) -> DispatchWorkItem {
        let work = DispatchWorkItem { MainActor.assumeIsolated(action) }
        started += 1
        waits.append((now + delay, work))
        return work
    }

    func advance(by duration: Duration) {
        now += duration
        let due = waits.filter { $0.deadline <= now }
        waits.removeAll { $0.deadline <= now }
        for wait in due { wait.work.perform() }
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
    static var direct = false
    static func fetch(_ url: URL, context: Context, timeout: TimeInterval, followRedirects: Bool,
                      beforeSend: @MainActor @Sendable () -> Bool) async throws -> Response {
        precondition(url.host?.hasSuffix(".invalid") == true && !followRedirects && beforeSend())
        precondition(timeout > 0 && timeout <= 2)
        calls.append(url)
        await Task.yield()
        suspended()
        let payload = #"{"meta":{"type":"movie","id":"\#(id)","indicatesLive":\#(live),"hasTrailer":\#(hasTrailer),"direct":\#(direct)}}"#
        return Response(data: Data(payload.utf8), finalURL: url)
    }
    static func validate(_ url: URL, access: Scope) async -> String? { nil }
}

@main enum TVPreviewFocusTests {
    @MainActor static func checkProviders() async {
        let clock = ManualTimer()
        let presenter = PlayerPresenter(), model = HomeHeroTrailerModel(timer: clock.start)
        let hero = FocusedHero(id: "tt1234567", type: "movie")
        let generation = presenter.requestGeneration
        model.updateTiming(TrailerTiming("3"))
        model.updatePresentation(presenter, generation: generation)
        model.updateFocus(.poster(.init(id: hero.id, type: hero.type)))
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
        precondition(TopShelfPreviews.offers.isEmpty, "disabled, mismatched and revoked responses never reach the shelf")
        let accepted = await lookup()
        precondition(TopShelfPreviews.offers.map(\.id) == [hero.id], "the accepted title is offered once")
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
        precondition(preferred?.request?.youTubeID == "teaser12345", "the requested filter wins over the add-on default")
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
        precondition(TopShelfPreviews.latestTicket == nil, "a YouTube offer never yields a local movie")
        mock.direct = true
        let direct = await model.fetchTrailer(for: hero, generation: generation)
        precondition(direct?.request?.directURL != nil && direct?.request?.directURL == TopShelfPreviews.media &&
                     TopShelfPreviews.latestTicket != nil, "the exact admitted movie reaches the shelf")
        mock.direct = false
        model.privacyChanged()
        precondition(TopShelfPreviews.latestTicket == nil, "a retired focus immediately cancels its own staging ticket")
        await settle()
        precondition(model.settledHero(for: generation) == nil)
        clock.advance(by: .seconds(3))
        await settle()
        precondition(model.settledHero(for: generation) == hero, "a current focus can settle again after revocation")
        print("TV Home guarded providers, sparse metadata, disabled, live, focus and viewer replacement passed")
    }

    /// The whole trailer of a confirmed title comes first, and the next title is looked up before it is shown.
    @MainActor static func checkWholeTrailers() async {
        let presenter = PlayerPresenter(), model = HomeHeroTrailerModel(timer: ManualTimer().start)
        let hero = FocusedHero(id: "tt1234567", type: "movie"), generation = presenter.requestGeneration
        let mock = AddonURLGuard.self, pages = DirectTrailerSource.shared
        defer { pages.clip = nil; mock.direct = false; mock.id = hero.id; TMDBClient.videos = [] }
        CoreBridge.shared.addons = [CoreBridge.Descriptor(baseUrl: "https://first.invalid")]
        mock.id = hero.id
        mock.hasTrailer = true
        model.updatePresentation(presenter, generation: generation)
        model.updateFocus(.poster(.init(id: hero.id, type: hero.type)))
        model.focusChanged(to: hero)
        func found(_ selection: TrailerAutoplay = .init()) async -> PosterTrailer.Preview? {
            pages.asked = []
            return await model.fetchTrailer(for: hero, generation: generation, selection: selection)
        }
        let cut = await found()
        precondition(cut?.clip == nil && cut?.request?.youTubeID == "abcdefghijk" && !pages.asked.isEmpty)
        pages.clip = .init(picture: URL(string: "https://whole.invalid/trailer.m3u8")!)
        let whole = await found()
        precondition(whole?.clip != nil && whole?.request?.youTubeID == "abcdefghijk", "the cut clip stays behind it")
        mock.hasTrailer = false
        TMDBClient.videos = []
        let only = await found()
        precondition(only?.clip != nil && only?.request == nil, "no provider has to know a trailer")
        mock.direct = true
        let own = await found()
        precondition(own?.clip == nil && own?.request?.directURL != nil, "an add-on's own file comes first")
        mock.direct = false
        TMDBClient.videos = [.init(key: "teaser12345", name: "Official Teaser", kind: "Trailer")]
        let filtered = await found(TrailerAutoplay(order: .latest, teasersOnly: true))
        precondition(filtered?.clip == nil && filtered?.request?.youTubeID == "teaser12345" && pages.asked.isEmpty)
        for refuse in [{ mock.id = "tt7654321" }, { mock.id = hero.id; mock.live = true }] {
            refuse()
            let refused = await found()
            precondition(refused == nil && pages.asked.isEmpty, "another title or a live one never reaches a public page")
        }
        mock.live = false

        // Ahead of its turn, while another title has the page.
        model.focusChanged(to: FocusedHero(id: "tt7654321", type: "movie"))
        let offers = TopShelfPreviews.offers.count
        let ready = await model.prepare(hero, selection: .init())
        precondition(ready?.clip != nil && TopShelfPreviews.offers.count == offers, "nothing is offered for a title nobody sees")
        model.focusChanged(to: hero)
        var calls = mock.calls.count
        let shown = await found()
        precondition(shown?.clip != nil && mock.calls.count == calls, "its turn needs no second lookup")
        _ = await found()
        precondition(mock.calls.count > calls, "a prepared answer serves one turn")
        for change in [{ model.privacyChanged() }, { CoreBridge.shared.viewer = UUID() },
                       { CoreBridge.shared.addons = [CoreBridge.Descriptor(baseUrl: "https://second.invalid")] }] {
            _ = await model.prepare(hero, selection: .init())
            change()
            calls = mock.calls.count
            _ = await found()
            precondition(mock.calls.count > calls, "a change of viewer, privacy or provider ends it")
        }
        model.updatePresentation(presenter, generation: nil)
        calls = mock.calls.count
        let hidden = await model.prepare(hero, selection: .init())
        precondition(hidden == nil && mock.calls.count == calls, "a covered Home looks nothing up")
        print("TV Home whole trailers, confirmed titles only, own files, filters and the next title passed")
    }

    /// Home moved on by itself: the card that still holds the remote names another title.
    @MainActor static func checkReel() {
        let clock = ManualTimer(), presenter = PlayerPresenter(), seat = TrailerFocus()
        let model = HomeHeroTrailerModel(timer: clock.start)
        var reel = false, rolling = false, dialog = false
        model.showsReel = { reel }
        model.isRolling = { rolling }
        model.dialogIsOpen = { dialog }
        seat.onChange = model.updateFocus
        func previews(_ id: String) -> Bool { model.settledHero(for: presenter.requestGeneration)?.id == id }
        func show(_ id: String) { model.focusChanged(to: .init(id: id, type: "movie")) }
        let card = seat.enter(.init(id: "card", type: "movie"))
        show("card")
        model.updatePresentation(presenter, generation: presenter.requestGeneration)
        clock.advance(by: .milliseconds(999))
        precondition(!previews("card"))
        clock.advance(by: .milliseconds(1))
        precondition(previews("card"), "one second on a card is enough")
        show("other")
        clock.advance(by: .seconds(60))
        precondition(!previews("other"), "another title needs the page to have moved on")
        reel = true
        show("next")
        clock.advance(by: .seconds(1))
        precondition(previews("next"))
        seat.withhold(true)
        seat.leave(card)
        precondition(seat.seat == .withheld)
        clock.advance(by: .seconds(1))
        precondition(previews("next"), "a row with its own cards does not own the title above it")
        rolling = true
        show("chained")
        precondition(!previews("chained"))
        clock.advance(by: .zero)
        precondition(previews("chained"), "between trailers nobody has to rest on a title first")
        dialog = true
        model.focusMoved()
        precondition(!previews("chained"))
        let asked = clock.started
        for _ in 0..<100 { clock.advance(by: .milliseconds(10)) }
        precondition(!previews("chained"), "a dialog ends it")
        precondition(clock.started - asked <= 2, "an open dialog is looked at once a second, not on every turn of the main queue")
        dialog = false
        clock.advance(by: .seconds(1))
        precondition(previews("chained"))
        reel = false
        model.focusMoved()
        show("card")
        clock.advance(by: .seconds(60))
        precondition(!previews("card"), "the row reports itself again")
        seat.withhold(false)
        _ = seat.enter(.init(id: "card", type: "movie"))
        clock.advance(by: .seconds(1))
        precondition(previews("card"))
        print("TV Home titles it moved on to, chained trailers and dialogs passed")
    }

    /// The tab bar and the Home actions hold no seat. Only the title Home picked itself may preview there.
    @MainActor static func checkResting() {
        let clock = ManualTimer(), presenter = PlayerPresenter(), seat = TrailerFocus()
        let model = HomeHeroTrailerModel(timer: clock.start)
        var seeded = true, dialog = false
        model.showsSeed = { seeded }
        model.dialogIsOpen = { dialog }
        seat.onChange = model.updateFocus
        let a = FocusedHero(id: "a", type: "movie"), poster = TrailerFocus.Title(id: "a", type: "movie")
        func previews() -> Bool { model.settledHero(for: presenter.requestGeneration) != nil }
        func wait(_ seconds: Int) { for _ in 0..<seconds { clock.advance(by: .seconds(1)) } }
        /// The measured wait differs on every run, so only its presence is compared.
        func log() -> [String] {
            defer { VXProbe.lines = [] }
            return VXProbe.lines.map {
                $0.replacingOccurrences(of: #"waited=\d+\.\d\d$"#, with: "waited", options: .regularExpression)
            }
        }
        func leaves(_ card: TrailerFocus.Title?) {
            let ticket = seat.enter(card)
            seeded = false
            wait(3)
            seat.leave(ticket)
        }

        // A cold launch: nothing has focus and Home shows its own pick.
        VXProbe.lines = []
        model.updateTiming(TrailerTiming("3"))
        model.focusChanged(to: a)
        model.updatePresentation(presenter, generation: presenter.requestGeneration)
        wait(2)
        precondition(!previews())
        wait(1)
        precondition(previews())
        precondition(log() == ["home preview blocked reason=covered", "home enabled=true",
                               "home preview armed origin=resting delay=3", "home poster settled origin=resting waited"])
        model.noteReveal(moving: true, audible: false)
        model.noteReveal(moving: true, audible: true)
        model.noteReveal(moving: false, audible: false)
        precondition(log() == ["home preview revealed sound=false", "home preview revealed sound=true"])

        // A dialog takes the remote without telling a card.
        dialog = true
        model.focusMoved()
        precondition(!previews(), "a dialog ends a resting preview on the focus move that opens it")
        wait(60)
        precondition(!previews() && log() == ["home preview blocked reason=covered"])
        dialog = false
        wait(3)
        precondition(previews(), "closing the dialog previews again within one delay")

        // Live, tracker and other rows without posters report the row, never a card.
        seat.withhold(true)
        precondition(!previews())
        _ = log()
        wait(60)
        precondition(!previews() && log() == ["home preview blocked reason=private"])
        seat.withhold(false)
        wait(3)
        precondition(previews())

        // A private card can leave its own title on the backdrop. It never previews, there or from the tab bar.
        leaves(nil)
        precondition(!previews() && seat.seat == .resting)
        wait(60)
        precondition(!previews(), "a private title cannot preview once its card loses focus")
        leaves(poster)
        _ = log()
        wait(60)
        precondition(!previews() && log() == ["home preview blocked reason=no-focus"],
                     "moving from a poster to an action ends its preview")

        // The player takes the remote from the poster, and nothing hands it back.
        let played = seat.enter(poster)
        presenter.request = UUID()
        model.updatePresentation(presenter, generation: nil)
        seat.leave(played)
        wait(10)
        precondition(!previews() && clock.pendingSleeps == 0, "playback stops the preview and its wait")
        precondition(VXProbe.lines.last == "home preview blocked reason=presenter")
        presenter.request = nil
        presenter.requestGeneration = UUID()
        model.updatePresentation(presenter, generation: presenter.requestGeneration)
        wait(3)
        precondition(previews(), "closing the player previews the same public title without a focus event")
        leaves(nil)
        wait(60)
        precondition(!previews(), "the next card ends that permission")

        // The same from a poster inside a row that reports itself: the row still names the remote for a moment.
        seat.withhold(true)
        let shelved = seat.enter(poster)
        presenter.request = UUID()
        model.updatePresentation(presenter, generation: nil)
        seat.leave(shelved)
        precondition(seat.seat == .withheld)
        seat.withhold(false)
        presenter.request = nil
        presenter.requestGeneration = UUID()
        model.updatePresentation(presenter, generation: presenter.requestGeneration)
        wait(3)
        precondition(previews(), "a trailer opened from a poster in a catalogue row gives the preview back")
        seat.withhold(true)
        seat.withhold(false)
        wait(60)
        precondition(!previews(), "a row focused afterwards ends that permission")

        // Another title was put under a focused poster.
        _ = log()
        let other = seat.enter(.init(id: "b", type: "movie"))
        wait(60)
        precondition(!previews(), "the displayed title must be the focused poster")
        precondition(log() == ["home poster focused enabled=true", "home preview blocked reason=mismatch"])
        seat.leave(other)

        // Moving along a rail names only the stop.
        seat.leave(seat.enter(.init(id: "b", type: "movie")))
        _ = seat.enter(poster)
        wait(3)
        precondition(log() == ["home poster focused enabled=true", "home poster focused enabled=true",
                               "home preview armed origin=poster delay=3", "home poster settled origin=poster waited"])
        print("TV Home resting seed, private titles, rows, dialogs, player return and wait reasons passed")
    }

    /// For the first minute after launch every shared task thread can be busy.
    @MainActor static func checkBusyPool() async {
        let pool = await BusyTaskPool()
        let presenter = PlayerPresenter(), model = HomeHeroTrailerModel()
        let hero = FocusedHero(id: "a", type: "movie")
        await pool.wait(for: { model.settledHero(for: presenter.requestGeneration) != nil }) {
            model.updateTiming(TrailerTiming("1"))
            model.updateFocus(.poster(.init(id: hero.id, type: hero.type)))
            model.focusChanged(to: hero)
            model.updatePresentation(presenter, generation: presenter.requestGeneration)
        }
        precondition(pool.isFull)
        precondition(model.settledHero(for: presenter.requestGeneration) == hero, "a full task pool cannot delay the wait")
        pool.release()
        print("TV Home settles on time while the shared task pool is full")
    }

    @MainActor static func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @MainActor static func main() async {
        let clock = ManualTimer()
        let presenter = PlayerPresenter()
        let generation = presenter.requestGeneration
        let model = HomeHeroTrailerModel(timer: clock.start)
        let seat = TrailerFocus()
        var seeded = true
        model.showsSeed = { seeded }
        seat.onChange = model.updateFocus
        model.updateTiming(TrailerTiming("3"))
        let a = FocusedHero(id: "a", type: "movie")
        let b = FocusedHero(id: "a", type: "series")
        model.focusChanged(to: a)
        model.updatePresentation(presenter, generation: generation)
        await settle()
        clock.advance(by: .milliseconds(2999))
        await settle()
        precondition(model.settledHero(for: generation) == nil)
        clock.advance(by: .milliseconds(1))
        await settle()
        precondition(model.settledHero(for: generation) == a, "the seeded backdrop previews while no card holds focus")
        seeded = false
        let first = seat.enter(.init(id: "a", type: "movie"))
        precondition(model.settledHero(for: generation) == nil, "a card taking focus pays the whole delay again")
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
        clock.advance(by: .seconds(60))
        precondition(model.settledHero(for: generation) == nil, "nor start it again")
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
        await checkWholeTrailers()
        checkResting()
        checkReel()
        await checkBusyPool()
        print("TV Home live poster, type, focus departure, delay change, cover and route clocks passed")
    }
}
